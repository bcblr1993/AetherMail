use aethermail_types::{
    AccountConfig, ComposeMessage, CoreError, CoreEvent, CoreResult, CredentialPayload,
    EmailAddress, Folder, FolderRole, MessageMutation, SyncOutcome,
};
use base64::Engine as _;
use base64::engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD};
use chrono::{DateTime, TimeZone, Utc};
use serde::Deserialize;
use tokio::sync::mpsc;

use crate::http_util::send_with_retry;
use crate::{FetchedMessage, RetryPolicy, SyncBatchOutcome, SyncOptions};

const DEFAULT_GMAIL_BASE: &str = "https://gmail.googleapis.com";

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct GmailProfile {
    history_id: Option<String>,
}

#[derive(Debug, Deserialize)]
struct GmailLabelsResponse {
    #[serde(default)]
    labels: Vec<GmailLabel>,
}

#[derive(Debug, Deserialize)]
struct GmailLabel {
    id: String,
    name: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct GmailListMessagesResponse {
    #[serde(default)]
    messages: Vec<GmailMessageRef>,
    next_page_token: Option<String>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct GmailMessageRef {
    id: String,
    #[allow(dead_code)]
    thread_id: Option<String>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct GmailHistoryResponse {
    #[serde(default)]
    history: Vec<GmailHistoryRecord>,
    history_id: Option<String>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct GmailHistoryRecord {
    #[serde(default)]
    messages_added: Vec<GmailHistoryAdded>,
}

#[derive(Debug, Deserialize)]
struct GmailHistoryAdded {
    message: GmailMessageRef,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct GmailMessageDetail {
    id: String,
    thread_id: Option<String>,
    #[serde(default)]
    label_ids: Vec<String>,
    #[serde(default)]
    snippet: String,
    internal_date: Option<String>,
    raw: Option<String>,
    payload: Option<GmailPayload>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct GmailPayload {
    mime_type: Option<String>,
    filename: Option<String>,
    #[serde(default)]
    headers: Vec<GmailHeader>,
    body: Option<GmailBody>,
    #[serde(default)]
    parts: Vec<GmailPayload>,
}

#[derive(Debug, Deserialize)]
struct GmailHeader {
    name: String,
    value: String,
}

#[derive(Debug, Deserialize)]
struct GmailBody {
    data: Option<String>,
}

#[derive(Debug, Deserialize)]
struct GmailSendResponse {
    id: String,
}

fn access_token(credentials: &CredentialPayload) -> CoreResult<&str> {
    match credentials {
        CredentialPayload::OAuth2 { access_token, .. } => Ok(access_token.as_str()),
        CredentialPayload::Password { .. } => {
            Err(CoreError::Auth("Gmail REST sync requires OAuth2 credentials".into()))
        }
    }
}

fn map_gmail_role(label_id: &str) -> FolderRole {
    match label_id {
        "INBOX" => FolderRole::Inbox,
        "SENT" => FolderRole::Sent,
        "DRAFT" | "DRAFTS" => FolderRole::Drafts,
        "TRASH" => FolderRole::Trash,
        "SPAM" => FolderRole::Spam,
        "STARRED" => FolderRole::Starred,
        "ARCHIVE" => FolderRole::Archive,
        _ => FolderRole::Custom,
    }
}

fn parse_email_address(raw: &str) -> EmailAddress {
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

fn emit(tx: Option<&mpsc::UnboundedSender<CoreEvent>>, ev: CoreEvent) {
    if let Some(sender) = tx {
        let _ = sender.send(ev);
    }
}

fn payload_has_attachments(payload: &GmailPayload) -> bool {
    if payload
        .filename
        .as_deref()
        .is_some_and(|f| !f.trim().is_empty())
    {
        return true;
    }
    payload.parts.iter().any(payload_has_attachments)
}

fn extract_gmail_bodies(payload: &GmailPayload, text_out: &mut Option<String>, html_out: &mut Option<String>) {
    let mime = payload.mime_type.as_deref().unwrap_or("");
    if let Some(data) = payload.body.as_ref().and_then(|b| b.data.as_deref()) {
        if let Ok(bytes) = URL_SAFE_NO_PAD.decode(data).or_else(|_| STANDARD.decode(data)) {
            let decoded = String::from_utf8_lossy(&bytes).into_owned();
            if mime.eq_ignore_ascii_case("text/plain") && text_out.is_none() {
                *text_out = Some(decoded);
            } else if mime.eq_ignore_ascii_case("text/html") && html_out.is_none() {
                *html_out = Some(decoded);
            }
        }
    }
    for part in &payload.parts {
        extract_gmail_bodies(part, text_out, html_out);
    }
}

fn convert_gmail_message(detail: GmailMessageDetail) -> FetchedMessage {
    let mut subject = String::new();
    let mut from = EmailAddress {
        name: None,
        address: String::new(),
    };
    let mut to = Vec::new();
    let mut cc = Vec::new();
    let mut text_body = None;
    let mut html_body = None;
    let mut has_attachments = false;

    if let Some(payload) = &detail.payload {
        has_attachments = payload_has_attachments(payload);
        for hdr in &payload.headers {
            if hdr.name.eq_ignore_ascii_case("subject") {
                subject = hdr.value.clone();
            } else if hdr.name.eq_ignore_ascii_case("from") {
                from = parse_email_address(&hdr.value);
            } else if hdr.name.eq_ignore_ascii_case("to") {
                to = hdr
                    .value
                    .split(',')
                    .map(parse_email_address)
                    .filter(|a| !a.address.is_empty())
                    .collect();
            } else if hdr.name.eq_ignore_ascii_case("cc") {
                cc = hdr
                    .value
                    .split(',')
                    .map(parse_email_address)
                    .filter(|a| !a.address.is_empty())
                    .collect();
            }
        }
        extract_gmail_bodies(payload, &mut text_body, &mut html_body);
    }

    let raw_rfc822 = detail
        .raw
        .as_deref()
        .and_then(|r| URL_SAFE_NO_PAD.decode(r).or_else(|_| STANDARD.decode(r)).ok());

    let received_at = detail
        .internal_date
        .as_deref()
        .and_then(|ms| ms.parse::<i64>().ok())
        .and_then(|ms| Utc.timestamp_millis_opt(ms).single())
        .unwrap_or_else(Utc::now);

    let is_read = !detail.label_ids.iter().any(|l| l == "UNREAD");
    let is_starred = detail.label_ids.iter().any(|l| l == "STARRED");
    let folder_remote_id = detail
        .label_ids
        .iter()
        .find(|l| matches!(l.as_str(), "INBOX" | "SENT" | "TRASH" | "SPAM" | "DRAFT"))
        .cloned()
        .unwrap_or_else(|| "INBOX".to_string());

    FetchedMessage {
        remote_id: detail.id,
        thread_id: detail.thread_id,
        folder_remote_id,
        uid: None,
        subject,
        from,
        to,
        cc,
        snippet: detail.snippet,
        received_at,
        sent_at: Some(received_at),
        is_read,
        is_starred,
        has_attachments,
        labels: detail.label_ids,
        text_body,
        html_body,
        raw_rfc822,
    }
}

pub async fn sync_gmail(
    client: &reqwest::Client,
    account: &AccountConfig,
    credentials: &CredentialPayload,
    options: &SyncOptions,
    event_tx: Option<&mpsc::UnboundedSender<CoreEvent>>,
) -> CoreResult<SyncBatchOutcome> {
    let token = access_token(credentials)?;
    let base = account
        .api_base_url
        .as_deref()
        .unwrap_or(DEFAULT_GMAIL_BASE)
        .trim_end_matches('/');

    emit(
        event_tx,
        CoreEvent::SyncStarted {
            account_id: account.id.clone(),
            phase: options.phase,
        },
    );

    let res = sync_gmail_inner(client, base, token, account, options, event_tx).await;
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

async fn sync_gmail_inner(
    client: &reqwest::Client,
    base: &str,
    token: &str,
    account: &AccountConfig,
    options: &SyncOptions,
    event_tx: Option<&mpsc::UnboundedSender<CoreEvent>>,
) -> CoreResult<SyncBatchOutcome> {
    let profile_resp = send_with_retry(&options.retry_policy, || {
        client
            .get(format!("{base}/gmail/v1/users/me/profile"))
            .bearer_auth(token)
            .send()
    })
    .await?;
    let profile: GmailProfile = profile_resp
        .json()
        .await
        .map_err(|e| CoreError::Sync(format!("invalid gmail profile JSON: {e}")))?;

    let labels_resp = send_with_retry(&options.retry_policy, || {
        client
            .get(format!("{base}/gmail/v1/users/me/labels"))
            .bearer_auth(token)
            .send()
    })
    .await?;
    let labels_json: GmailLabelsResponse = labels_resp
        .json()
        .await
        .map_err(|e| CoreError::Sync(format!("invalid gmail labels JSON: {e}")))?;

    let folders: Vec<Folder> = labels_json
        .labels
        .into_iter()
        .map(|l| Folder {
            id: format!("{}::{}", account.id, l.id),
            account_id: account.id.clone(),
            role: map_gmail_role(&l.id),
            remote_id: l.id,
            name: l.name,
            unread_count: 0,
            total_count: 0,
            uid_validity: None,
            sync_cursor: None,
        })
        .collect();

    let (msg_ids, next_cursor, next_page_token, has_more_history) =
        if let Some(start_history_id) = &options.cursor {
            let hist_resp = send_with_retry(&options.retry_policy, || {
                client
                    .get(format!(
                        "{base}/gmail/v1/users/me/history?startHistoryId={start_history_id}"
                    ))
                    .bearer_auth(token)
                    .send()
            })
            .await?;
            let hist: GmailHistoryResponse = hist_resp
                .json()
                .await
                .map_err(|e| CoreError::Sync(format!("invalid gmail history JSON: {e}")))?;
            let ids: Vec<String> = hist
                .history
                .into_iter()
                .flat_map(|h| h.messages_added.into_iter().map(|m| m.message.id))
                .collect();
            (
                ids,
                hist.history_id.or_else(|| profile.history_id.clone()),
                None,
                false,
            )
        } else {
            let mut query_pairs = Vec::new();
            let max_results = options.batch_limit.unwrap_or(50).clamp(1, 200);
            query_pairs.push(("maxResults", max_results.to_string()));
            if let Some(pt) = options.page_token.as_deref().filter(|s| !s.is_empty()) {
                query_pairs.push(("pageToken", pt.to_string()));
            }
            if let Some(days) = options.history_days.filter(|&d| d > 0) {
                query_pairs.push(("q", format!("newer_than:{days}d")));
            }
            let list_resp = send_with_retry(&options.retry_policy, || {
                client
                    .get(format!("{base}/gmail/v1/users/me/messages"))
                    .query(&query_pairs)
                    .bearer_auth(token)
                    .send()
            })
            .await?;
            let list: GmailListMessagesResponse = list_resp
                .json()
                .await
                .map_err(|e| CoreError::Sync(format!("invalid gmail messages JSON: {e}")))?;
            let ids = list.messages.into_iter().map(|m| m.id).collect();
            let has_more = list.next_page_token.is_some();
            (ids, profile.history_id, list.next_page_token, has_more)
        };

    let mut fetched_messages = Vec::with_capacity(msg_ids.len());
    for id in &msg_ids {
        let msg_resp = send_with_retry(&options.retry_policy, || {
            client
                .get(format!("{base}/gmail/v1/users/me/messages/{id}?format=full"))
                .bearer_auth(token)
                .send()
        })
        .await?;
        let detail: GmailMessageDetail = msg_resp
            .json()
            .await
            .map_err(|e| CoreError::Sync(format!("invalid gmail message JSON: {e}")))?;
        fetched_messages.push(convert_gmail_message(detail));
    }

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
        oldest_uid: None,
        next_page_token,
        has_more_history,
        total_remote_hint: None,
    })
}

pub async fn mutate_gmail(
    client: &reqwest::Client,
    account: &AccountConfig,
    credentials: &CredentialPayload,
    remote_ids: &[String],
    mutation: &MessageMutation,
) -> CoreResult<()> {
    let token = access_token(credentials)?;
    let base = account
        .api_base_url
        .as_deref()
        .unwrap_or(DEFAULT_GMAIL_BASE)
        .trim_end_matches('/');

    let (add_labels, remove_labels): (Vec<String>, Vec<String>) = match mutation {
        MessageMutation::MarkRead(true) => (vec![], vec!["UNREAD".to_string()]),
        MessageMutation::MarkRead(false) => (vec!["UNREAD".to_string()], vec![]),
        MessageMutation::MarkStarred(true) => (vec!["STARRED".to_string()], vec![]),
        MessageMutation::MarkStarred(false) => (vec![], vec!["STARRED".to_string()]),
        MessageMutation::MoveToFolder { folder_id } => {
            if folder_id.eq_ignore_ascii_case("ARCHIVE") {
                (vec![], vec!["INBOX".to_string()])
            } else {
                (vec![folder_id.clone()], vec!["INBOX".to_string()])
            }
        }
        MessageMutation::AddLabel(label) => (vec![label.clone()], vec![]),
        MessageMutation::RemoveLabel(label) => (vec![], vec![label.clone()]),
        MessageMutation::Delete { .. } => (vec!["TRASH".to_string()], vec!["INBOX".to_string()]),
    };

    let payload = serde_json::json!({
        "ids": remote_ids,
        "addLabelIds": add_labels,
        "removeLabelIds": remove_labels,
    });

    send_with_retry(&RetryPolicy::default(), || {
        client
            .post(format!("{base}/gmail/v1/users/me/messages/batchModify"))
            .bearer_auth(token)
            .json(&payload)
            .send()
    })
    .await?;

    Ok(())
}

fn encode_rfc2047_if_needed(value: &str) -> String {
    if value.is_ascii() {
        return value.to_string();
    }
    format!("=?UTF-8?B?{}?=", STANDARD.encode(value.as_bytes()))
}

pub fn build_raw_rfc822(from_email: &str, msg: &ComposeMessage) -> Vec<u8> {
    let to_hdr = msg
        .to
        .iter()
        .map(|a| match &a.name {
            Some(n) => format!("\"{}\" <{}>", encode_rfc2047_if_needed(n), a.address),
            None => a.address.clone(),
        })
        .collect::<Vec<_>>()
        .join(", ");

    let date_hdr: DateTime<Utc> = Utc::now();
    let mut raw = String::new();
    raw.push_str(&format!("From: <{from_email}>\r\n"));
    raw.push_str(&format!("To: {to_hdr}\r\n"));
    if !msg.cc.is_empty() {
        let cc_hdr = msg
            .cc
            .iter()
            .map(|a| a.address.clone())
            .collect::<Vec<_>>()
            .join(", ");
        raw.push_str(&format!("Cc: {cc_hdr}\r\n"));
    }
    raw.push_str(&format!("Subject: {}\r\n", encode_rfc2047_if_needed(&msg.subject)));
    raw.push_str(&format!("Date: {}\r\n", date_hdr.to_rfc2822()));
    if let Some(reply_to) = &msg.in_reply_to {
        raw.push_str(&format!("In-Reply-To: {reply_to}\r\n"));
    }
    raw.push_str("MIME-Version: 1.0\r\n");

    let body_text = msg.text_body.as_deref().unwrap_or("");
    if msg.attachments.is_empty() {
        if let Some(html) = &msg.html_body {
            raw.push_str("Content-Type: text/html; charset=utf-8\r\n\r\n");
            raw.push_str(html);
        } else {
            raw.push_str("Content-Type: text/plain; charset=utf-8\r\n\r\n");
            raw.push_str(body_text);
        }
    } else {
        let boundary = "AetherMailBoundary_01";
        raw.push_str(&format!(
            "Content-Type: multipart/mixed; boundary=\"{boundary}\"\r\n\r\n"
        ));
        raw.push_str(&format!("--{boundary}\r\n"));
        raw.push_str("Content-Type: text/plain; charset=utf-8\r\n\r\n");
        raw.push_str(body_text);
        raw.push_str("\r\n");
        for att in &msg.attachments {
            let encoded_name = encode_rfc2047_if_needed(&att.filename);
            raw.push_str(&format!("--{boundary}\r\n"));
            raw.push_str(&format!(
                "Content-Type: {}; name=\"{}\"\r\n",
                att.content_type, encoded_name
            ));
            raw.push_str("Content-Transfer-Encoding: base64\r\n");
            raw.push_str(&format!(
                "Content-Disposition: attachment; filename=\"{}\"\r\n\r\n",
                encoded_name
            ));
            raw.push_str(&att.data_base64);
            raw.push_str("\r\n");
        }
        raw.push_str(&format!("--{boundary}--\r\n"));
    }

    raw.into_bytes()
}

pub async fn send_gmail(
    client: &reqwest::Client,
    account: &AccountConfig,
    credentials: &CredentialPayload,
    message: &ComposeMessage,
    policy: &RetryPolicy,
) -> CoreResult<Option<String>> {
    let token = access_token(credentials)?;
    let base = account
        .api_base_url
        .as_deref()
        .unwrap_or(DEFAULT_GMAIL_BASE)
        .trim_end_matches('/');

    let raw = build_raw_rfc822(&account.email, message);
    let encoded = URL_SAFE_NO_PAD.encode(&raw);
    let body = serde_json::json!({ "raw": encoded });

    let resp = send_with_retry(policy, || {
        client
            .post(format!("{base}/gmail/v1/users/me/messages/send"))
            .bearer_auth(token)
            .json(&body)
            .send()
    })
    .await?;

    let sent: GmailSendResponse = resp
        .json()
        .await
        .map_err(|e| CoreError::Sync(format!("invalid gmail send JSON: {e}")))?;
    Ok(Some(sent.id))
}
