use std::collections::HashMap;
use std::time::Duration;

use aethermail_types::{
    AccountConfig, CoreError, CoreEvent, CoreResult, CredentialPayload, EmailAddress, Folder,
    FolderRole, MessageMutation, ProviderKind, ProviderPreset, ServerEndpoint, SyncOutcome,
    SyncPhase, TlsMode,
};
use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use chrono::{DateTime, Duration as ChronoDuration, Utc};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::sync::{mpsc, watch};

use crate::tls::{TransportStream, connect_transport, upgrade_tls};
use crate::{FetchedMessage, RetryPolicy, SyncBatchOutcome, SyncOptions};

struct ImapSession {
    reader: BufReader<TransportStream>,
    tag_seq: u32,
}

#[derive(Debug)]
struct ImapResponse {
    untagged: Vec<String>,
    literals: Vec<(String, Vec<u8>)>,
    tagged_ok: bool,
    status_line: String,
}

const IMAP_IO_TIMEOUT: Duration = Duration::from_secs(30);
const IMAP_LITERAL_TIMEOUT: Duration = Duration::from_secs(90);

impl ImapSession {
    async fn connect(endpoint: &ServerEndpoint) -> CoreResult<Self> {
        let stream = connect_transport(&endpoint.host, endpoint.port, endpoint.tls).await?;
        let mut reader = BufReader::new(stream);
        let mut greeting = String::new();
        tokio::time::timeout(IMAP_IO_TIMEOUT, reader.read_line(&mut greeting))
            .await
            .map_err(|_| CoreError::Sync("IMAP server greeting timed out".into()))?
            .map_err(|e| CoreError::Sync(format!("IMAP greeting read failed: {e}")))?;
        if !greeting.starts_with("* OK") && !greeting.starts_with("* PREAUTH") {
            return Err(CoreError::Sync(format!("unexpected IMAP greeting: {greeting}")));
        }
        let mut session = Self { reader, tag_seq: 0 };
        if endpoint.tls == TlsMode::StartTls {
            let resp = session.command("STARTTLS").await?;
            if !resp.tagged_ok {
                return Err(CoreError::Sync(format!(
                    "IMAP STARTTLS rejected: {}",
                    resp.status_line
                )));
            }
            let inner = session.reader.into_inner();
            let tcp = match inner {
                TransportStream::Plain(tcp) => tcp,
                TransportStream::Tls(_) => {
                    return Err(CoreError::Sync(
                        "unexpected TLS stream before IMAP STARTTLS".into(),
                    ));
                }
            };
            let upgraded = upgrade_tls(tcp, &endpoint.host).await?;
            session.reader = BufReader::new(upgraded);
        }
        Ok(session)
    }

    fn next_tag(&mut self) -> String {
        self.tag_seq += 1;
        format!("A{:04}", self.tag_seq)
    }

    async fn read_lossy_line(&mut self, timeout: Duration) -> CoreResult<(usize, String)> {
        let mut buf = Vec::new();
        let n = tokio::time::timeout(timeout, self.reader.read_until(b'\n', &mut buf))
            .await
            .map_err(|_| CoreError::Sync("IMAP line read timed out".into()))?
            .map_err(|e| CoreError::Sync(format!("IMAP read failed: {e}")))?;
        let line = String::from_utf8_lossy(&buf)
            .trim_end_matches(&['\r', '\n'][..])
            .to_string();
        Ok((n, line))
    }

    async fn read_literal_bytes(&mut self, len: usize) -> CoreResult<Vec<u8>> {
        let mut lit_buf = vec![0u8; len];
        let mut offset = 0usize;
        while offset < len {
            let chunk_end = (offset + 65_536).min(len);
            let n = tokio::time::timeout(
                IMAP_LITERAL_TIMEOUT,
                self.reader.read(&mut lit_buf[offset..chunk_end]),
            )
            .await
            .map_err(|_| CoreError::Sync("IMAP literal read timed out".into()))?
            .map_err(|e| CoreError::Sync(format!("IMAP literal read failed: {e}")))?;
            if n == 0 {
                return Err(CoreError::Sync(
                    "IMAP server closed connection mid-literal".into(),
                ));
            }
            offset += n;
        }
        Ok(lit_buf)
    }

    async fn write_raw(&mut self, data: &str) -> CoreResult<()> {
        let stream = self.reader.get_mut();
        tokio::time::timeout(IMAP_IO_TIMEOUT, stream.write_all(data.as_bytes()))
            .await
            .map_err(|_| CoreError::Sync("IMAP write timed out".into()))?
            .map_err(|e| CoreError::Sync(format!("IMAP write failed: {e}")))?;
        tokio::time::timeout(IMAP_IO_TIMEOUT, stream.flush())
            .await
            .map_err(|_| CoreError::Sync("IMAP flush timed out".into()))?
            .map_err(|e| CoreError::Sync(format!("IMAP flush failed: {e}")))?;
        Ok(())
    }

