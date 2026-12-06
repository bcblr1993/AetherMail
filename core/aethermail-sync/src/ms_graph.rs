use std::collections::HashMap;

use aethermail_types::{
    AccountConfig, ComposeMessage, CoreError, CoreEvent, CoreResult, CredentialPayload,
    EmailAddress, Folder, FolderRole, MessageMutation, SyncOutcome,
};
use chrono::{DateTime, Utc};
use serde::Deserialize;
use tokio::sync::mpsc;

use crate::http_util::send_with_retry;
use crate::{FetchedMessage, RetryPolicy, SyncBatchOutcome, SyncOptions};

const DEFAULT_GRAPH_BASE: &str = "https://graph.microsoft.com";

#[derive(Debug, Deserialize)]
struct GraphFoldersResponse {
    #[serde(default)]
    value: Vec<GraphFolder>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct GraphFolder {
    id: String,
    display_name: String,
    #[serde(default)]
    unread_item_count: u32,
    #[serde(default)]
    total_item_count: u32,
}

#[derive(Debug, Deserialize)]
struct GraphDeltaResponse {
    #[serde(default)]
    value: Vec<GraphMessage>,
    #[serde(rename = "@odata.nextLink")]
    next_link: Option<String>,
    #[serde(rename = "@odata.deltaLink")]
    delta_link: Option<String>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct GraphMessage {
    id: String,
    conversation_id: Option<String>,
    subject: Option<String>,
    body_preview: Option<String>,
    received_date_time: Option<String>,
    is_read: Option<bool>,
    has_attachments: Option<bool>,
    flag: Option<GraphFlag>,
    from: Option<GraphRecipient>,
    #[serde(default)]
    to_recipients: Vec<GraphRecipient>,
    body: Option<GraphBody>,
    #[serde(rename = "@removed")]
    removed: Option<serde_json::Value>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct GraphFlag {
    flag_status: Option<String>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct GraphRecipient {
    email_address: GraphEmailAddress,
}

#[derive(Debug, Deserialize)]
struct GraphEmailAddress {
    name: Option<String>,
    address: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct GraphBody {
    content_type: Option<String>,
    content: Option<String>,
}

fn access_token(credentials: &CredentialPayload) -> CoreResult<&str> {
    match credentials {
        CredentialPayload::OAuth2 { access_token, .. } => Ok(access_token.as_str()),
        CredentialPayload::Password { .. } => {
            Err(CoreError::Auth("MS Graph sync requires OAuth2 credentials".into()))
        }
    }
}

fn map_graph_role(id: &str, name: &str) -> FolderRole {
    match id.to_ascii_lowercase().as_str() {
        "inbox" => FolderRole::Inbox,
        "sentitems" => FolderRole::Sent,
        "drafts" => FolderRole::Drafts,
        "deleteditems" => FolderRole::Trash,
        "junkemail" => FolderRole::Spam,
        "archive" => FolderRole::Archive,
        _ => match name.to_ascii_lowercase().as_str() {
            "inbox" => FolderRole::Inbox,
            "sent items" => FolderRole::Sent,
            "drafts" => FolderRole::Drafts,
            "deleted items" => FolderRole::Trash,
            "junk email" => FolderRole::Spam,
            "archive" => FolderRole::Archive,
            _ => FolderRole::Custom,
        },
    }
}

fn emit(tx: Option<&mpsc::UnboundedSender<CoreEvent>>, ev: CoreEvent) {
    if let Some(sender) = tx {
        let _ = sender.send(ev);
    }
}

pub async fn sync_ms_graph(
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
        .unwrap_or(DEFAULT_GRAPH_BASE)
        .trim_end_matches('/');

    emit(
        event_tx,
        CoreEvent::SyncStarted {
            account_id: account.id.clone(),
            phase: options.phase,
        },
    );

    let res = sync_ms_graph_inner(client, base, token, account, options, event_tx).await;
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

async fn sync_ms_graph_inner(
    client: &reqwest::Client,
    base: &str,
    token: &str,
    account: &AccountConfig,
    options: &SyncOptions,
    event_tx: Option<&mpsc::UnboundedSender<CoreEvent>>,
) -> CoreResult<SyncBatchOutcome> {
    let folders_resp = send_with_retry(&options.retry_policy, || {
        client
            .get(format!("{base}/v1.0/me/mailFolders"))
            .bearer_auth(token)
            .send()
    })
    .await?;
    let folders_json: GraphFoldersResponse = folders_resp
        .json()
        .await
        .map_err(|e| CoreError::Sync(format!("invalid MS Graph folders JSON: {e}")))?;

    let folders: Vec<Folder> = folders_json
        .value
        .into_iter()
        .map(|f| Folder {
            id: format!("{}::{}", account.id, f.id),
            account_id: account.id.clone(),
            role: map_graph_role(&f.id, &f.display_name),
            remote_id: f.id,
            name: f.display_name,
            unread_count: f.unread_item_count,
            total_count: f.total_item_count,
            uid_validity: None,
            sync_cursor: None,
        })
        .collect();

    let mut next_url = if options.phase == aethermail_types::SyncPhase::BodiesBackfill {
        options
            .page_token
            .clone()
            .unwrap_or_else(|| format!("{base}/v1.0/me/mailFolders/inbox/messages?$top={}&$orderby=receivedDateTime%20desc", options.batch_limit.unwrap_or(50).clamp(1, 100)))
    } else {
        options
            .cursor
            .clone()
            .unwrap_or_else(|| format!("{base}/v1.0/me/mailFolders/inbox/messages/delta"))
    };
    let mut fetched_messages = Vec::new();
    let mut deleted_remote_ids = Vec::new();
    let mut delta_link = None;
    let mut next_page_token = None;
    let mut has_more_history = false;

    loop {
        let resp = send_with_retry(&options.retry_policy, || {
            client.get(&next_url).bearer_auth(token).send()
        })
        .await?;
        let page: GraphDeltaResponse = resp
            .json()
            .await
            .map_err(|e| CoreError::Sync(format!("invalid MS Graph delta JSON: {e}")))?;

        for msg in page.value {
            if msg.removed.is_some() {
                deleted_remote_ids.push(msg.id);
                continue;
            }
            let received_at = msg
                .received_date_time
                .as_deref()
                .and_then(|s| DateTime::parse_from_rfc3339(s).ok())
                .map(|dt| dt.with_timezone(&Utc))
                .unwrap_or_else(Utc::now);

            let (text_body, html_body) = match msg.body {
                Some(b) => {
                    let content = b.content.unwrap_or_default();
                    if b.content_type
                        .as_deref()
                        .is_some_and(|ct| ct.eq_ignore_ascii_case("html"))
                    {
                        (None, Some(content))
                    } else {
                        (Some(content), None)
                    }
                }
                None => (None, None),
            };

            let is_starred = msg
                .flag
                .and_then(|f| f.flag_status)
                .is_some_and(|s| s.eq_ignore_ascii_case("flagged"));

            let has_att = msg.has_attachments.unwrap_or(false);
            let raw_rfc822 = if has_att {
                match send_with_retry(&options.retry_policy, || {
                    client
                        .get(format!("{base}/v1.0/me/messages/{}/$value", msg.id))
                        .bearer_auth(token)
                        .send()
                })
                .await
                {
                    Ok(raw_resp) => raw_resp.bytes().await.ok().map(|b| b.to_vec()),
                    Err(_) => None,
                }
            } else {
                None
            };

            fetched_messages.push(FetchedMessage {
                remote_id: msg.id,
                thread_id: msg.conversation_id,
                folder_remote_id: "inbox".to_string(),
                uid: None,
                subject: msg.subject.unwrap_or_default(),
                from: msg
                    .from
                    .map(|r| EmailAddress {
                        name: r.email_address.name,
                        address: r.email_address.address,
                    })
                    .unwrap_or_else(|| EmailAddress {
                        name: None,
                        address: String::new(),
                    }),
                to: msg
                    .to_recipients
                    .into_iter()
                    .map(|r| EmailAddress {
                        name: r.email_address.name,
                        address: r.email_address.address,
                    })
                    .collect(),
                cc: Vec::new(),
                snippet: msg.body_preview.unwrap_or_default(),
                received_at,
                sent_at: Some(received_at),
                is_read: msg.is_read.unwrap_or(false),
                is_starred,
                has_attachments: has_att,
                labels: Vec::new(),
                text_body,
                html_body,
                raw_rfc822,
            });
        }

        if let Some(link) = page.next_link {
            if options.phase == aethermail_types::SyncPhase::BodiesBackfill {
                next_page_token = Some(link);
                has_more_history = true;
                break;
            }
            next_url = link;
        } else {
            delta_link = page.delta_link;
            break;
        }
    }

    // Best-effort quick sync of secondary folders (`sentitems`, `archive`, `deleteditems`) on non-backfill sync.
    if options.phase != aethermail_types::SyncPhase::BodiesBackfill
        && options.before_uid.is_none()
        && options.page_token.is_none()
    {
        for folder in &folders {
            if matches!(
                folder.role,
                FolderRole::Sent | FolderRole::Archive | FolderRole::Trash
            ) {
                let url = format!(
                    "{base}/v1.0/me/mailFolders/{}/messages?$top=10&$orderby=receivedDateTime%20desc",
                    folder.remote_id
                );
                if let Ok(sec_resp) = send_with_retry(&options.retry_policy, || {
                    client.get(&url).bearer_auth(token).send()
                })
                .await
                    && let Ok(sec_page) = sec_resp.json::<GraphDeltaResponse>().await
                {
                    for msg in sec_page.value {
                        if msg.removed.is_some() {
                            continue;
                        }
                        let received_at = msg
                            .received_date_time
                            .as_deref()
                            .and_then(|s| DateTime::parse_from_rfc3339(s).ok())
                            .map(|dt| dt.with_timezone(&Utc))
                            .unwrap_or_else(Utc::now);
                        let (text_body, html_body) = match msg.body {
                            Some(b) => {
                                let content = b.content.unwrap_or_default();
                                if b.content_type
                                    .as_deref()
                                    .is_some_and(|ct| ct.eq_ignore_ascii_case("html"))
                                {
                                    (None, Some(content))
                                } else {
                                    (Some(content), None)
                                }
                            }
                            None => (None, None),
                        };
                        let is_starred = msg
                            .flag
                            .and_then(|f| f.flag_status)
                            .is_some_and(|s| s.eq_ignore_ascii_case("flagged"));
                        fetched_messages.push(FetchedMessage {
                            remote_id: msg.id,
                            thread_id: msg.conversation_id,
                            folder_remote_id: folder.remote_id.clone(),
                            uid: None,
                            subject: msg.subject.unwrap_or_default(),
                            from: msg
                                .from
                                .map(|r| EmailAddress {
                                    name: r.email_address.name,
                                    address: r.email_address.address,
                                })
                                .unwrap_or_else(|| EmailAddress {
                                    name: None,
                                    address: String::new(),
                                }),
                            to: msg
                                .to_recipients
                                .into_iter()
                                .map(|r| EmailAddress {
                                    name: r.email_address.name,
                                    address: r.email_address.address,
                                })
                                .collect(),
                            cc: Vec::new(),
                            snippet: msg.body_preview.unwrap_or_default(),
                            received_at,
                            sent_at: Some(received_at),
                            is_read: msg.is_read.unwrap_or(false),
                            is_starred,
                            has_attachments: msg.has_attachments.unwrap_or(false),
                            labels: Vec::new(),
                            text_body,
                            html_body,
                            raw_rfc822: None,
                        });
                    }
                }
            }
        }
    }

    let new_messages = fetched_messages.len() as u32;
    if new_messages > 0 {
        emit(
            event_tx,
            CoreEvent::MessagesChanged {
                account_id: account.id.clone(),
                folder_id: Some("inbox".to_string()),
                message_ids: fetched_messages.iter().map(|m| m.remote_id.clone()).collect(),
            },
        );
    }

    emit(
        event_tx,
        CoreEvent::SyncCompleted {
            account_id: account.id.clone(),
            new_messages,
            updated_messages: deleted_remote_ids.len() as u32,
            phase: options.phase,
        },
    );

    Ok(SyncBatchOutcome {
        outcome: SyncOutcome {
            new_messages,
            updated_messages: deleted_remote_ids.len() as u32,
            next_cursor: delta_link,
        },
        phase: options.phase,
        folders,
        fetched_messages,
        deleted_remote_ids,
        updated_credentials: None,
        oldest_uid: None,
        next_page_token,
        has_more_history,
        total_remote_hint: None,
        uid_validity: None,
        folder_cursors: HashMap::new(),
    })
}

pub async fn mutate_ms_graph(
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
        .unwrap_or(DEFAULT_GRAPH_BASE)
        .trim_end_matches('/');

    for id in remote_ids {
        match mutation {
            MessageMutation::MarkRead(is_read) => {
                let body = serde_json::json!({ "isRead": is_read });
                send_with_retry(&RetryPolicy::default(), || {
                    client
                        .patch(format!("{base}/v1.0/me/messages/{id}"))
                        .bearer_auth(token)
                        .json(&body)
                        .send()
                })
                .await?;
            }
            MessageMutation::MarkStarred(starred) => {
                let status = if *starred { "flagged" } else { "notFlagged" };
                let body = serde_json::json!({ "flag": { "flagStatus": status } });
                send_with_retry(&RetryPolicy::default(), || {
                    client
                        .patch(format!("{base}/v1.0/me/messages/{id}"))
                        .bearer_auth(token)
                        .json(&body)
                        .send()
                })
                .await?;
            }
            MessageMutation::MoveToFolder { folder_id } => {
                let body = serde_json::json!({ "destinationId": folder_id });
                send_with_retry(&RetryPolicy::default(), || {
                    client
                        .post(format!("{base}/v1.0/me/messages/{id}/move"))
                        .bearer_auth(token)
                        .json(&body)
                        .send()
                })
                .await?;
            }
            MessageMutation::Delete { .. } => {
                let body = serde_json::json!({ "destinationId": "deleteditems" });
                send_with_retry(&RetryPolicy::default(), || {
                    client
                        .post(format!("{base}/v1.0/me/messages/{id}/move"))
                        .bearer_auth(token)
                        .json(&body)
                        .send()
                })
                .await?;
            }
            MessageMutation::AddLabel(_) | MessageMutation::RemoveLabel(_) => {}
        }
    }

    Ok(())
}

pub async fn send_ms_graph(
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
        .unwrap_or(DEFAULT_GRAPH_BASE)
        .trim_end_matches('/');

    let to_recipients: Vec<serde_json::Value> = message
        .to
        .iter()
        .map(|a| {
            serde_json::json!({
                "emailAddress": {
                    "name": a.name.as_deref().unwrap_or(&a.address),
                    "address": a.address
                }
            })
        })
        .collect();

    let (content_type, content) = if let Some(html) = &message.html_body {
        ("HTML", html.as_str())
    } else {
        ("Text", message.text_body.as_deref().unwrap_or(""))
    };

    let attachments: Vec<serde_json::Value> = message
        .attachments
        .iter()
        .map(|att| {
            serde_json::json!({
                "@odata.type": "#microsoft.graph.fileAttachment",
                "name": att.filename,
                "contentType": att.content_type,
                "contentBytes": att.data_base64
            })
        })
        .collect();

    let payload = serde_json::json!({
        "message": {
            "subject": message.subject,
            "body": {
                "contentType": content_type,
                "content": content
            },
            "toRecipients": to_recipients,
            "attachments": attachments
        },
        "saveToSentItems": true
    });

    send_with_retry(policy, || {
        client
            .post(format!("{base}/v1.0/me/sendMail"))
            .bearer_auth(token)
            .json(&payload)
            .send()
    })
    .await?;

    Ok(None)
}
