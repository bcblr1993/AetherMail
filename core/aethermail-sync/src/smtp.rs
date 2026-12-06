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

const SMTP_IO_TIMEOUT: Duration = Duration::from_secs(30);

fn smtp_endpoint(account: &AccountConfig) -> CoreResult<ServerEndpoint> {
    if let Some(ep) = &account.smtp {
        return Ok(ep.clone());
    }
    ProviderPreset::for_provider(account.provider)
        .smtp
        .ok_or_else(|| CoreError::Validation("SMTP endpoint is not configured".into()))
}

fn password_creds(credentials: &CredentialPayload) -> CoreResult<(&str, &str, bool)> {
    match credentials {
        CredentialPayload::Password { username, secret } => {
            Ok((username.as_str(), secret.as_str(), false))
        }
        CredentialPayload::OAuth2 { access_token, .. } => Ok(("", access_token.as_str(), true)),
    }
}

async fn read_smtp_reply(reader: &mut BufReader<TransportStream>) -> CoreResult<(u16, String)> {
    let mut full = String::new();
    let mut buf = Vec::new();
    loop {
        buf.clear();
        let n = tokio::time::timeout(SMTP_IO_TIMEOUT, reader.read_until(b'\n', &mut buf))
            .await
            .map_err(|_| CoreError::Sync("SMTP reply timed out".into()))?
            .map_err(|e| CoreError::Sync(format!("SMTP read failed: {e}")))?;
        if n == 0 {
            return Err(CoreError::Sync("SMTP connection closed unexpectedly".into()));
        }
        let line = String::from_utf8_lossy(&buf);
        full.push_str(&line);
        let bytes = line.as_bytes();
        let is_final = bytes.len() >= 3
            && bytes[..3].iter().all(|b| b.is_ascii_digit())
            && (bytes.len() == 3 || matches!(bytes[3], b' ' | b'\r' | b'\n'));
        if is_final {
            let code = line[..3]
                .parse::<u16>()
                .map_err(|_| CoreError::Sync(format!("invalid SMTP reply: {line}")))?;
            return Ok((code, full));
        }
    }
}

async fn send_line(reader: &mut BufReader<TransportStream>, line: &str) -> CoreResult<()> {
    let stream = reader.get_mut();
    tokio::time::timeout(SMTP_IO_TIMEOUT, stream.write_all(format!("{line}\r\n").as_bytes()))
        .await
        .map_err(|_| CoreError::Sync("SMTP write timed out".into()))?
        .map_err(|e| CoreError::Sync(format!("SMTP write failed: {e}")))?;
    tokio::time::timeout(SMTP_IO_TIMEOUT, stream.flush())
        .await
        .map_err(|_| CoreError::Sync("SMTP flush timed out".into()))?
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
    let (code, mut ehlo_resp) = read_smtp_reply(&mut reader).await?;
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
        let (post_code, post_ehlo) = read_smtp_reply(&mut reader).await?;
        if post_code == 250 {
            ehlo_resp = post_ehlo;
        }
    }

    let (user, secret, is_oauth) = password_creds(credentials)?;
    let effective_user = if user.is_empty() {
        account.email.as_str()
    } else {
        user
    };

    let ehlo_upper = ehlo_resp.to_ascii_uppercase();
    let supports_xoauth2 = ehlo_upper.contains("XOAUTH2");
    let supports_plain = ehlo_upper.contains("PLAIN");
    let supports_login = ehlo_upper.contains("LOGIN");

    if is_oauth && supports_xoauth2 {
        let xoauth2 = STANDARD.encode(format!("user={effective_user}\x01auth=Bearer {secret}\x01\x01"));
        send_line(&mut reader, &format!("AUTH XOAUTH2 {xoauth2}")).await?;
        let (auth_code, auth_msg) = read_smtp_reply(&mut reader).await?;
        if auth_code == 334 {
            send_line(&mut reader, "").await?;
            let (err_code, err_msg) = read_smtp_reply(&mut reader).await?;
            return Err(CoreError::Auth(format!("SMTP XOAUTH2 failed {err_code}: {err_msg}")));
        }
        if auth_code == 535 {
            return Err(CoreError::Auth(format!("SMTP XOAUTH2 failed: {auth_msg}")));
        }
        if auth_code != 235 {
            return Err(CoreError::Sync(format!("SMTP XOAUTH2 failed {auth_code}: {auth_msg}")));
        }
    } else if supports_plain || !supports_login {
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

    let safe_from = account.email.replace(['\r', '\n'], "");
    send_line(&mut reader, &format!("MAIL FROM:<{safe_from}>")).await?;
    let (mail_code, mail_msg) = read_smtp_reply(&mut reader).await?;
    if mail_code != 250 {
        if (500..600).contains(&mail_code) {
            return Err(CoreError::Validation(format!(
                "SMTP MAIL FROM {mail_code}: {mail_msg}"
            )));
        }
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
        let safe_rcpt = rcpt.address.replace(['\r', '\n'], "");
        send_line(&mut reader, &format!("RCPT TO:<{safe_rcpt}>")).await?;
        let (rcpt_code, rcpt_msg) = read_smtp_reply(&mut reader).await?;
        if rcpt_code != 250 && rcpt_code != 251 {
            if (500..600).contains(&rcpt_code) {
                return Err(CoreError::Validation(format!(
                    "SMTP RCPT TO {rcpt_code}: {rcpt_msg}"
                )));
            }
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
    let normalized = raw_str.replace("\r\n", "\n");
    let mut stuffed = String::with_capacity(normalized.len() + 32);
    for line in normalized.split('\n') {
        if line.starts_with('.') {
            stuffed.push('.');
        }
        stuffed.push_str(line);
        stuffed.push_str("\r\n");
    }
    stuffed.push_str(".\r\n");

    let stream = reader.get_mut();
    tokio::time::timeout(SMTP_IO_TIMEOUT, stream.write_all(stuffed.as_bytes()))
        .await
        .map_err(|_| CoreError::Sync("SMTP DATA write timed out".into()))?
        .map_err(|e| CoreError::Sync(format!("SMTP DATA write failed: {e}")))?;
    tokio::time::timeout(SMTP_IO_TIMEOUT, stream.flush())
        .await
        .map_err(|_| CoreError::Sync("SMTP DATA flush timed out".into()))?
        .map_err(|e| CoreError::Sync(format!("SMTP DATA flush failed: {e}")))?;

    let (done_code, done_msg) = read_smtp_reply(&mut reader).await?;
    if done_code != 250 {
        if (500..600).contains(&done_code) {
            return Err(CoreError::Validation(format!(
                "SMTP DATA rejected {done_code}: {done_msg}"
            )));
        }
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
            Err(err @ (CoreError::Auth(_) | CoreError::Validation(_))) => return Err(err),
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
