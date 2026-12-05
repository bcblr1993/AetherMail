use std::time::Duration;

use aethermail_types::{
    AccountConfig, ComposeMessage, CoreError, CoreResult, CredentialPayload, ProviderPreset,
    ServerEndpoint, TlsMode,
};
use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

use crate::RetryPolicy;
use crate::gmail::build_raw_rfc822;
use crate::tls::{TransportStream, connect_transport, upgrade_tls};

fn smtp_endpoint(account: &AccountConfig) -> CoreResult<ServerEndpoint> {
    if let Some(ep) = &account.smtp {
        return Ok(ep.clone());
    }
    ProviderPreset::for_provider(account.provider)
        .smtp
        .ok_or_else(|| CoreError::Validation("SMTP endpoint is not configured".into()))
}

fn password_creds(credentials: &CredentialPayload) -> CoreResult<(&str, &str)> {
    match credentials {
        CredentialPayload::Password { username, secret } => {
            Ok((username.as_str(), secret.as_str()))
        }
        CredentialPayload::OAuth2 { access_token, .. } => Ok(("", access_token.as_str())),
    }
}

async fn read_smtp_reply(reader: &mut BufReader<TransportStream>) -> CoreResult<(u16, String)> {
    let mut full = String::new();
    let mut line = String::new();
    loop {
        line.clear();
        let n = reader
            .read_line(&mut line)
            .await
            .map_err(|e| CoreError::Sync(format!("SMTP read failed: {e}")))?;
        if n == 0 {
            return Err(CoreError::Sync("SMTP connection closed unexpectedly".into()));
        }
        full.push_str(&line);
        let bytes = line.as_bytes();
        if bytes.len() >= 4 && bytes[3] == b' ' {
            let code = line[..3]
                .parse::<u16>()
                .map_err(|_| CoreError::Sync(format!("invalid SMTP reply: {line}")))?;
            return Ok((code, full));
        }
    }
}

async fn send_line(reader: &mut BufReader<TransportStream>, line: &str) -> CoreResult<()> {
    let stream = reader.get_mut();
    stream
        .write_all(format!("{line}\r\n").as_bytes())
        .await
        .map_err(|e| CoreError::Sync(format!("SMTP write failed: {e}")))?;
    stream
        .flush()
        .await
        .map_err(|e| CoreError::Sync(format!("SMTP flush failed: {e}")))?;
    Ok(())
}

async fn perform_auth_login(
    reader: &mut BufReader<TransportStream>,
    username: &str,
    secret: &str,
) -> CoreResult<()> {
    send_line(reader, "AUTH LOGIN").await?;
    let (u_code, u_msg) = read_smtp_reply(reader).await?;
    if u_code != 334 {
        return Err(CoreError::Sync(format!("SMTP AUTH LOGIN challenge {u_code}: {u_msg}")));
    }
    send_line(reader, &STANDARD.encode(username.as_bytes())).await?;
    let (p_code, p_msg) = read_smtp_reply(reader).await?;
    if p_code != 334 {
        return Err(CoreError::Sync(format!("SMTP AUTH LOGIN password prompt {p_code}: {p_msg}")));
    }
    send_line(reader, &STANDARD.encode(secret.as_bytes())).await?;
    let (done_code, done_msg) = read_smtp_reply(reader).await?;
    if done_code == 535 {
        return Err(CoreError::Auth(format!("SMTP auth failed: {done_msg}")));
    }
    if done_code != 235 {
        return Err(CoreError::Sync(format!("SMTP AUTH LOGIN failed {done_code}: {done_msg}")));
    }
    Ok(())
}