    async fn command(&mut self, cmd: &str) -> CoreResult<ImapResponse> {
        let tag = self.next_tag();
        self.write_raw(&format!("{tag} {cmd}\r\n")).await?;

        let mut untagged = Vec::new();
        let mut literals = Vec::new();

        loop {
            let (n, current_line) = self.read_lossy_line(IMAP_IO_TIMEOUT).await?;
            if n == 0 {
                return Err(CoreError::Sync("IMAP server closed connection".into()));
            }

            if current_line.starts_with(&format!("{tag} ")) {
                let rest = &current_line[tag.len() + 1..];
                let ok = rest.to_ascii_uppercase().starts_with("OK");
                return Ok(ImapResponse {
                    untagged,
                    literals,
                    tagged_ok: ok,
                    status_line: current_line,
                });
            }

            if let Some(mut lit_len) = parse_literal_len(&current_line) {
                let mut combined_hdr = current_line.clone();
                loop {
                    let lit_buf = self.read_literal_bytes(lit_len).await?;
                    let (tn, tail) = self.read_lossy_line(IMAP_IO_TIMEOUT).await?;
                    let next_lit = if tn > 0 { parse_literal_len(&tail) } else { None };
                    if tn > 0 && next_lit.is_none() && !tail.starts_with(&format!("{tag} ")) {
                        combined_hdr = format!("{combined_hdr} {}", tail.trim());
                    }
                    literals.push((combined_hdr.clone(), lit_buf));
                    if let Some(next_len) = next_lit {
                        combined_hdr = format!("{combined_hdr} {}", tail.trim());
                        lit_len = next_len;
                        continue;
                    }
                    if tn > 0 && tail.starts_with(&format!("{tag} ")) {
                        let rest = &tail[tag.len() + 1..];
                        let ok = rest.to_ascii_uppercase().starts_with("OK");
                        return Ok(ImapResponse {
                            untagged,
                            literals,
                            tagged_ok: ok,
                            status_line: tail,
                        });
                    }
                    break;
                }
            } else {
                untagged.push(current_line);
            }
        }
    }
}

fn parse_literal_len(line: &str) -> Option<usize> {
    if !line.ends_with('}') {
        return None;
    }
    let open = line.rfind('{')?;
    let inner = line[open + 1..line.len() - 1].trim_end_matches('+');
    inner.parse::<usize>().ok()
}

fn imap_endpoint(account: &AccountConfig) -> CoreResult<ServerEndpoint> {
    if let Some(ep) = &account.imap {
        return Ok(ep.clone());
    }
    ProviderPreset::for_provider(account.provider)
        .imap
        .ok_or_else(|| CoreError::Validation("IMAP endpoint is not configured".into()))
}

fn password_creds(credentials: &CredentialPayload) -> CoreResult<(&str, &str, bool)> {
    match credentials {
        CredentialPayload::Password { username, secret } => {
            Ok((username.as_str(), secret.as_str(), false))
        }
        CredentialPayload::OAuth2 { access_token, .. } => Ok(("", access_token.as_str(), true)),
    }
}

fn emit(tx: Option<&mpsc::UnboundedSender<CoreEvent>>, ev: CoreEvent) {
    if let Some(sender) = tx {
        let _ = sender.send(ev);
    }
}

/// Decodes IMAP Modified UTF-7 (RFC 3501 §5.1.3) folder names such as `&V4NXPpCuTvY-`.
pub fn decode_imap_mutf7(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    let bytes = input.as_bytes();
    let mut i = 0usize;
    while i < bytes.len() {
        if bytes[i] == b'&' {
            if let Some(rel_end) = bytes[i + 1..].iter().position(|&b| b == b'-') {
                let end = i + 1 + rel_end;
                if end == i + 1 {
                    out.push('&');
                } else {
                    let b64_part: String = input[i + 1..end]
                        .chars()
                        .map(|c| if c == ',' { '/' } else { c })
                        .collect();
                    let padded = match b64_part.len() % 4 {
                        2 => format!("{b64_part}=="),
                        3 => format!("{b64_part}="),
                        _ => b64_part,
                    };
                    if let Ok(raw) = STANDARD.decode(padded.as_bytes()) {
                        let utf16: Vec<u16> = raw
                            .chunks_exact(2)
                            .map(|c| u16::from_be_bytes([c[0], c[1]]))
                            .collect();
                        out.push_str(&String::from_utf16_lossy(&utf16));
                    } else {
                        out.push_str(&input[i..=end]);
                    }
                }
                i = end + 1;
                continue;
            }
        }
        if let Some(ch) = input[i..].chars().next() {
            out.push(ch);
            i += ch.len_utf8();
        } else {
            break;
        }
    }
    out
}

fn map_imap_role(flags: &str, name: &str) -> FolderRole {
    let fl = flags.to_ascii_lowercase();
    let nl = name.to_ascii_lowercase();
    if nl == "inbox" {
        FolderRole::Inbox
    } else if fl.contains("\\sent") || nl.contains("sent") || name.contains("已发送") {
        FolderRole::Sent
    } else if fl.contains("\\drafts") || nl.contains("draft") || name.contains("草稿") {
        FolderRole::Drafts
    } else if fl.contains("\\trash")
        || nl.contains("deleted")
        || nl.contains("trash")
        || name.contains("已删除")
        || name.contains("废纸篓")
    {
        FolderRole::Trash
    } else if fl.contains("\\junk") || nl.contains("junk") || nl.contains("spam") || name.contains("垃圾") {
        FolderRole::Spam
    } else if fl.contains("\\archive") || nl.contains("archive") || name.contains("归档") {
        FolderRole::Archive
    } else if fl.contains("\\flagged") || nl.contains("starred") || name.contains("星标") {
        FolderRole::Starred
    } else if fl.contains("\\all") || nl.contains("all mail") {
        FolderRole::AllMail
    } else {
        FolderRole::Custom
    }
}

