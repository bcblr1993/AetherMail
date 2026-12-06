use std::sync::{Arc, Mutex};

use aethermail_sync::{MailSyncCoordinator, RetryPolicy, SyncOptions};
use aethermail_types::{
    AccountConfig, AuthKind, ComposeMessage, CoreError, CoreEvent, CredentialPayload, EmailAddress,
    FolderRole, MessageMutation, ProviderKind, SyncPhase,
};
use base64::Engine as _;
use base64::engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD};
use chrono::Utc;
use sha2::{Digest, Sha256};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;
use tokio::sync::mpsc;

#[derive(Default)]
struct GmailMockState {
    token_calls: Vec<String>,
    refresh_calls: usize,
    history_calls: Vec<String>,
    modify_calls: Vec<(String, String)>,
    sent_raw_messages: Vec<String>,
    return_401: bool,
    return_404_history: bool,
    rate_limit_send_attempts: usize,
}

async fn start_gmail_mock_server(state: Arc<Mutex<GmailMockState>>) -> String {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let base_url = format!("http://{addr}");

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

                let (status, json_body) = handle_gmail_request(method, target, &body, &state);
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

fn handle_gmail_request(
    method: &str,
    target: &str,
    body: &str,
    state: &Arc<Mutex<GmailMockState>>,
) -> (&'static str, String) {
    let path = target.split('?').next().unwrap_or(target);
    let query = target.split_once('?').map(|(_, q)| q).unwrap_or("");
    let mut st = state.lock().unwrap();

    if path == "/oauth/token" && method == "POST" {
        st.token_calls.push(body.to_string());
        if body.contains("grant_type=refresh_token") {
            st.refresh_calls += 1;
            return (
                "200 OK",
                serde_json::json!({
                    "access_token": "ya29.refreshed-token",
                    "expires_in": 3600,
                    "scope": "https://www.googleapis.com/auth/gmail.modify",
                    "token_type": "Bearer"
                })
                .to_string(),
            );
        }
        return (
            "200 OK",
            serde_json::json!({
                "access_token": "ya29.initial-token",
                "refresh_token": "1//mock-refresh-token",
                "expires_in": 3600,
                "scope": "https://www.googleapis.com/auth/gmail.modify https://www.googleapis.com/auth/gmail.send",
                "token_type": "Bearer"
            })
            .to_string(),
        );
    }

    if st.return_401 {
        return (
            "401 Unauthorized",
            r#"{"error":{"code":401,"message":"Invalid Credentials"}}"#.to_string(),
        );
    }

    match (method, path) {
        ("GET", "/gmail/v1/users/me/profile") => (
            "200 OK",
            serde_json::json!({
                "emailAddress": "alice@gmail.com",
                "messagesTotal": 2,
                "threadsTotal": 2,
                "historyId": "1000"
            })
            .to_string(),
        ),
        ("GET", "/gmail/v1/users/me/labels") => (
            "200 OK",
            serde_json::json!({
                "labels": [
                    {"id": "INBOX", "name": "INBOX", "type": "system"},
                    {"id": "SENT", "name": "SENT", "type": "system"},
                    {"id": "STARRED", "name": "STARRED", "type": "system"},
                    {"id": "TRASH", "name": "TRASH", "type": "system"},
                    {"id": "Label_Finance", "name": "Finance", "type": "user"}
                ]
            })
            .to_string(),
        ),
        ("GET", "/gmail/v1/users/me/messages") => (
            "200 OK",
            serde_json::json!({
                "messages": [
                    {"id": "g-msg-1", "threadId": "t-1"},
                    {"id": "g-msg-2", "threadId": "t-2"}
                ],
                "resultSizeEstimate": 2
            })
            .to_string(),
        ),
        ("GET", p) if p.starts_with("/gmail/v1/users/me/messages/") => {
            let id = p.trim_start_matches("/gmail/v1/users/me/messages/");
            let (thread_id, subject, body_txt, labels) = match id {
                "g-msg-1" => (
                    "t-1",
                    "Welcome to AetherMail",
                    "Hello Alice, initial sync works!",
                    vec!["INBOX", "UNREAD", "STARRED"],
                ),
                "g-msg-2" => (
                    "t-2",
                    "AWS Invoice #INV-9910",
                    "Total Due $142.80 USD",
                    vec!["INBOX", "Label_Finance"],
                ),
                _ => (
                    "t-3",
                    "Incremental History Email",
                    "Arrived via Gmail History API",
                    vec!["INBOX", "UNREAD"],
                ),
            };
            let raw_mime = format!(
                "From: Sender <sender@example.com>\r\nTo: alice@gmail.com\r\nSubject: {subject}\r\nDate: Thu, 04 Dec 2026 12:00:00 +0000\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n{body_txt}"
            );
            (
                "200 OK",
                serde_json::json!({
                    "id": id,
                    "threadId": thread_id,
                    "labelIds": labels,
                    "snippet": body_txt,
                    "historyId": "1000",
                    "internalDate": "1796385600000",
                    "raw": URL_SAFE_NO_PAD.encode(raw_mime.as_bytes()),
                    "payload": {
                        "mimeType": "text/plain",
                        "headers": [
                            {"name": "Subject", "value": subject},
                            {"name": "From", "value": "Sender <sender@example.com>"},
                            {"name": "To", "value": "alice@gmail.com"}
                        ],
                        "body": {
                            "size": body_txt.len(),
                            "data": URL_SAFE_NO_PAD.encode(body_txt.as_bytes())
                        }
                    }
                })
                .to_string(),
            )
        }
        ("GET", "/gmail/v1/users/me/history") => {
            st.history_calls.push(query.to_string());
            if st.return_404_history {
                return (
                    "404 Not Found",
                    r#"{"error":{"code":404,"message":"Requested entity was not found."}}"#.to_string(),
                );
            }
            (
                "200 OK",
                serde_json::json!({
                    "history": [
                        {
                            "id": "1002",
                            "messagesAdded": [
                                {
                                    "message": {
                                        "id": "g-msg-3",
                                        "threadId": "t-3",
                                        "labelIds": ["INBOX", "UNREAD"]
                                    }
                                }
                            ],
                            "messagesDeleted": [
                                {
                                    "message": {
                                        "id": "g-msg-deleted"
                                    }
                                }
                            ]
                        }
                    ],
                    "historyId": "1005"
                })
                .to_string(),
            )
        }
        ("POST", p) if p.ends_with("/modify") || p.ends_with("/batchModify") => {
            st.modify_calls.push((p.to_string(), body.to_string()));
            ("200 OK", "{}".to_string())
        }
        ("POST", "/gmail/v1/users/me/messages/send") => {
            if st.rate_limit_send_attempts > 0 {
                st.rate_limit_send_attempts -= 1;
                return (
                    "429 Too Many Requests",
                    r#"{"error":{"code":429,"message":"Rate Limit Exceeded"}}"#.to_string(),
                );
            }
            let val: serde_json::Value = serde_json::from_str(body).unwrap_or_default();
            let raw_b64 = val["raw"].as_str().unwrap_or("");
            let decoded = URL_SAFE_NO_PAD
                .decode(raw_b64)
                .or_else(|_| STANDARD.decode(raw_b64))
                .unwrap_or_default();
            st.sent_raw_messages
                .push(String::from_utf8_lossy(&decoded).to_string());
            (
                "200 OK",
                serde_json::json!({"id": "sent-g-1", "threadId": "t-sent-1"}).to_string(),
            )
        }
        _ => ("404 Not Found", r#"{"error":"not found"}"#.to_string()),
    }
}

fn gmail_account(base_url: String) -> AccountConfig {
    let now = Utc::now();
    AccountConfig {
        id: "acc-gmail-1".to_string(),
        email: "alice@gmail.com".to_string(),
        display_name: Some("Alice".to_string()),
        provider: ProviderKind::Gmail,
        auth_kind: AuthKind::OAuth2Pkce,
        imap: None,
        smtp: None,
        oauth_client_id: Some("gmail-client-id".to_string()),
        api_base_url: Some(base_url),
        sync_enabled: true,
        created_at: now,
        updated_at: now,
    }
}

#[tokio::test]
async fn sy01_gmail_oauth2_pkce_exchange_and_refresh() {
    let state = Arc::new(Mutex::new(GmailMockState::default()));
    let base_url = start_gmail_mock_server(Arc::clone(&state)).await;
    let coordinator = MailSyncCoordinator::new();

    let begin = MailSyncCoordinator::begin_oauth2_pkce(
        ProviderKind::Gmail,
        "gmail-client-id",
        "aethermail://oauth/callback",
        Some(&format!("{base_url}/oauth/authorize")),
    )
    .expect("begin_oauth2_pkce should succeed");

    assert!(begin.authorization_url.starts_with(&format!("{base_url}/oauth/authorize")));
    assert!(begin.authorization_url.contains("code_challenge_method=S256"));
    let expected_challenge = URL_SAFE_NO_PAD.encode(Sha256::digest(begin.code_verifier.as_bytes()));
    assert!(begin.authorization_url.contains(&expected_challenge));
    assert!(!begin.state.is_empty());

    let token = coordinator
        .complete_oauth2_pkce(
            ProviderKind::Gmail,
            "gmail-client-id",
            "auth-code-xyz",
            &begin.code_verifier,
            "aethermail://oauth/callback",
            Some(&format!("{base_url}/oauth/token")),
        )
        .await
        .expect("complete_oauth2_pkce should exchange code");

    assert_eq!(token.access_token, "ya29.initial-token");
    assert_eq!(token.refresh_token.as_deref(), Some("1//mock-refresh-token"));

    let refreshed = coordinator
        .refresh_oauth2_token(
            ProviderKind::Gmail,
            "gmail-client-id",
            "1//mock-refresh-token",
            Some(&format!("{base_url}/oauth/token")),
        )
        .await
        .expect("refresh_oauth2_token should succeed");

    assert_eq!(refreshed.access_token, "ya29.refreshed-token");
    let st = state.lock().unwrap();
    assert_eq!(st.refresh_calls, 1);
    assert!(st.token_calls[0].contains(&begin.code_verifier));
}

#[tokio::test]
async fn sy01_gmail_initial_and_history_incremental_sync_with_label_and_thread_mapping() {
    let state = Arc::new(Mutex::new(GmailMockState::default()));
    let base_url = start_gmail_mock_server(Arc::clone(&state)).await;
    let coordinator = MailSyncCoordinator::new();
    let account = gmail_account(base_url);
    let creds = CredentialPayload::OAuth2 {
        access_token: "ya29.initial-token".to_string(),
        refresh_token: Some("1//mock-refresh-token".to_string()),
        expires_at: None,
        scope: None,
    };

    // Initial full sync
    let (tx, mut rx) = mpsc::unbounded_channel();
    let initial = coordinator
        .sync_account_with_options(
            &account,
            &creds,
            &SyncOptions {
                cursor: None,
                phase: SyncPhase::Incremental,
                ..SyncOptions::default()
            },
            Some(&tx),
        )
        .await
        .expect("initial Gmail sync should succeed");

    assert_eq!(initial.fetched_messages.len(), 2);
    assert_eq!(initial.outcome.next_cursor.as_deref(), Some("1000"));
    assert!(initial.folders.iter().any(|f| f.role == FolderRole::Inbox));
    let m1 = initial
        .fetched_messages
        .iter()
        .find(|m| m.remote_id == "g-msg-1")
        .unwrap();
    assert_eq!(m1.thread_id.as_deref(), Some("t-1"));
    assert!(!m1.is_read);
    assert!(m1.is_starred);

    // Incremental History API sync using cursor "1000"
    let delta = coordinator
        .sync_account_with_options(
            &account,
            &creds,
            &SyncOptions {
                cursor: Some("1000".to_string()),
                phase: SyncPhase::Incremental,
                ..SyncOptions::default()
            },
            Some(&tx),
        )
        .await
        .expect("incremental Gmail History sync should succeed");

    assert_eq!(delta.fetched_messages.len(), 1);
    assert_eq!(delta.fetched_messages[0].remote_id, "g-msg-3");
    assert_eq!(delta.fetched_messages[0].thread_id.as_deref(), Some("t-3"));
    assert_eq!(delta.outcome.next_cursor.as_deref(), Some("1005"));
    assert!(state
        .lock()
        .unwrap()
        .history_calls
        .iter()
        .any(|q| q.contains("startHistoryId=1000")));

    let mut events = Vec::new();
    while let Ok(ev) = rx.try_recv() {
        events.push(ev);
    }
    assert!(events
        .iter()
        .any(|e| matches!(e, CoreEvent::SyncCompleted { .. })));
}

#[tokio::test]
async fn sy01_gmail_mutations_send_and_rate_limit_backoff() {
    let state = Arc::new(Mutex::new(GmailMockState {
        rate_limit_send_attempts: 1,
        ..Default::default()
    }));
    let base_url = start_gmail_mock_server(Arc::clone(&state)).await;
    let coordinator = MailSyncCoordinator::new();
    let account = gmail_account(base_url);
    let creds = CredentialPayload::OAuth2 {
        access_token: "ya29.initial-token".to_string(),
        refresh_token: None,
        expires_at: None,
        scope: None,
    };

    // Mark read, star, archive
    coordinator
        .mutate_remote_messages(
            &account,
            &creds,
            Some("INBOX"),
            &["g-msg-1".to_string()],
            &MessageMutation::MarkRead(true),
        )
        .await
        .expect("mark read");
    coordinator
        .mutate_remote_messages(
            &account,
            &creds,
            Some("INBOX"),
            &["g-msg-1".to_string()],
            &MessageMutation::MarkStarred(true),
        )
        .await
        .expect("star");
    coordinator
        .mutate_remote_messages(
            &account,
            &creds,
            Some("INBOX"),
            &["g-msg-1".to_string()],
            &MessageMutation::MoveToFolder {
                folder_id: "ARCHIVE".to_string(),
            },
        )
        .await
        .expect("archive");

    let msg = ComposeMessage {
        account_id: account.id.clone(),
        to: vec![EmailAddress {
            name: Some("Bob".into()),
            address: "bob@example.com".into(),
        }],
        cc: vec![],
        bcc: vec![],
        subject: "Test Gmail Send".to_string(),
        text_body: Some("Hello from AetherMail!".to_string()),
        html_body: None,
        in_reply_to: None,
        references: vec![],
        attachments: vec![],
    };

    let remote_id = coordinator
        .send_message_with_retry(
            &account,
            &creds,
            &msg,
            &RetryPolicy {
                max_attempts: 3,
                initial_backoff_ms: 10,
                max_backoff_ms: 50,
            },
        )
        .await
        .expect("send after 429 retry should succeed");

    assert_eq!(remote_id.as_deref(), Some("sent-g-1"));
    let st = state.lock().unwrap();
    assert_eq!(st.modify_calls.len(), 3);
    assert_eq!(st.sent_raw_messages.len(), 1);
    assert!(st.sent_raw_messages[0].contains("Subject: Test Gmail Send"));
    assert!(st.sent_raw_messages[0].contains("Hello from AetherMail!"));
}

#[tokio::test]
async fn sy04_gmail_401_unauthorized_returns_auth_error_and_emits_sync_failed() {
    let state = Arc::new(Mutex::new(GmailMockState {
        return_401: true,
        ..Default::default()
    }));
    let base_url = start_gmail_mock_server(state).await;
    let coordinator = MailSyncCoordinator::new();
    let account = gmail_account(base_url);
    let creds = CredentialPayload::OAuth2 {
        access_token: "expired-token".to_string(),
        refresh_token: None,
        expires_at: None,
        scope: None,
    };

    let (tx, mut rx) = mpsc::unbounded_channel();
    let err = coordinator
        .sync_account_with_options(&account, &creds, &SyncOptions::default(), Some(&tx))
        .await
        .expect_err("401 should fail with Auth error");
    assert!(matches!(err, CoreError::Auth(_)), "expected CoreError::Auth, got {err:?}");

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

#[tokio::test]
async fn sy12_gmail_history_deletions_and_404_expired_cursor_fallback() {
    let state = Arc::new(Mutex::new(GmailMockState::default()));
    let base_url = start_gmail_mock_server(Arc::clone(&state)).await;
    let coordinator = MailSyncCoordinator::new();
    let account = gmail_account(base_url);
    let creds = CredentialPayload::OAuth2 {
        access_token: "ya29.tok".to_string(),
        refresh_token: None,
        expires_at: None,
        scope: None,
    };

    // 1. History API returns messagesAdded + messagesDeleted
    let delta = coordinator
        .sync_account_with_options(
            &account,
            &creds,
            &SyncOptions {
                cursor: Some("1000".to_string()),
                phase: SyncPhase::Incremental,
                ..SyncOptions::default()
            },
            None,
        )
        .await
        .expect("history sync");
    assert_eq!(delta.deleted_remote_ids, vec!["g-msg-deleted".to_string()]);

    // 2. Expired historyId (HTTP 404) falls back to /messages list cleanly
    state.lock().unwrap().return_404_history = true;
    let fallback = coordinator
        .sync_account_with_options(
            &account,
            &creds,
            &SyncOptions {
                cursor: Some("1".to_string()),
                phase: SyncPhase::Incremental,
                ..SyncOptions::default()
            },
            None,
        )
        .await
        .expect("404 expired historyId should fall back to messages list");
    assert_eq!(fallback.fetched_messages.len(), 2);
    assert_eq!(fallback.outcome.next_cursor.as_deref(), Some("1000"));
}
