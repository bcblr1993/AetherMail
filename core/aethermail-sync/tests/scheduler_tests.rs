use std::sync::{Arc, Mutex};

use aethermail_sync::{MailSyncCoordinator, OutboxEntry, RetryPolicy, SyncOptions, SyncScheduler};
use aethermail_types::{
    AccountConfig, AccountStatus, AuthKind, ComposeMessage, CoreError, CoreEvent,
    CredentialPayload, EmailAddress, ProviderKind, SyncPhase,
};
use chrono::Utc;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;

#[derive(Default)]
struct SchedulerMockState {
    gmail_syncs: usize,
    outlook_401: bool,
    send_attempts: usize,
}

async fn start_scheduler_http_mock(state: Arc<Mutex<SchedulerMockState>>) -> String {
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
                let mut buf = Vec::with_capacity(4096);
                let mut tmp = [0u8; 2048];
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
                let header_str = String::from_utf8_lossy(&buf[..header_end]);
                let req_line = header_str.lines().next().unwrap_or("");
                let target = req_line.split_whitespace().nth(1).unwrap_or("/");
                let path = target.split('?').next().unwrap_or(target);

                let (status, body) = {
                    let mut st = state.lock().unwrap();
                    match path {
                        "/gmail/v1/users/me/profile" => {
                            st.gmail_syncs += 1;
                            (
                                "200 OK",
                                r#"{"emailAddress":"a@gmail.com","historyId":"500"}"#.to_string(),
                            )
                        }
                        "/gmail/v1/users/me/labels" => (
                            "200 OK",
                            r#"{"labels":[{"id":"INBOX","name":"INBOX","type":"system"}]}"#
                                .to_string(),
                        ),
                        "/gmail/v1/users/me/messages" => {
                            ("200 OK", r#"{"messages":[]}"#.to_string())
                        }
                        "/gmail/v1/users/me/messages/send" => {
                            st.send_attempts += 1;
                            if st.send_attempts == 1 {
                                (
                                    "429 Too Many Requests",
                                    r#"{"error":{"code":429,"message":"rate limit"}}"#.to_string(),
                                )
                            } else {
                                ("200 OK", r#"{"id":"outbox-sent-1"}"#.to_string())
                            }
                        }
                        "/v1.0/me/mailFolders" if st.outlook_401 => (
                            "401 Unauthorized",
                            r#"{"error":{"code":"InvalidAuthenticationToken"}}"#.to_string(),
                        ),
                        _ => ("404 Not Found", "{}".to_string()),
                    }
                };

                let resp = format!(
                    "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                    body.len()
                );
                let _ = stream.write_all(resp.as_bytes()).await;
            });
        }
    });

    base_url
}

fn make_oauth_account(id: &str, email: &str, provider: ProviderKind, base_url: String) -> AccountConfig {
    let now = Utc::now();
    AccountConfig {
        id: id.to_string(),
        email: email.to_string(),
        display_name: None,
        provider,
        auth_kind: AuthKind::OAuth2Pkce,
        imap: None,
        smtp: None,
        oauth_client_id: Some("cid".to_string()),
        api_base_url: Some(base_url),
        sync_enabled: true,
        created_at: now,
        updated_at: now,
    }
}

#[tokio::test]
async fn scheduler_coordinates_multiple_accounts_tracks_status_and_emits_events() {
    let state = Arc::new(Mutex::new(SchedulerMockState {
        outlook_401: true,
        ..Default::default()
    }));
    let base_url = start_scheduler_http_mock(Arc::clone(&state)).await;
    let scheduler = SyncScheduler::new(MailSyncCoordinator::new());

    let gmail = make_oauth_account("acc-g", "a@gmail.com", ProviderKind::Gmail, base_url.clone());
    let outlook = make_oauth_account("acc-o", "o@outlook.com", ProviderKind::Outlook, base_url);
    let creds = CredentialPayload::OAuth2 {
        access_token: "tok".into(),
        refresh_token: None,
        expires_at: None,
        scope: None,
    };

    scheduler
        .register_account(
            gmail.clone(),
            creds.clone(),
            SyncOptions {
                phase: SyncPhase::Incremental,
                ..SyncOptions::default()
            },
        )
        .expect("register gmail");
    scheduler
        .register_account(
            outlook.clone(),
            creds.clone(),
            SyncOptions {
                phase: SyncPhase::Incremental,
                ..SyncOptions::default()
            },
        )
        .expect("register outlook");

    let results = scheduler
        .sync_all_once()
        .await
        .expect("sync_all_once should complete");
    assert_eq!(results.len(), 2);

    let g_res = results.iter().find(|(id, _)| id == "acc-g").unwrap();
    assert!(g_res.1.is_ok());
    assert_eq!(scheduler.account_status("acc-g"), AccountStatus::Idle);

    let o_res = results.iter().find(|(id, _)| id == "acc-o").unwrap();
    assert!(matches!(o_res.1, Err(CoreError::Auth(_))));
    assert_eq!(scheduler.account_status("acc-o"), AccountStatus::AuthRequired);

    let events = scheduler.drain_events();
    assert!(events
        .iter()
        .any(|e| matches!(e, CoreEvent::SyncStarted { account_id, .. } if account_id == "acc-g")));
    assert!(events.iter().any(|e| matches!(
        e,
        CoreEvent::SyncCompleted { account_id, .. } if account_id == "acc-g"
    )));
    assert!(events.iter().any(|e| matches!(
        e,
        CoreEvent::SyncFailed {
            account_id,
            auth_expired: true,
            ..
        } if account_id == "acc-o"
    )));

    // Outbox retry on 429
    scheduler
        .enqueue_outbox(OutboxEntry {
            local_ref: "local-1".to_string(),
            account: gmail,
            credentials: creds,
            message: ComposeMessage {
                account_id: "acc-g".to_string(),
                to: vec![EmailAddress {
                    name: None,
                    address: "b@example.com".to_string(),
                }],
                cc: vec![],
                bcc: vec![],
                subject: "Outbox Retry".to_string(),
                text_body: Some("Body".to_string()),
                html_body: None,
                in_reply_to: None,
                references: vec![],
                attachments: vec![],
            },
            attempts: 0,
        })
        .expect("enqueue outbox");

    let outbox_res = scheduler
        .flush_outbox(&RetryPolicy {
            max_attempts: 3,
            initial_backoff_ms: 10,
            max_backoff_ms: 30,
        })
        .await
        .expect("flush_outbox");
    assert_eq!(outbox_res.len(), 1);
    assert_eq!(outbox_res[0].0, "local-1");
    assert_eq!(outbox_res[0].1.as_ref().unwrap().as_deref(), Some("outbox-sent-1"));

    let outbox_events = scheduler.drain_events();
    assert!(outbox_events.iter().any(|e| matches!(
        e,
        CoreEvent::SendCompleted {
            local_ref,
            remote_id: Some(rid),
            ..
        } if local_ref == "local-1" && rid == "outbox-sent-1"
    )));
}