fn parse_list_folders(
    account_id: &str,
    untagged: &[String],
    literals: &[(String, Vec<u8>)],
) -> Vec<Folder> {
    let mut folders = Vec::new();
    let mut lines: Vec<String> = untagged.to_vec();
    for (hdr, bytes) in literals {
        if hdr.to_ascii_uppercase().starts_with("* LIST ") {
            let decoded_lit = String::from_utf8_lossy(bytes);
            if let Some(brace) = hdr.rfind('{') {
                lines.push(format!("{}\"{}\"", &hdr[..brace], decoded_lit));
            }
        }
    }
    for line in &lines {
        if !line.to_ascii_uppercase().starts_with("* LIST ") {
            continue;
        }
        let open_paren = line.find('(');
        let close_paren = open_paren.and_then(|s| line[s..].find(')').map(|e| s + e));
        let (flags, after_flags) = match (open_paren, close_paren) {
            (Some(s), Some(e)) => (&line[s + 1..e], line[e + 1..].trim()),
            _ => ("", line.trim()),
        };
        if flags.to_ascii_lowercase().contains("\\noselect") {
            continue;
        }

        // Skip hierarchy delimiter (`"/"`, `"."`, or `NIL `) to reach the mailbox name token.
        let rest = if after_flags.starts_with('"') {
            if let Some(end_delim) = after_flags[1..].find('"') {
                after_flags[end_delim + 2..].trim()
            } else {
                continue;
            }
        } else if let Some(after_nil) = after_flags
            .strip_prefix("NIL ")
            .or_else(|| after_flags.strip_prefix("nil "))
            .or_else(|| after_flags.strip_prefix("NIL\t"))
        {
            after_nil.trim()
        } else {
            let mut parts = after_flags.splitn(2, char::is_whitespace);
            let _ = parts.next();
            parts.next().unwrap_or("").trim()
        };

        let raw_name = if rest.starts_with('"') && rest.ends_with('"') && rest.len() >= 2 {
            rest[1..rest.len() - 1]
                .replace("\\\"", "\"")
                .replace("\\\\", "\\")
        } else {
            rest.trim_matches('"').to_string()
        };

        if raw_name.is_empty() {
            continue;
        }
        let decoded_name = decode_imap_mutf7(&raw_name);
        folders.push(Folder {
            id: format!("{account_id}::{raw_name}"),
            account_id: account_id.to_string(),
            role: map_imap_role(flags, &decoded_name),
            remote_id: raw_name,
            name: decoded_name,
            unread_count: 0,
            total_count: 0,
            uid_validity: None,
            sync_cursor: None,
        });
    }
    folders
}

fn parse_uid_validity(untagged: &[String]) -> Option<u32> {
    for line in untagged {
        let upper = line.to_ascii_uppercase();
        if let Some(idx) = upper.find("[UIDVALIDITY ") {
            let rest = &upper[idx + "[UIDVALIDITY ".len()..];
            let digits: String = rest.chars().take_while(|c| c.is_ascii_digit()).collect();
            if let Ok(val) = digits.parse::<u32>() {
                return Some(val);
            }
        }
    }
    None
}

fn parse_search_uids(untagged: &[String]) -> Vec<u32> {
    let mut uids = Vec::new();
    for line in untagged {
        if line.to_ascii_uppercase().starts_with("* SEARCH") {
            for tok in line.split_whitespace().skip(2) {
                if let Ok(uid) = tok.parse::<u32>() {
                    uids.push(uid);
                }
            }
        }
    }
    uids
}

fn extract_uid_from_fetch_header(line: &str) -> Option<u32> {
    let upper = line.to_ascii_uppercase();
    let idx = upper.find("UID ")?;
    let rest = &line[idx + 4..];
    let digits: String = rest.chars().take_while(|c| c.is_ascii_digit()).collect();
    digits.parse::<u32>().ok()
}

fn quick_header_value(raw: &[u8], header_name: &str) -> String {
    let text = String::from_utf8_lossy(raw);
    for line in text.lines() {
        if line.trim().is_empty() {
            break;
        }
        if let Some((k, v)) = line.split_once(':') {
            if k.trim().eq_ignore_ascii_case(header_name) {
                return v.trim().to_string();
            }
        }
    }
    String::new()
}

fn parse_internaldate_from_fetch(line: &str) -> Option<DateTime<Utc>> {
    let upper = line.to_ascii_uppercase();
    let idx = upper.find("INTERNALDATE \"")?;
    let rest = &line[idx + "INTERNALDATE \"".len()..];
    let end = rest.find('"')?;
    let raw_date = rest[..end].trim();
    DateTime::parse_from_str(raw_date, "%d-%b-%Y %H:%M:%S %z")
        .or_else(|_| DateTime::parse_from_str(raw_date, "%e-%b-%Y %H:%M:%S %z"))
        .ok()
        .map(|dt| dt.with_timezone(&Utc))
}

fn parse_address_pair(raw: &str) -> EmailAddress {
    let trimmed = raw.trim();
    if let (Some(lt), Some(gt)) = (trimmed.rfind('<'), trimmed.rfind('>')) {
        if lt < gt {
            let name = trimmed[..lt].trim().trim_matches('"').trim();
            return EmailAddress {
                name: if name.is_empty() {
                    None
                } else {
                    Some(name.to_string())
                },
                address: trimmed[lt + 1..gt].trim().to_string(),
            };
        }
    }
    EmailAddress {
        name: None,
        address: trimmed.to_string(),
    }
}

fn build_fetched_from_raw(
    uid: u32,
    folder: &str,
    raw: Vec<u8>,
    is_read: bool,
    is_starred: bool,
    internal_date: Option<DateTime<Utc>>,
) -> FetchedMessage {
    let subject = quick_header_value(&raw, "Subject");
    let from_raw = quick_header_value(&raw, "From");
    let date_hdr = quick_header_value(&raw, "Date");
    let parsed_date = DateTime::parse_from_rfc2822(date_hdr.trim())
        .ok()
        .map(|dt| dt.with_timezone(&Utc));
    let received_at = internal_date.or(parsed_date).unwrap_or_else(Utc::now);

    let snippet = String::from_utf8_lossy(&raw)
        .split("\r\n\r\n")
        .nth(1)
        .unwrap_or("")
        .chars()
        .take(120)
        .collect();

    FetchedMessage {
        remote_id: uid.to_string(),
        thread_id: None,
        folder_remote_id: folder.to_string(),
        uid: Some(uid),
        subject,
        from: parse_address_pair(&from_raw),
        to: Vec::new(),
        cc: Vec::new(),
        snippet,
        received_at,
        sent_at: parsed_date.or(Some(received_at)),
        is_read,
        is_starred,
        has_attachments: false,
        labels: Vec::new(),
        text_body: None,
        html_body: None,
        raw_rfc822: Some(raw),
    }
}

