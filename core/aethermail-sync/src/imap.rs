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

    async fn write_raw(&mut self, data: &str) -> CoreResult<()> {
        let stream = self.reader.get_mut();
        stream
            .write_all(data.as_bytes())
            .await
            .map_err(|e| CoreError::Sync(format!("IMAP write failed: {e}")))?;
        stream
            .flush()
            .await
            .map_err(|e| CoreError::Sync(format!("IMAP flush failed: {e}")))?;
        Ok(())
    }

    async fn command(&mut self, cmd: &str) -> CoreResult<ImapResponse> {
        let tag = self.next_tag();
        self.write_raw(&format!("{tag} {cmd}\r\n")).await?;

        let mut untagged = Vec::new();
        let mut literals = Vec::new();
        let mut line = String::new();

        loop {
            line.clear();
            let n = tokio::time::timeout(IMAP_IO_TIMEOUT, self.reader.read_line(&mut line))
                .await
                .map_err(|_| CoreError::Sync(format!("IMAP command `{cmd}` timed out")))?
                .map_err(|e| CoreError::Sync(format!("IMAP read failed: {e}")))?;
            if n == 0 {
                return Err(CoreError::Sync("IMAP server closed connection".into()));
            }
            let trimmed = line.trim_end_matches(&['\r', '\n'][..]).to_string();

            if trimmed.starts_with(&format!("{tag} ")) {
                let rest = &trimmed[tag.len() + 1..];
                let ok = rest.to_ascii_uppercase().starts_with("OK");
                return Ok(ImapResponse {
                    untagged,
                    literals,
                    tagged_ok: ok,
                    status_line: trimmed,
                });
            }

            if let Some(lit_len) = parse_literal_len(&trimmed) {
                let mut lit_buf = vec![0u8; lit_len];
                tokio::time::timeout(IMAP_LITERAL_TIMEOUT, self.reader.read_exact(&mut lit_buf))
                    .await
                    .map_err(|_| CoreError::Sync("IMAP literal read timed out".into()))?
                    .map_err(|e| CoreError::Sync(format!("IMAP literal read failed: {e}")))?;
                // Consume trailing line like ` FLAGS (\Seen))\r\n` or `)\r\n`
                let mut tail = String::new();
                let _ = tokio::time::timeout(IMAP_IO_TIMEOUT, self.reader.read_line(&mut tail)).await;
                let combined_hdr = format!("{trimmed} {}", tail.trim());
                literals.push((combined_hdr, lit_buf));
            } else {
                untagged.push(trimmed);
            }
        }
    }
}

fn parse_literal_len(line: &str) -> Option<usize> {
    if !line.ends_with('}') {
        return None;
    }
    let open = line.rfind('{')?;
    line[open + 1..line.len() - 1].parse::<usize>().ok()
}

fn imap_endpoint(account: &AccountConfig) -> CoreResult<ServerEndpoint> {
    if let Some(ep) = &account.imap {
        return Ok(ep.clone());
    }
    ProviderPreset::for_provider(account.provider)
        .imap
        .ok_or_else(|| CoreError::Validation("IMAP endpoint is not configured".into()))
}

