use std::sync::{Arc, Mutex};

use aethermail_sync::{MailSyncCoordinator, SyncOptions};
use aethermail_types::{
    AccountConfig, AuthKind, ComposeMessage, CoreError, CoreEvent, CredentialPayload, EmailAddress,
    FolderRole, MessageMutation, ProviderKind, SyncPhase, SyncProvider,
};
use base64::Engine as _;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use chrono::Utc;
use sha2::{Digest, Sha256};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;
use tokio::sync::mpsc;

#[derive(Default)]
struct GraphMockState {
    base_url: String,
    patch_calls: Vec<(String, String)>,
    move_calls: Vec<(String, String)>,
    sent_mail_payloads: Vec<String>,
    return_401: bool,
}

async fn start_graph_mock_server(state: Arc<Mutex<GraphMockState>>) -> String {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let base_url = format!("http://{addr}");
    state.lock().unwrap().base_url = base_url.clone();

    tokio::spawn(async move {
        loop {
            let Ok((mut stream, _)) = listener.accept().await else {
                break;
            };
            let state = Arc::clone(&state);
            tokio::spawn(async move {
                let mut buf = Vec::with_capacity(8192);
                let mut tmp = [0u8; 4096];
                let header_end;
                loop {
                    let n = match stream.read(&mut tmp).await {
                        Ok(0) | Err(_) => return,
                        Ok(n) => n,
                    };
                    buf.extend_from_slice(&tmp[..n]);
                    if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                        header_end = pos + 4;
                        break;
                    }
                }

                let header_str = String::from_utf8_lossy(&buf[..header_end]).to_string();
                let mut lines = header_str.split("\r\n");
                let request_line = lines.next().unwrap_or("");
                let mut parts = request_line.split_whitespace();
                let method = parts.next().unwrap_or("GET");
                let target = parts.next().unwrap_or("/");

                let mut content_length = 0usize;
                for line in lines {
                    if let Some((k, v)) = line.split_once(':') {
                        if k.trim().eq_ignore_ascii_case("content-length") {
                            content_length = v.trim().parse().unwrap_or(0);
                        }
                    }
                }
                while buf.len() < header_end + content_length {
                    let n = match stream.read(&mut tmp).await {
                        Ok(0) | Err(_) => break,
                        Ok(n) => n,
                    };
                    buf.extend_from_slice(&tmp[..n]);
                }
                let body = String::from_utf8_lossy(
                    &buf[header_end..buf.len().min(header_end + content_length)],
                )
                .to_string();

                let (status, json_body) = handle_graph_request(method, target, &body, &state);
                let resp = format!(
                    "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{json_body}",
                    json_body.len()
                );
                let _ = stream.write_all(resp.as_bytes()).await;
            });
        }
    });

    base_url
}