async fn login_and_handshake(
    session: &mut ImapSession,
    account: &AccountConfig,
    credentials: &CredentialPayload,
) -> CoreResult<String> {
    let (user, secret, is_oauth) = password_creds(credentials)?;
    let effective_user = if user.is_empty() {
        account.email.as_str()
    } else {
        user
    };

    let cap_resp = session.command("CAPABILITY").await?;
    let mut caps_upper = cap_resp.untagged.join(" ").to_ascii_uppercase();

    if is_oauth && caps_upper.contains("AUTH=XOAUTH2") {
        let xoauth2 = STANDARD.encode(format!("user={effective_user}\x01auth=Bearer {secret}\x01\x01"));
        let tag = session.next_tag();
        session
            .write_raw(&format!("{tag} AUTHENTICATE XOAUTH2 {xoauth2}\r\n"))
            .await?;
        loop {
            let (n, line) = session.read_lossy_line(IMAP_IO_TIMEOUT).await?;
            if n == 0 {
                return Err(CoreError::Sync("IMAP closed during XOAUTH2 auth".into()));
            }
            if line.starts_with('+') {
                session.write_raw("\r\n").await?;
                continue;
            }
            if line.starts_with(&format!("{tag} ")) {
                let ok = line[tag.len() + 1..].to_ascii_uppercase().starts_with("OK");
                if !ok {
                    return Err(CoreError::Auth(format!(
                        "IMAP XOAUTH2 authentication failed: {line}"
                    )));
                }
                break;
            }
        }
    } else {
        let escaped_user = effective_user.replace('\\', "\\\\").replace('"', "\\\"");
        let escaped_secret = secret.replace('\\', "\\\\").replace('"', "\\\"");
        let login_resp = session
            .command(&format!("LOGIN \"{escaped_user}\" \"{escaped_secret}\""))
            .await?;
        if !login_resp.tagged_ok {
            let upper = login_resp.status_line.to_ascii_uppercase();
            if upper.contains("AUTHENTICATIONFAILED")
                || upper.contains("AUTHORIZATIONFAILED")
                || upper.contains("AUTH")
                || upper.contains("LOGIN")
                || upper.contains("PASSWORD")
            {
                return Err(CoreError::Auth(format!(
                    "IMAP authentication failed (for QQ/163/iCloud use an app-specific authorization password): {}",
                    login_resp.status_line
                )));
            }
            return Err(CoreError::Sync(format!(
                "IMAP LOGIN rejected: {}",
                login_resp.status_line
            )));
        }
    }

    if !caps_upper.contains("UIDPLUS") {
        if let Ok(post_cap) = session.command("CAPABILITY").await {
            caps_upper = post_cap.untagged.join(" ").to_ascii_uppercase();
        }
    }

    let email_lower = account.email.to_ascii_lowercase();
    let needs_imap_id = matches!(account.provider, ProviderKind::NetEase163 | ProviderKind::QQ)
        || (caps_upper.contains("ID")
            && (email_lower.ends_with("@163.com")
                || email_lower.ends_with("@126.com")
                || email_lower.ends_with("@yeah.net")
                || email_lower.ends_with("@qq.com")));
    if needs_imap_id {
        let _ = session
            .command(
                "ID (\"name\" \"AetherMail\" \"version\" \"1.6.0\" \"vendor\" \"AetherMail\" \"support-email\" \"support@aethermail.local\")",
            )
            .await?;
    }

    Ok(caps_upper)
}

async fn command_with_throttle_retry(
    session: &mut ImapSession,
    cmd: &str,
    policy: &RetryPolicy,
) -> CoreResult<ImapResponse> {
    let attempts = policy.max_attempts.max(1);
    let mut backoff_ms = policy.initial_backoff_ms.max(1);

    for attempt in 0..attempts {
        let resp = session.command(cmd).await?;
        if resp.tagged_ok {
            return Ok(resp);
        }
        let upper = resp.status_line.to_ascii_uppercase();
        if upper.contains("AUTHENTICATIONFAILED") {
            return Err(CoreError::Auth(resp.status_line));
        }
        if (upper.contains("THROTTLED") || upper.contains("TRYAGAIN")) && attempt + 1 < attempts {
            tokio::time::sleep(Duration::from_millis(backoff_ms)).await;
            backoff_ms = (backoff_ms * 2).min(policy.max_backoff_ms.max(backoff_ms));
            continue;
        }
        return Err(CoreError::Sync(format!("IMAP command `{cmd}` failed: {}", resp.status_line)));
    }

    Err(CoreError::Sync("exhausted IMAP retry attempts".into()))
}

pub async fn sync_imap(
    account: &AccountConfig,
    credentials: &CredentialPayload,
    options: &SyncOptions,
    event_tx: Option<&mpsc::UnboundedSender<CoreEvent>>,
) -> CoreResult<SyncBatchOutcome> {
    emit(
        event_tx,
        CoreEvent::SyncStarted {
            account_id: account.id.clone(),
            phase: options.phase,
        },
    );

    let res = sync_imap_inner(account, credentials, options, event_tx).await;
    if let Err(err) = &res {
        emit(
            event_tx,
            CoreEvent::SyncFailed {
                account_id: account.id.clone(),
                error: err.to_string(),
                auth_expired: matches!(err, CoreError::Auth(_)),
            },
        );
    }
    res
}