async fn send_smtp_once(
    endpoint: &ServerEndpoint,
    account: &AccountConfig,
    credentials: &CredentialPayload,
    message: &ComposeMessage,
) -> CoreResult<Option<String>> {
    let stream = connect_transport(&endpoint.host, endpoint.port, endpoint.tls).await?;
    let mut reader = BufReader::new(stream);

    let (code, msg) = read_smtp_reply(&mut reader).await?;
    if code != 220 {
        return Err(CoreError::Sync(format!("SMTP greeting {code}: {msg}")));
    }

    send_line(&mut reader, "EHLO aethermail.local").await?;
    let (code, ehlo_resp) = read_smtp_reply(&mut reader).await?;
    if code != 250 {
        return Err(CoreError::Sync(format!("SMTP EHLO {code}: {ehlo_resp}")));
    }

    if endpoint.tls == TlsMode::StartTls {
        send_line(&mut reader, "STARTTLS").await?;
        let (c, r) = read_smtp_reply(&mut reader).await?;
        if c != 220 {
            return Err(CoreError::Sync(format!("SMTP STARTTLS {c}: {r}")));
        }
        let inner = reader.into_inner();
        let tcp = match inner {
            TransportStream::Plain(tcp) => tcp,
            tls @ TransportStream::Tls(_) => {
                return Err(CoreError::Sync(format!(
                    "unexpected TLS stream before STARTTLS ({})",
                    matches!(tls, TransportStream::Tls(_))
                )));
            }
        };
        let upgraded = upgrade_tls(tcp, &endpoint.host).await?;
        reader = BufReader::new(upgraded);
        send_line(&mut reader, "EHLO aethermail.local").await?;
        let _ = read_smtp_reply(&mut reader).await?;
    }

    let (user, secret) = password_creds(credentials)?;
    let effective_user = if user.is_empty() {
        account.email.as_str()
    } else {
        user
    };

    let ehlo_upper = ehlo_resp.to_ascii_uppercase();
    let supports_plain = ehlo_upper.contains("PLAIN");
    let supports_login = ehlo_upper.contains("LOGIN");

    if supports_plain || !supports_login {
        let auth_plain = STANDARD.encode(format!("\0{effective_user}\0{secret}").as_bytes());
        send_line(&mut reader, &format!("AUTH PLAIN {auth_plain}")).await?;
        let (auth_code, auth_msg) = read_smtp_reply(&mut reader).await?;
        if auth_code == 535 {
            return Err(CoreError::Auth(format!("SMTP auth failed: {auth_msg}")));
        }
        if auth_code == 235 {
            // authenticated
        } else if supports_login && matches!(auth_code, 500 | 502 | 504) {
            perform_auth_login(&mut reader, effective_user, secret).await?;
        } else {
            return Err(CoreError::Sync(format!(
                "SMTP AUTH failed {auth_code}: {auth_msg}"
            )));
        }
    } else {
        perform_auth_login(&mut reader, effective_user, secret).await?;
    }

    send_line(&mut reader, &format!("MAIL FROM:<{}>", account.email)).await?;
    let (mail_code, mail_msg) = read_smtp_reply(&mut reader).await?;
    if mail_code != 250 {
        return Err(CoreError::Sync(format!(
            "SMTP MAIL FROM {mail_code}: {mail_msg}"
        )));
    }

    for rcpt in message
        .to
        .iter()
        .chain(message.cc.iter())
        .chain(message.bcc.iter())
    {
        send_line(&mut reader, &format!("RCPT TO:<{}>", rcpt.address)).await?;
        let (rcpt_code, rcpt_msg) = read_smtp_reply(&mut reader).await?;
        if rcpt_code != 250 && rcpt_code != 251 {
            return Err(CoreError::Sync(format!(
                "SMTP RCPT TO {rcpt_code}: {rcpt_msg}"
            )));
        }
    }

    send_line(&mut reader, "DATA").await?;
    let (data_code, data_msg) = read_smtp_reply(&mut reader).await?;
    if data_code != 354 {
        return Err(CoreError::Sync(format!(
            "SMTP DATA {data_code}: {data_msg}"
        )));
    }

    let raw = build_raw_rfc822(&account.email, message);
    let raw_str = String::from_utf8_lossy(&raw);
    let mut stuffed = String::with_capacity(raw_str.len() + 32);
    for line in raw_str.split("\r\n") {
        if line.starts_with('.') {
            stuffed.push('.');
        }
        stuffed.push_str(line);
        stuffed.push_str("\r\n");
    }
    stuffed.push_str(".\r\n");

    let stream = reader.get_mut();
    stream
        .write_all(stuffed.as_bytes())
        .await
        .map_err(|e| CoreError::Sync(format!("SMTP DATA write failed: {e}")))?;
    stream
        .flush()
        .await
        .map_err(|e| CoreError::Sync(format!("SMTP DATA flush failed: {e}")))?;

    let (done_code, done_msg) = read_smtp_reply(&mut reader).await?;
    if done_code != 250 {
        return Err(CoreError::Sync(format!(
            "SMTP DATA finish {done_code}: {done_msg}"
        )));
    }

    let _ = send_line(&mut reader, "QUIT").await;
    Ok(Some(done_msg.trim().to_string()))
}

pub async fn send_smtp_with_retry(
    account: &AccountConfig,
    credentials: &CredentialPayload,
    message: &ComposeMessage,
    policy: &RetryPolicy,
) -> CoreResult<Option<String>> {
    let endpoint = smtp_endpoint(account)?;
    let attempts = policy.max_attempts.max(1);
    let mut backoff_ms = policy.initial_backoff_ms.max(1);

    for attempt in 0..attempts {
        match send_smtp_once(&endpoint, account, credentials, message).await {
            Ok(res) => return Ok(res),
            Err(err @ CoreError::Auth(_)) => return Err(err),
            Err(err) => {
                if attempt + 1 < attempts {
                    tokio::time::sleep(Duration::from_millis(backoff_ms)).await;
                    backoff_ms = (backoff_ms * 2).min(policy.max_backoff_ms.max(backoff_ms));
                    continue;
                }
                return Err(err);
            }
        }
    }

    Err(CoreError::Sync("exhausted SMTP retry attempts".into()))
}