fn handle_graph_request(
    method: &str,
    target: &str,
    body: &str,
    state: &Arc<Mutex<GraphMockState>>,
) -> (&'static str, String) {
    let path = target.split('?').next().unwrap_or(target);
    let query = target.split_once('?').map(|(_, q)| q).unwrap_or("");
    let mut st = state.lock().unwrap();
    let base = st.base_url.clone();

    if path == "/oauth/token" && method == "POST" {
        if body.contains("grant_type=refresh_token") {
            return (
                "200 OK",
                serde_json::json!({
                    "access_token": "ms.refreshed-token",
                    "expires_in": 3600,
                    "token_type": "Bearer"
                })
                .to_string(),
            );
        }
        return (
            "200 OK",
            serde_json::json!({
                "access_token": "ms.initial-token",
                "refresh_token": "ms.refresh-token",
                "expires_in": 3600,
                "scope": "Mail.ReadWrite Mail.Send offline_access",
                "token_type": "Bearer"
            })
            .to_string(),
        );
    }

    if st.return_401 {
        return (
            "401 Unauthorized",
            r#"{"error":{"code":"InvalidAuthenticationToken","message":"Access token has expired."}}"#.to_string(),
        );
    }

    match (method, path) {
        ("GET", "/v1.0/me/mailFolders") => (
            "200 OK",
            serde_json::json!({
                "value": [
                    {"id": "inbox", "displayName": "Inbox", "unreadItemCount": 1, "totalItemCount": 2},
                    {"id": "sentitems", "displayName": "Sent Items", "unreadItemCount": 0, "totalItemCount": 1},
                    {"id": "archive", "displayName": "Archive", "unreadItemCount": 0, "totalItemCount": 0},
                    {"id": "deleteditems", "displayName": "Deleted Items", "unreadItemCount": 0, "totalItemCount": 0}
                ]
            })
            .to_string(),
        ),
        ("GET", "/v1.0/me/mailFolders/inbox/messages/delta") => {
            if query.contains("deltatoken=d1") {
                return (
                    "200 OK",
                    serde_json::json!({
                        "value": [
                            {
                                "id": "ms-msg-3",
                                "conversationId": "conv-3",
                                "subject": "New Outlook Delta Mail",
                                "bodyPreview": "Synced via deltaToken",
                                "receivedDateTime": "2026-12-04T12:10:00Z",
                                "isRead": false,
                                "hasAttachments": false,
                                "flag": {"flagStatus": "notFlagged"},
                                "from": {"emailAddress": {"name": "Boss", "address": "boss@contoso.com"}},
                                "toRecipients": [{"emailAddress": {"name": "User", "address": "user@outlook.com"}}],
                                "body": {"contentType": "text", "content": "Synced via deltaToken"}
                            },
                            {
                                "id": "ms-msg-1",
                                "@removed": {"reason": "deleted"}
                            }
                        ],
                        "@odata.deltaLink": format!("{base}/v1.0/me/mailFolders/inbox/messages/delta?$deltatoken=d2")
                    })
                    .to_string(),
                );
            }
            if query.contains("skiptoken=p2") {
                return (
                    "200 OK",
                    serde_json::json!({
                        "value": [
                            {
                                "id": "ms-msg-2",
                                "conversationId": "conv-2",
                                "subject": "Outlook Page 2",
                                "bodyPreview": "Second page message",
                                "receivedDateTime": "2026-12-04T11:05:00Z",
                                "isRead": true,
                                "hasAttachments": false,
                                "flag": {"flagStatus": "flagged"},
                                "from": {"emailAddress": {"name": "Alice", "address": "alice@contoso.com"}},
                                "toRecipients": [{"emailAddress": {"name": "User", "address": "user@outlook.com"}}],
                                "body": {"contentType": "html", "content": "<p>Second page message</p>"}
                            }
                        ],
                        "@odata.deltaLink": format!("{base}/v1.0/me/mailFolders/inbox/messages/delta?$deltatoken=d1")
                    })
                    .to_string(),
                );
            }
            (
                "200 OK",
                serde_json::json!({
                    "value": [
                        {
                            "id": "ms-msg-1",
                            "conversationId": "conv-1",
                            "subject": "Outlook Page 1",
                            "bodyPreview": "First page message",
                            "receivedDateTime": "2026-12-04T11:00:00Z",
                            "isRead": false,
                            "hasAttachments": false,
                            "flag": {"flagStatus": "notFlagged"},
                            "from": {"emailAddress": {"name": "HR", "address": "hr@contoso.com"}},
                            "toRecipients": [{"emailAddress": {"name": "User", "address": "user@outlook.com"}}],
                            "body": {"contentType": "text", "content": "First page message"}
                        }
                    ],
                    "@odata.nextLink": format!("{base}/v1.0/me/mailFolders/inbox/messages/delta?$skiptoken=p2")
                })
                .to_string(),
            )
        }
        ("PATCH", p) if p.starts_with("/v1.0/me/messages/") => {
            st.patch_calls.push((p.to_string(), body.to_string()));
            ("200 OK", "{}".to_string())
        }
        ("POST", p) if p.ends_with("/move") => {
            st.move_calls.push((p.to_string(), body.to_string()));
            ("201 Created", r#"{"id":"ms-msg-moved"}"#.to_string())
        }
        ("POST", "/v1.0/me/sendMail") => {
            st.sent_mail_payloads.push(body.to_string());
            ("202 Accepted", String::new())
        }
        _ => ("404 Not Found", r#"{"error":"not found"}"#.to_string()),
    }
}

fn outlook_account(base_url: String) -> AccountConfig {
    let now = Utc::now();
    AccountConfig {
        id: "acc-outlook-1".to_string(),
        email: "user@outlook.com".to_string(),
        display_name: Some("Outlook User".to_string()),
        provider: ProviderKind::Outlook,
        auth_kind: AuthKind::OAuth2Pkce,
        imap: None,
        smtp: None,
        oauth_client_id: Some("ms-client-id".to_string()),
        api_base_url: Some(base_url),
        sync_enabled: true,
        created_at: now,
        updated_at: now,
    }
}

#[tokio::test]
async fn sy02_ms_graph_oauth2_pkce_and_token_refresh() {
    let state = Arc::new(Mutex::new(GraphMockState::default()));
    let base_url = start_graph_mock_server(state).await;
    let coordinator = MailSyncCoordinator::new();

    let begin = MailSyncCoordinator::begin_oauth2_pkce(
        ProviderKind::Outlook,
        "ms-client-id",
        "aethermail://oauth/callback",
        Some(&format!("{base_url}/oauth/authorize")),
    )
    .expect("MS Graph PKCE begin");
    let expected_challenge = URL_SAFE_NO_PAD.encode(Sha256::digest(begin.code_verifier.as_bytes()));
    assert!(begin.authorization_url.contains(&expected_challenge));

    let token = coordinator
        .complete_oauth2_pkce(
            ProviderKind::Outlook,
            "ms-client-id",
            "ms-code-123",
            &begin.code_verifier,
            "aethermail://oauth/callback",
            Some(&format!("{base_url}/oauth/token")),
        )
        .await
        .expect("MS Graph PKCE exchange");
    assert_eq!(token.access_token, "ms.initial-token");

    let refreshed = coordinator
        .refresh_oauth2_token(
            ProviderKind::Outlook,
            "ms-client-id",
            "ms.refresh-token",
            Some(&format!("{base_url}/oauth/token")),
        )
        .await
        .expect("MS Graph token refresh");
    assert_eq!(refreshed.access_token, "ms.refreshed-token");
}

#[tokio::test]
async fn sy02_ms_graph_delta_pagination_tombstones_mutations_and_send() {
    let state = Arc::new(Mutex::new(GraphMockState::default()));
    let base_url = start_graph_mock_server(Arc::clone(&state)).await;
    let coordinator = MailSyncCoordinator::new();
    let account = outlook_account(base_url);
    let creds = CredentialPayload::OAuth2 {
        access_token: "ms.initial-token".to_string(),
        refresh_token: Some("ms.refresh-token".to_string()),
        expires_at: None,
        scope: None,
    };

    // Initial delta query follows @odata.nextLink -> @odata.deltaLink
    let first = coordinator
        .sync_account_with_options(
            &account,
            &creds,
            &SyncOptions {
                cursor: None,
                phase: SyncPhase::Incremental,
                ..SyncOptions::default()
            },
            None,
        )
        .await
        .expect("initial MS Graph delta sync");

    assert_eq!(first.fetched_messages.len(), 2);
    assert!(first.folders.iter().any(|f| f.role == FolderRole::Inbox));
    assert!(first.folders.iter().any(|f| f.role == FolderRole::Archive));
    let delta_cursor = first
        .outcome
        .next_cursor
        .clone()
        .expect("deltaLink should be captured as cursor");
    assert!(delta_cursor.contains("deltatoken=d1"));

    // Incremental delta query returns ms-msg-3 + deletion tombstone ms-msg-1
    let inc = coordinator
        .sync_account_with_options(
            &account,
            &creds,
            &SyncOptions {
                cursor: Some(delta_cursor),
                phase: SyncPhase::Incremental,
                ..SyncOptions::default()
            },
            None,
        )
        .await
        .expect("incremental MS Graph delta sync");

    assert_eq!(inc.fetched_messages.len(), 1);
    assert_eq!(inc.fetched_messages[0].remote_id, "ms-msg-3");
    assert_eq!(inc.deleted_remote_ids, vec!["ms-msg-1".to_string()]);
    assert!(inc
        .outcome
        .next_cursor
        .as_deref()
        .unwrap_or("")
        .contains("deltatoken=d2"));

    // Mark read & archive
    coordinator
        .mutate_remote_messages(
            &account,
            &creds,
            Some("inbox"),
            &["ms-msg-3".to_string()],
            &MessageMutation::MarkRead(true),
        )
        .await
        .expect("MS Graph mark-read");
    coordinator
        .mutate_remote_messages(
            &account,
            &creds,
            Some("inbox"),
            &["ms-msg-3".to_string()],
            &MessageMutation::MoveToFolder {
                folder_id: "archive".to_string(),
            },
        )
        .await
        .expect("MS Graph archive move");

    // SendMail
    let compose = ComposeMessage {
        account_id: account.id.clone(),
        to: vec![EmailAddress {
            name: None,
            address: "colleague@contoso.com".into(),
        }],
        cc: vec![],
        bcc: vec![],
        subject: "MS Graph Send Test".to_string(),
        text_body: Some("Sent via Graph /me/sendMail".to_string()),
        html_body: None,
        in_reply_to: None,
        references: vec![],
        attachments: vec![],
    };
    coordinator
        .send_message(&account, &creds, &compose)
        .await
        .expect("MS Graph sendMail");

    let st = state.lock().unwrap();
    assert_eq!(st.patch_calls.len(), 1);
    assert!(st.patch_calls[0].1.contains("\"isRead\":true") || st.patch_calls[0].1.contains("\"isRead\": true"));
    assert_eq!(st.move_calls.len(), 1);
    assert_eq!(st.sent_mail_payloads.len(), 1);
    assert!(st.sent_mail_payloads[0].contains("MS Graph Send Test"));
}

#[tokio::test]
async fn sy04_ms_graph_401_emits_auth_error() {
    let state = Arc::new(Mutex::new(GraphMockState {
        return_401: true,
        ..Default::default()
    }));
    let base_url = start_graph_mock_server(state).await;
    let coordinator = MailSyncCoordinator::new();
    let account = outlook_account(base_url);
    let creds = CredentialPayload::OAuth2 {
        access_token: "expired".to_string(),
        refresh_token: None,
        expires_at: None,
        scope: None,
    };

    let (tx, mut rx) = mpsc::unbounded_channel();
    let err = coordinator
        .sync_account_with_options(&account, &creds, &SyncOptions::default(), Some(&tx))
        .await
        .expect_err("401 should fail with Auth error");
    assert!(matches!(err, CoreError::Auth(_)));

    let mut events = Vec::new();
    while let Ok(ev) = rx.try_recv() {
        events.push(ev);
    }
    assert!(events.iter().any(|e| matches!(
        e,
        CoreEvent::SyncFailed {
            auth_expired: true,
            ..
        }
    )));
}