fn password_creds(credentials: &CredentialPayload) -> CoreResult<(&str, &str)> {
    match credentials {
        CredentialPayload::Password { username, secret } => {
            Ok((username.as_str(), secret.as_str()))
        }
        CredentialPayload::OAuth2 { access_token, .. } => Ok(("", access_token.as_str())),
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

fn parse_list_folders(account_id: &str, untagged: &[String]) -> Vec<Folder> {
    let mut folders = Vec::new();
    for line in untagged {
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

        // Skip hierarchy delimiter (`"/"`, `"."`, or `NIL`) to reach the mailbox name token.
        let rest = if after_flags.starts_with('"') {
            if let Some(end_delim) = after_flags[1..].find('"') {
                after_flags[end_delim + 2..].trim()
            } else {
                continue;
            }
        } else if let Some(after_nil) = after_flags.strip_prefix("NIL").or_else(|| after_flags.strip_prefix("nil")) {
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
) -> CoreResult<()> {
    let (user, secret) = password_creds(credentials)?;
    let effective_user = if user.is_empty() {
        account.email.as_str()
    } else {
        user
    };

    let _ = session.command("CAPABILITY").await?;

    let escaped_user = effective_user.replace('\\', "\\\\").replace('"', "\\\"");
    let escaped_secret = secret.replace('\\', "\\\\").replace('"', "\\\"");
    let login_resp = session
        .command(&format!("LOGIN \"{escaped_user}\" \"{escaped_secret}\""))
        .await?;
    if !login_resp.tagged_ok {
        let upper = login_resp.status_line.to_ascii_uppercase();
        if upper.contains("AUTHENTICATIONFAILED") || upper.contains("AUTH") || upper.contains("LOGIN") {
            return Err(CoreError::Auth(format!(
                "IMAP authentication failed: {}",
                login_resp.status_line
            )));
        }
        return Err(CoreError::Sync(format!(
            "IMAP LOGIN rejected: {}",
            login_resp.status_line
        )));
    }

    if matches!(account.provider, ProviderKind::NetEase163 | ProviderKind::QQ) {
        let _ = session
            .command(
                "ID (\"name\" \"AetherMail\" \"version\" \"0.1.0\" \"vendor\" \"AetherMail\" \"support-email\" \"support@aethermail.local\")",
            )
            .await?;
    }

    Ok(())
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
    login_and_handshake(&mut session, account, credentials).await?;

    let list_resp = session.command("LIST \"\" \"*\"").await?;
    let folders = parse_list_folders(&account.id, &list_resp.untagged);

    let sel_resp = session.command("SELECT \"INBOX\"").await?;
    if !sel_resp.tagged_ok {
        return Err(CoreError::Sync(format!(
            "IMAP SELECT INBOX failed: {}",
            sel_resp.status_line
        )));
    }

    let uidnext_floor: Option<u32> = options
        .cursor
        .as_deref()
        .and_then(|c| c.strip_prefix("uidnext:"))
        .and_then(|s| s.parse::<u32>().ok());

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

    // Best-effort quick sync of Sent / Archive / Trash so sent & archived views work immediately,
    // skipping secondary folders during backward historical INBOX backfill.
    if options.phase != SyncPhase::HeadersFast && options.before_uid.is_none() {
        let secondary_roles = [FolderRole::Sent, FolderRole::Archive, FolderRole::Trash];
        for target_role in secondary_roles {
            if let Some(sec_folder) = folders.iter().find(|f| f.role == target_role) {
                let escaped_box = sec_folder.remote_id.replace('\\', "\\\\").replace('"', "\\\"");
                if let Ok(sel) = session.command(&format!("SELECT \"{escaped_box}\"")).await
                    && sel.tagged_ok
                    && let Ok(sr) = session.command("UID SEARCH ALL").await
                {
                    let mut sec_uids = parse_search_uids(&sr.untagged);
                    let cap = 10usize;
                    if sec_uids.len() > cap {
                        sec_uids = sec_uids[sec_uids.len() - cap..].to_vec();
                    }
                    if !sec_uids.is_empty() {
                        let uid_set = sec_uids.iter().map(ToString::to_string).collect::<Vec<_>>().join(",");
                        if let Ok(fr) = command_with_throttle_retry(
                            &mut session,
                            &format!("UID FETCH {uid_set} (UID FLAGS INTERNALDATE BODY.PEEK[])"),
                            &options.retry_policy,
                        )
                        .await
                        {
                            for (idx, (hdr_line, bytes)) in fr.literals.into_iter().enumerate() {
                                let fallback_uid = sec_uids.get(idx).copied().unwrap_or(0);
                                let parsed_uid = extract_uid_from_fetch_header(&hdr_line).unwrap_or(fallback_uid);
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
    })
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
    login_and_handshake(&mut session, account, credentials).await?;
    let folder = folder_remote_id.unwrap_or("INBOX");
    session.command(&format!("SELECT \"{folder}\"")).await?;

    let uid_set = remote_ids.join(",");
    if !uid_set.is_empty() {
        match mutation {
            MessageMutation::MarkRead(true) => {
                session
                    .command(&format!("UID STORE {uid_set} +FLAGS.SILENT (\\Seen)"))
                    .await?;
            }
            MessageMutation::MarkRead(false) => {
                session
                    .command(&format!("UID STORE {uid_set} -FLAGS.SILENT (\\Seen)"))
                    .await?;
            }
            MessageMutation::MarkStarred(true) => {
                session
                    .command(&format!("UID STORE {uid_set} +FLAGS.SILENT (\\Flagged)"))
                    .await?;
            }
            MessageMutation::MarkStarred(false) => {
                session
                    .command(&format!("UID STORE {uid_set} -FLAGS.SILENT (\\Flagged)"))
                    .await?;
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
                    let _ = session
                        .command(&format!("UID STORE {uid_set} +FLAGS.SILENT (\\Deleted)"))
                        .await?;
                    let _ = session.command("EXPUNGE").await?;
                }
            }
            MessageMutation::Delete { permanent: true } => {
                session
                    .command(&format!("UID STORE {uid_set} +FLAGS.SILENT (\\Deleted)"))
                    .await?;
                let _ = session.command("EXPUNGE").await?;
            }
            MessageMutation::Delete { permanent: false } => {
                let moved = match session.command(&format!("UID MOVE {uid_set} \"Trash\"")).await {
                    Ok(resp) => resp.tagged_ok,
                    Err(_) => false,
                };
                if !moved {
                    if let Ok(copy_resp) = session
                        .command(&format!("UID COPY {uid_set} \"Trash\""))
                        .await
                        && copy_resp.tagged_ok
                    {
                        let _ = session
                            .command(&format!("UID STORE {uid_set} +FLAGS.SILENT (\\Deleted)"))
                            .await?;
                        let _ = session.command("EXPUNGE").await?;
                    }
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
    watch_imap_idle_with_keepalive(account, credentials, folder, event_tx, shutdown, 1200).await
}

pub async fn watch_imap_idle_with_keepalive(
    account: &AccountConfig,
    credentials: &CredentialPayload,
    folder: &str,
    event_tx: mpsc::UnboundedSender<CoreEvent>,
    mut shutdown: watch::Receiver<bool>,
    keepalive_secs: u64,
) -> CoreResult<()> {
    let endpoint = imap_endpoint(account)?;
    let mut session = ImapSession::connect(&endpoint).await?;
    login_and_handshake(&mut session, account, credentials).await?;
    let escaped_folder = folder.replace('\\', "\\\\").replace('"', "\\\"");
    let sel_resp = session.command(&format!("SELECT \"{escaped_folder}\"")).await?;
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

        let mut line = String::new();
        let ack = session.reader.read_line(&mut line).await.map_err(|e| {
            CoreError::Sync(format!("IMAP IDLE continuation read failed: {e}"))
        })?;
        if ack == 0 {
            connection_lost = true;
            break;
        }

        let mut push_exists: Option<u32> = None;
        loop {
            line.clear();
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
                res = session.reader.read_line(&mut line) => {
                    match res {
                        Ok(0) | Err(_) => {
                            connection_lost = true;
                            break;
                        }
                        Ok(_) => {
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

        session.write_raw("DONE\r\n").await?;
        loop {
            line.clear();
            let n = session.reader.read_line(&mut line).await.unwrap_or(0);
            if n == 0 {
                connection_lost = true;
                break;
            }
            if line.starts_with(&format!("{tag} ")) {
                break;
            }
        }
        if connection_lost {
            break;
        }

        if let Some(exists_seq) = push_exists {
            let _ = session
                .command(&format!("FETCH {exists_seq} (UID FLAGS INTERNALDATE BODY.PEEK[])"))
                .await;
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

    let _ = session.command("LOGOUT").await;
    if connection_lost && !*shutdown.borrow() {
        return Err(CoreError::Sync("IMAP IDLE connection closed by remote".into()));
    }
    Ok(())
}