async fn sync_imap_inner(
    account: &AccountConfig,
    credentials: &CredentialPayload,
    options: &SyncOptions,
    event_tx: Option<&mpsc::UnboundedSender<CoreEvent>>,
) -> CoreResult<SyncBatchOutcome> {
    let endpoint = imap_endpoint(account)?;
    let mut session = ImapSession::connect(&endpoint).await?;
    let _caps = login_and_handshake(&mut session, account, credentials).await?;

    let list_resp = session.command("LIST \"\" \"*\"").await?;
    let mut folders = parse_list_folders(&account.id, &list_resp.untagged, &list_resp.literals);

    let sel_resp = session.command("SELECT \"INBOX\"").await?;
    if !sel_resp.tagged_ok {
        return Err(CoreError::Sync(format!(
            "IMAP SELECT INBOX failed (check IMAP access / authorization code settings): {}",
            sel_resp.status_line
        )));
    }
    let inbox_uid_validity = parse_uid_validity(&sel_resp.untagged);
    if let Some(uv) = inbox_uid_validity
        && let Some(inbox_folder) = folders.iter_mut().find(|f| f.role == FolderRole::Inbox)
    {
        inbox_folder.uid_validity = Some(uv);
    }

    let uidvalidity_changed = options
        .expected_uid_validity
        .zip(inbox_uid_validity)
        .is_some_and(|(prev, curr)| prev != curr);

    let uidnext_floor: Option<u32> = if uidvalidity_changed {
        None
    } else {
        options
            .cursor
            .as_deref()
            .and_then(|c| c.strip_prefix("uidnext:"))
            .and_then(|s| s.parse::<u32>().ok())
    };

    let search_cmd = match options.phase {
        SyncPhase::HeadersFast => {
            let since_date = Utc::now() - ChronoDuration::days(options.hot_window_days.max(1) as i64);
            format!("UID SEARCH SINCE {}", since_date.format("%d-%b-%Y"))
        }
        SyncPhase::Incremental => {
            if let Some(floor) = uidnext_floor {
                format!("UID SEARCH UID {floor}:*")
            } else {
                "UID SEARCH ALL".to_string()
            }
        }
        SyncPhase::BodiesBackfill => {
            if let Some(days) = options.history_days.filter(|&d| d > 0) {
                let since_date = Utc::now() - ChronoDuration::days(days as i64);
                format!("UID SEARCH SINCE {}", since_date.format("%d-%b-%Y"))
            } else {
                "UID SEARCH ALL".to_string()
            }
        }
        SyncPhase::IdlePush => "UID SEARCH ALL".to_string(),
    };

    let search_resp =
        command_with_throttle_retry(&mut session, &search_cmd, &options.retry_policy).await?;
    let mut uids = parse_search_uids(&search_resp.untagged);
    if let Some(floor) = uidnext_floor {
        if options.phase == SyncPhase::Incremental {
            uids.retain(|&uid| uid >= floor);
        }
    }
    if let Some(ceiling) = options.before_uid {
        uids.retain(|&uid| uid < ceiling);
    }
    let total_matching = uids.len() as u32;
    let mut has_more_history = false;
    if let Some(limit) = options.batch_limit {
        let cap = limit as usize;
        if cap > 0 && uids.len() > cap {
            if options.phase == SyncPhase::BodiesBackfill {
                has_more_history = true;
            }
            uids = uids[uids.len() - cap..].to_vec();
        }
    }

    let fetch_item = match options.phase {
        SyncPhase::HeadersFast => "(UID FLAGS INTERNALDATE BODY.PEEK[HEADER])",
        SyncPhase::BodiesBackfill | SyncPhase::Incremental | SyncPhase::IdlePush => {
            "(UID FLAGS INTERNALDATE BODY.PEEK[])"
        }
    };

    let mut fetched_messages = Vec::new();
    for uid_chunk in uids.chunks(10) {
        let uid_set = uid_chunk
            .iter()
            .map(ToString::to_string)
            .collect::<Vec<_>>()
            .join(",");
        let fetch_resp = match command_with_throttle_retry(
            &mut session,
            &format!("UID FETCH {uid_set} {fetch_item}"),
            &options.retry_policy,
        )
        .await
        {
            Ok(r) => r,
            Err(err) => {
                if uid_chunk.len() == 1 {
                    return Err(err);
                }
                // Fall back to individual fetches if a batch failed due to one corrupt message.
                let mut fallback = Vec::new();
                for single_uid in uid_chunk {
                    if let Ok(single_resp) = command_with_throttle_retry(
                        &mut session,
                        &format!("UID FETCH {single_uid} {fetch_item}"),
                        &options.retry_policy,
                    )
                    .await
                    {
                        for (idx, (hdr_line, bytes)) in single_resp.literals.into_iter().enumerate() {
                            let parsed_uid = extract_uid_from_fetch_header(&hdr_line).unwrap_or(*single_uid);
                            let is_read = hdr_line.contains("\\Seen");
                            let is_starred = hdr_line.contains("\\Flagged");
                            let internal_date = parse_internaldate_from_fetch(&hdr_line);
                            let _ = idx;
                            fallback.push(build_fetched_from_raw(
                                parsed_uid,
                                "INBOX",
                                bytes,
                                is_read,
                                is_starred,
                                internal_date,
                            ));
                        }
                    }
                }
                fetched_messages.extend(fallback);
                continue;
            }
        };
        for (idx, (hdr_line, bytes)) in fetch_resp.literals.into_iter().enumerate() {
            let fallback_uid = uid_chunk.get(idx).copied().unwrap_or(0);
            let parsed_uid = extract_uid_from_fetch_header(&hdr_line).unwrap_or(fallback_uid);
            let is_read = hdr_line.contains("\\Seen");
            let is_starred = hdr_line.contains("\\Flagged");
            let internal_date = parse_internaldate_from_fetch(&hdr_line);
            fetched_messages.push(build_fetched_from_raw(
                parsed_uid,
                "INBOX",
                bytes,
                is_read,
                is_starred,
                internal_date,
            ));
        }
        emit(
            event_tx,
            CoreEvent::SyncProgress {
                account_id: account.id.clone(),
                folder_id: Some("INBOX".to_string()),
                fetched: fetched_messages.len() as u32,
                total_hint: Some(total_matching),
                phase: options.phase,
            },
        );
    }

    let oldest_uid = fetched_messages.iter().filter_map(|m| m.uid).min();

    let mut folder_cursors: HashMap<String, String> = HashMap::new();
    // Best-effort incremental sync of Sent / Archive / Trash so sent & archived views stay fresh
    // without re-downloading identical UIDs on every incremental poll.
    if options.phase != SyncPhase::HeadersFast && options.before_uid.is_none() {
        let secondary_roles = [FolderRole::Sent, FolderRole::Archive, FolderRole::Trash];
        for target_role in secondary_roles {
            if let Some(sec_folder) = folders.iter().find(|f| f.role == target_role) {
                let escaped_box = sec_folder.remote_id.replace('\\', "\\\\").replace('"', "\\\"");
                if let Ok(sel) = session.command(&format!("SELECT \"{escaped_box}\"")).await
                    && sel.tagged_ok
                {
                    let sec_floor: Option<u32> = options
                        .folder_cursors
                        .get(&sec_folder.remote_id)
                        .and_then(|c| c.strip_prefix("uidnext:"))
                        .and_then(|s| s.parse::<u32>().ok());
                    let sec_search_cmd = match sec_floor {
                        Some(floor) => format!("UID SEARCH UID {floor}:*"),
                        None => "UID SEARCH ALL".to_string(),
                    };
                    if let Ok(sr) = session.command(&sec_search_cmd).await {
                        let mut sec_uids = parse_search_uids(&sr.untagged);
                        if let Some(floor) = sec_floor {
                            sec_uids.retain(|&uid| uid >= floor);
                        }
                        if sec_floor.is_none() {
                            let cap = 10usize;
                            if sec_uids.len() > cap {
                                sec_uids = sec_uids[sec_uids.len() - cap..].to_vec();
                            }
                        }
                        if let Some(&sec_max) = sec_uids.iter().max() {
                            let next_f = sec_max.saturating_add(1).max(sec_floor.unwrap_or(1));
                            folder_cursors.insert(
                                sec_folder.remote_id.clone(),
                                format!("uidnext:{next_f}"),
                            );
                        } else if let Some(floor) = sec_floor {
                            folder_cursors.insert(
                                sec_folder.remote_id.clone(),
                                format!("uidnext:{floor}"),
                            );
                        }
                        if !sec_uids.is_empty() {
                            let uid_set = sec_uids
                                .iter()
                                .map(ToString::to_string)
                                .collect::<Vec<_>>()
                                .join(",");
                            if let Ok(fr) = command_with_throttle_retry(
                                &mut session,
                                &format!("UID FETCH {uid_set} (UID FLAGS INTERNALDATE BODY.PEEK[])"),
                                &options.retry_policy,
                            )
                            .await
                            {
                                for (idx, (hdr_line, bytes)) in fr.literals.into_iter().enumerate() {
                                    let fallback_uid = sec_uids.get(idx).copied().unwrap_or(0);
                                    let parsed_uid =
                                        extract_uid_from_fetch_header(&hdr_line).unwrap_or(fallback_uid);
                                    let is_read = hdr_line.contains("\\Seen");
                                    let is_starred = hdr_line.contains("\\Flagged");
                                    let internal_date = parse_internaldate_from_fetch(&hdr_line);
                                    fetched_messages.push(build_fetched_from_raw(
                                        parsed_uid,
                                        &sec_folder.remote_id,
                                        bytes,
                                        is_read,
                                        is_starred,
                                        internal_date,
                                    ));
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    let _ = session.command("LOGOUT").await;

    let min_uid = uids.iter().copied().min().unwrap_or(1);
    let max_uid = uids.iter().copied().max().unwrap_or(0);
    let next_cursor = match options.phase {
        SyncPhase::HeadersFast => Some(format!("backfill:min_uid={min_uid}")),
        SyncPhase::Incremental => {
            if let Some(floor) = uidnext_floor {
                Some(format!("uidnext:{}", max_uid.saturating_add(1).max(floor)))
            } else {
                Some(format!("uidnext:{}", max_uid + 1))
            }
        }
        _ => Some(format!("uidnext:{}", max_uid + 1)),
    };

    let new_messages = fetched_messages.len() as u32;
    if new_messages > 0 {
        emit(
            event_tx,
            CoreEvent::MessagesChanged {
                account_id: account.id.clone(),
                folder_id: Some("INBOX".to_string()),
                message_ids: fetched_messages.iter().map(|m| m.remote_id.clone()).collect(),
            },
        );
    }

    emit(
        event_tx,
        CoreEvent::SyncCompleted {
            account_id: account.id.clone(),
            new_messages,
            updated_messages: 0,
            phase: options.phase,
        },
    );

    Ok(SyncBatchOutcome {
        outcome: SyncOutcome {
            new_messages,
            updated_messages: 0,
            next_cursor,
        },
        phase: options.phase,
        folders,
        fetched_messages,
        deleted_remote_ids: Vec::new(),
        updated_credentials: None,
        oldest_uid,
        next_page_token: None,
        has_more_history,
        total_remote_hint: Some(total_matching),
        uid_validity: inbox_uid_validity,
        folder_cursors,
    })
}

async fn expunge_uids(session: &mut ImapSession, uid_set: &str, supports_uidplus: bool) -> CoreResult<()> {
    let resp = if supports_uidplus {
        session.command(&format!("UID EXPUNGE {uid_set}")).await?
    } else {
        session.command("EXPUNGE").await?
    };
    if !resp.tagged_ok {
        return Err(CoreError::Sync(format!(
            "IMAP EXPUNGE failed: {}",
            resp.status_line
        )));
    }
    Ok(())
}

pub async fn mutate_imap(
    account: &AccountConfig,
    credentials: &CredentialPayload,
    folder_remote_id: Option<&str>,
    remote_ids: &[String],
    mutation: &MessageMutation,
) -> CoreResult<()> {
    let endpoint = imap_endpoint(account)?;
    let mut session = ImapSession::connect(&endpoint).await?;
    let caps = login_and_handshake(&mut session, account, credentials).await?;
    let supports_uidplus = caps.contains("UIDPLUS");
    let folder = folder_remote_id.unwrap_or("INBOX");
    let escaped_folder = folder.replace('\\', "\\\\").replace('"', "\\\"");
    let sel_resp = session.command(&format!("SELECT \"{escaped_folder}\"")).await?;
    if !sel_resp.tagged_ok {
        return Err(CoreError::Sync(format!(
            "IMAP SELECT `{folder}` failed for mutation: {}",
            sel_resp.status_line
        )));
    }

    let uid_set = remote_ids.join(",");
    if !uid_set.is_empty() {
        match mutation {
            MessageMutation::MarkRead(true) => {
                let r = session
                    .command(&format!("UID STORE {uid_set} +FLAGS.SILENT (\\Seen)"))
                    .await?;
                if !r.tagged_ok {
                    return Err(CoreError::Sync(format!("IMAP MarkRead failed: {}", r.status_line)));
                }
            }
            MessageMutation::MarkRead(false) => {
                let r = session
                    .command(&format!("UID STORE {uid_set} -FLAGS.SILENT (\\Seen)"))
                    .await?;
                if !r.tagged_ok {
                    return Err(CoreError::Sync(format!("IMAP MarkUnread failed: {}", r.status_line)));
                }
            }
            MessageMutation::MarkStarred(true) => {
                let r = session
                    .command(&format!("UID STORE {uid_set} +FLAGS.SILENT (\\Flagged)"))
                    .await?;
                if !r.tagged_ok {
                    return Err(CoreError::Sync(format!("IMAP Star failed: {}", r.status_line)));
                }
            }
            MessageMutation::MarkStarred(false) => {
                let r = session
                    .command(&format!("UID STORE {uid_set} -FLAGS.SILENT (\\Flagged)"))
                    .await?;
                if !r.tagged_ok {
                    return Err(CoreError::Sync(format!("IMAP Unstar failed: {}", r.status_line)));
                }
            }
            MessageMutation::MoveToFolder { folder_id } => {
                let escaped_target = folder_id.replace('\\', "\\\\").replace('"', "\\\"");
                let moved = match session
                    .command(&format!("UID MOVE {uid_set} \"{escaped_target}\""))
                    .await
                {
                    Ok(resp) => resp.tagged_ok,
                    Err(_) => false,
                };
                if !moved {
                    let copy_resp = session
                        .command(&format!("UID COPY {uid_set} \"{escaped_target}\""))
                        .await?;
                    if !copy_resp.tagged_ok {
                        return Err(CoreError::Sync(format!(
                            "IMAP MOVE/COPY to `{folder_id}` failed: {}",
                            copy_resp.status_line
                        )));
                    }
                    let del_resp = session
                        .command(&format!("UID STORE {uid_set} +FLAGS.SILENT (\\Deleted)"))
                        .await?;
                    if !del_resp.tagged_ok {
                        return Err(CoreError::Sync(format!(
                            "IMAP STORE \\Deleted failed after COPY: {}",
                            del_resp.status_line
                        )));
                    }
                    expunge_uids(&mut session, &uid_set, supports_uidplus).await?;
                }
            }
            MessageMutation::Delete { permanent: true } => {
                let del_resp = session
                    .command(&format!("UID STORE {uid_set} +FLAGS.SILENT (\\Deleted)"))
                    .await?;
                if !del_resp.tagged_ok {
                    return Err(CoreError::Sync(format!(
                        "IMAP permanent delete STORE failed: {}",
                        del_resp.status_line
                    )));
                }
                expunge_uids(&mut session, &uid_set, supports_uidplus).await?;
            }
            MessageMutation::Delete { permanent: false } => {
                let moved = match session.command(&format!("UID MOVE {uid_set} \"Trash\"")).await {
                    Ok(resp) => resp.tagged_ok,
                    Err(_) => false,
                };
                if !moved {
                    let copy_resp = session
                        .command(&format!("UID COPY {uid_set} \"Trash\""))
                        .await?;
                    if !copy_resp.tagged_ok {
                        return Err(CoreError::Sync(format!(
                            "IMAP Trash MOVE/COPY failed: {}",
                            copy_resp.status_line
                        )));
                    }
                    let del_resp = session
                        .command(&format!("UID STORE {uid_set} +FLAGS.SILENT (\\Deleted)"))
                        .await?;
                    if !del_resp.tagged_ok {
                        return Err(CoreError::Sync(format!(
                            "IMAP STORE \\Deleted failed: {}",
                            del_resp.status_line
                        )));
                    }
                    expunge_uids(&mut session, &uid_set, supports_uidplus).await?;
                }
            }
            MessageMutation::AddLabel(_) | MessageMutation::RemoveLabel(_) => {}
        }
    }
    let _ = session.command("LOGOUT").await;
    Ok(())
}

pub async fn watch_imap_idle(
    account: &AccountConfig,
    credentials: &CredentialPayload,
    folder: &str,
    event_tx: mpsc::UnboundedSender<CoreEvent>,
    shutdown: watch::Receiver<bool>,
) -> CoreResult<()> {
    watch_imap_idle_with_keepalive(account, credentials, folder, event_tx, shutdown, 240).await
}

pub async fn watch_imap_idle_with_keepalive(
    account: &AccountConfig,
    credentials: &CredentialPayload,
    folder: &str,
    event_tx: mpsc::UnboundedSender<CoreEvent>,
    mut shutdown: watch::Receiver<bool>,
    keepalive_secs: u64,
) -> CoreResult<()> {
    if *shutdown.borrow() {
        return Ok(());
    }
    let endpoint = imap_endpoint(account)?;
    let mut session = tokio::select! {
        _ = shutdown.changed() => {
            if *shutdown.borrow() {
                return Ok(());
            }
            ImapSession::connect(&endpoint).await?
        }
        res = ImapSession::connect(&endpoint) => res?,
    };
    tokio::select! {
        _ = shutdown.changed() => {
            if *shutdown.borrow() {
                return Ok(());
            }
            login_and_handshake(&mut session, account, credentials).await?;
        }
        res = login_and_handshake(&mut session, account, credentials) => {
            res?;
        }
    }
    let escaped_folder = folder.replace('\\', "\\\\").replace('"', "\\\"");
    let select_cmd = format!("SELECT \"{escaped_folder}\"");
    let sel_resp = tokio::select! {
        _ = shutdown.changed() => {
            if *shutdown.borrow() {
                return Ok(());
            }
            session.command(&select_cmd).await?
        }
        res = session.command(&select_cmd) => res?,
    };
    if !sel_resp.tagged_ok {
        return Err(CoreError::Sync(format!(
            "IMAP IDLE SELECT `{folder}` failed: {}",
            sel_resp.status_line
        )));
    }

    let keepalive = Duration::from_secs(keepalive_secs.max(1));
    let mut connection_lost = false;

    while !*shutdown.borrow() {
        let tag = session.next_tag();
        session.write_raw(&format!("{tag} IDLE\r\n")).await?;

        let (ack_n, ack_line) = session.read_lossy_line(IMAP_IO_TIMEOUT).await?;
        if ack_n == 0 {
            connection_lost = true;
            break;
        }
        if ack_line.starts_with(&format!("{tag} ")) {
            return Err(CoreError::Sync(format!(
                "IMAP IDLE rejected by server: {ack_line}"
            )));
        }

        let mut push_exists: Option<u32> = None;
        let mut buf = Vec::new();
        loop {
            buf.clear();
            tokio::select! {
                _ = shutdown.changed() => {
                    if *shutdown.borrow() {
                        break;
                    }
                }
                _ = tokio::time::sleep(keepalive) => {
                    // RFC 2177: exit IDLE cleanly so server doesn't drop an idle socket.
                    break;
                }
                res = session.reader.read_until(b'\n', &mut buf) => {
                    match res {
                        Ok(0) | Err(_) => {
                            connection_lost = true;
                            break;
                        }
                        Ok(_) => {
                            let line = String::from_utf8_lossy(&buf);
                            let upper = line.trim().to_ascii_uppercase();
                            if upper.starts_with("* ") && upper.contains(" EXISTS") {
                                push_exists = upper
                                    .split_whitespace()
                                    .nth(1)
                                    .and_then(|s| s.parse::<u32>().ok());
                                break;
                            } else if upper.starts_with("* BYE") {
                                connection_lost = true;
                                break;
                            }
                        }
                    }
                }
            }
        }

        if connection_lost {
            break;
        }

        let done_timeout = if *shutdown.borrow() {
            Duration::from_secs(3)
        } else {
            IMAP_IO_TIMEOUT
        };
        if tokio::time::timeout(done_timeout, session.write_raw("DONE\r\n"))
            .await
            .is_err()
        {
            connection_lost = true;
            break;
        }
        loop {
            match session.read_lossy_line(done_timeout).await {
                Ok((0, _)) | Err(_) => {
                    connection_lost = true;
                    break;
                }
                Ok((_, done_line)) => {
                    if done_line.starts_with(&format!("{tag} ")) {
                        break;
                    }
                }
            }
        }
        if connection_lost {
            break;
        }

        if let Some(exists_seq) = push_exists {
            let _ = event_tx.send(CoreEvent::MessagesChanged {
                account_id: account.id.clone(),
                folder_id: Some(folder.to_string()),
                message_ids: vec![exists_seq.to_string()],
            });
            let _ = event_tx.send(CoreEvent::SyncCompleted {
                account_id: account.id.clone(),
                new_messages: 1,
                updated_messages: 0,
                phase: SyncPhase::IdlePush,
            });
        }
    }

    if !connection_lost {
        let _ = tokio::time::timeout(Duration::from_secs(3), session.command("LOGOUT")).await;
    }
    drop(session);
    if connection_lost && !*shutdown.borrow() {
        return Err(CoreError::Sync("IMAP IDLE connection closed by remote".into()));
    }
    Ok(())
}
