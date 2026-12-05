use std::sync::{Arc, Mutex};
use std::time::Duration;

use aethermail_sync::{MailSyncCoordinator, RetryPolicy, SyncOptions};
use aethermail_types::{
    AccountConfig, AuthKind, ComposeAttachment, ComposeMessage, CoreError, CoreEvent,
    CredentialPayload, EmailAddress, FolderRole, ProviderKind, ProviderPreset, ServerEndpoint,
    SyncPhase, TlsMode,
};
use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use chrono::Utc;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::TcpListener;
use tokio::sync::{mpsc, watch};

#[derive(Default)]
struct ImapMockState {
    commands: Vec<String>,
    id_command_seen: bool,
    reject_auth: bool,
    throttle_once: bool,
    push_idle_exists: bool,
    gb18030_raw_message: Vec<u8>,
}

async fn start_imap_mock_server(state: Arc<Mutex<ImapMockState>>) -> u16 {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();

    tokio::spawn(async move {
        loop {
            let Ok((stream, _)) = listener.accept().await else {
                break;
            };
            let state = Arc::clone(&state);
            tokio::spawn(async move {
                let (read_half, mut write_half) = stream.into_split();
                let mut reader = BufReader::new(read_half);
                let _ = write_half
                    .write_all(b"* OK Mock IMAP4rev1 Server Ready\r\n")
                    .await;

                let mut line = String::new();
                loop {
                    line.clear();
                    let n = match reader.read_line(&mut line).await {
                        Ok(0) | Err(_) => break,
                        Ok(n) => n,
                    };
                    if n == 0 {
                        break;
                    }
                    let trimmed = line.trim();
                    if trimmed.is_empty() {
                        continue;
                    }
                    state.lock().unwrap().commands.push(trimmed.to_string());

                    let mut parts = trimmed.splitn(2, ' ');
                    let tag = parts.next().unwrap_or("A0");
                    let rest = parts.next().unwrap_or("");
                    let upper = rest.to_ascii_uppercase();

                    if upper.starts_with("CAPABILITY") {
                        let _ = write_half
                            .write_all(
                                format!("* CAPABILITY IMAP4rev1 ID IDLE UIDPLUS\r\n{tag} OK CAPABILITY completed\r\n")
                                    .as_bytes(),
                            )
                            .await;
                    } else if upper.starts_with("LOGIN") {
                        let reject = state.lock().unwrap().reject_auth;
                        if reject {
                            let _ = write_half
                                .write_all(
                                    format!("{tag} NO [AUTHENTICATIONFAILED] Invalid credentials\r\n")
                                        .as_bytes(),
                                )
                                .await;
                        } else {
                            let _ = write_half
                                .write_all(format!("{tag} OK LOGIN completed\r\n").as_bytes())
                                .await;
                        }
                    } else if upper == "ID" || upper.starts_with("ID ") || upper.starts_with("ID(") {
                        state.lock().unwrap().id_command_seen = true;
                        let _ = write_half
                            .write_all(
                                format!(
                                    "* ID (\"name\" \"MockIMAP\" \"version\" \"1.0\")\r\n{tag} OK ID completed\r\n"
                                )
                                .as_bytes(),
                            )
                            .await;
                    } else if upper.starts_with("LIST") {
                        let resp = format!(
                            "* LIST (\\HasNoChildren) \"/\" \"INBOX\"\r\n\
                             * LIST (\\HasNoChildren \\Sent) \"/\" \"Sent Messages\"\r\n\
                             * LIST (\\HasNoChildren \\Drafts) \"/\" \"Drafts\"\r\n\
                             * LIST (\\HasNoChildren \\Trash) \"/\" \"Deleted Messages\"\r\n\
                             * LIST (\\HasNoChildren \\Junk) \"/\" \"Junk\"\r\n\
                             {tag} OK LIST completed\r\n"
                        );
                        let _ = write_half.write_all(resp.as_bytes()).await;
                    } else if upper.starts_with("SELECT") || upper.starts_with("EXAMINE") {
                        let resp = format!(
                            "* 3 EXISTS\r\n* 1 RECENT\r\n* OK [UIDVALIDITY 42] UIDs valid\r\n{tag} OK [READ-WRITE] SELECT completed\r\n"
                        );
                        let _ = write_half.write_all(resp.as_bytes()).await;
                    } else if upper.starts_with("UID SEARCH") {
                        let throttle = {
                            let mut st = state.lock().unwrap();
                            if st.throttle_once {
                                st.throttle_once = false;
                                true
                            } else {
                                false
                            }
                        };
                        if throttle {
                            let _ = write_half
                                .write_all(format!("{tag} NO [THROTTLED] Rate limit\r\n").as_bytes())
                                .await;
                        } else if upper.contains("SINCE") {
                            // Hot 30-day window returns UIDs 2 and 3
                            let _ = write_half
                                .write_all(
                                    format!("* SEARCH 2 3\r\n{tag} OK UID SEARCH completed\r\n")
                                        .as_bytes(),
                                )
                                .await;
                        } else {
                            // Full/cold range includes older UID 1
                            let _ = write_half
                                .write_all(
                                    format!("* SEARCH 1 2 3\r\n{tag} OK UID SEARCH completed\r\n")
                                        .as_bytes(),
                                )
                                .await;
                        }
                    } else if upper.starts_with("UID FETCH") {
                        let raw_msg = state.lock().unwrap().gb18030_raw_message.clone();
                        let is_headers_only = upper.contains("BODY.PEEK[HEADER]") || upper.contains("RFC822.HEADER");
                        let payload = if is_headers_only {
                            raw_msg
                                .windows(4)
                                .position(|w| w == b"\r\n\r\n")
                                .map(|p| raw_msg[..p + 4].to_vec())
                                .unwrap_or_else(|| raw_msg.clone())
                        } else {
                            raw_msg.clone()
                        };
                        let uid = if upper.contains(" 1 ") || upper.contains(" 1:") || upper.contains("FETCH 1 ") {
                            1
                        } else if upper.contains("4") {
                            4
                        } else {
                            2
                        };
                        let header_line = format!(
                            "* {uid} FETCH (UID {uid} FLAGS (\\Seen) INTERNALDATE \"04-Dec-2026 12:00:00 +0800\" RFC822 {{{}}}\r\n",
                            payload.len()
                        );
                        let _ = write_half.write_all(header_line.as_bytes()).await;
                        let _ = write_half.write_all(&payload).await;
                        let _ = write_half
                            .write_all(format!(")\r\n{tag} OK UID FETCH completed\r\n").as_bytes())
                            .await;
                    } else if upper.starts_with("IDLE") {
                        let _ = write_half.write_all(b"+ idling\r\n").await;
                        if state.lock().unwrap().push_idle_exists {
                            tokio::time::sleep(Duration::from_millis(40)).await;
                            let _ = write_half.write_all(b"* 4 EXISTS\r\n").await;
                        }
                        let mut done_line = String::new();
                        let _ = reader.read_line(&mut done_line).await;
                        let _ = write_half
                            .write_all(format!("{tag} OK IDLE terminated\r\n").as_bytes())
                            .await;
                    } else if upper.starts_with("LOGOUT") {
                        let _ = write_half
                            .write_all(format!("* BYE IMAP4rev1 Server logging out\r\n{tag} OK LOGOUT completed\r\n").as_bytes())
                            .await;
                        break;
                    } else {
                        let _ = write_half
                            .write_all(format!("{tag} OK completed\r\n").as_bytes())
                            .await;
                    }
                }
            });
        }
    });

    port
}

#[derive(Default)]
struct SmtpMockState {
    received_data: Vec<String>,
    fail_temp_421_once: bool,
    reject_auth: bool,
}

async fn start_smtp_mock_server(state: Arc<Mutex<SmtpMockState>>) -> u16 {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();

    tokio::spawn(async move {
        loop {
            let Ok((stream, _)) = listener.accept().await else {
                break;
            };
            let state = Arc::clone(&state);
            tokio::spawn(async move {
                let (read_half, mut write_half) = stream.into_split();
                let mut reader = BufReader::new(read_half);
                let _ = write_half.write_all(b"220 mock.smtp.local ESMTP\r\n").await;

                let mut line = String::new();
                let mut in_data = false;
                let mut data_buf = String::new();

                loop {
                    line.clear();
                    let n = match reader.read_line(&mut line).await {
                        Ok(0) | Err(_) => break,
                        Ok(n) => n,
                    };
                    if n == 0 {
                        break;
                    }

                    if in_data {
                        if line.trim_end_matches(&['\r', '\n'][..]) == "." {
                            in_data = false;
                            state.lock().unwrap().received_data.push(data_buf.clone());
                            data_buf.clear();
                            let _ = write_half
                                .write_all(b"250 2.0.0 OK queued as <smtp-msg-1@mock.local>\r\n")
                                .await;
                        } else {
                            data_buf.push_str(&line);
                        }
                        continue;
                    }

                    let upper = line.trim().to_ascii_uppercase();
                    if upper.starts_with("EHLO") || upper.starts_with("HELO") {
                        let _ = write_half
                            .write_all(b"250-mock.smtp.local\r\n250 AUTH PLAIN LOGIN\r\n")
                            .await;
                    } else if upper.starts_with("AUTH") {
                        if state.lock().unwrap().reject_auth {
                            let _ = write_half
                                .write_all(b"535 5.7.8 Authentication credentials invalid\r\n")
                                .await;
                        } else if upper.starts_with("AUTH LOGIN") && !upper.contains(' ') {
                            let _ = write_half.write_all(b"334 VXNlcm5hbWU6\r\n").await;
                            let mut u = String::new();
                            let _ = reader.read_line(&mut u).await;
                            let _ = write_half.write_all(b"334 UGFzc3dvcmQ6\r\n").await;
                            let mut p = String::new();
                            let _ = reader.read_line(&mut p).await;
                            let _ = write_half
                                .write_all(b"235 2.7.0 Authentication successful\r\n")
                                .await;
                        } else {
                            let _ = write_half
                                .write_all(b"235 2.7.0 Authentication successful\r\n")
                                .await;
                        }
                    } else if upper.starts_with("MAIL FROM") {
                        let temp_fail = {
                            let mut st = state.lock().unwrap();
                            if st.fail_temp_421_once {
                                st.fail_temp_421_once = false;
                                true
                            } else {
                                false
                            }
                        };
                        if temp_fail {
                            let _ = write_half
                                .write_all(b"421 4.7.0 Temporary rate limit, try again\r\n")
                                .await;
                        } else {
                            let _ = write_half.write_all(b"250 2.1.0 OK\r\n").await;
                        }
                    } else if upper.starts_with("RCPT TO") {
                        let _ = write_half.write_all(b"250 2.1.5 OK\r\n").await;
                    } else if upper == "DATA" {
                        in_data = true;
                        let _ = write_half
                            .write_all(b"354 End data with <CR><LF>.<CR><LF>\r\n")
                            .await;
                    } else if upper == "QUIT" {
                        let _ = write_half.write_all(b"221 Bye\r\n").await;
                        break;
                    } else {
                        let _ = write_half.write_all(b"250 OK\r\n").await;
                    }
                }
            });
        }
    });

    port
}

fn build_qq_gb18030_raw_email() -> Vec<u8> {
    let mut raw = Vec::new();
    // Exact GB18030-encoded bytes for "QQ邮箱账单 €29.90" and "朱镕基先生您好，实付 €29.90。"
    let subj_gb18030: &[u8] = &[
        81, 81, 211, 202, 207, 228, 213, 203, 181, 165, 32, 162, 227, 50, 57, 46, 57, 48,
    ];
    let body_gb18030: &[u8] = &[
        214, 236, 233, 70, 187, 249, 207, 200, 201, 250, 196, 250, 186, 195, 163, 172, 202, 181,
        184, 182, 32, 162, 227, 50, 57, 46, 57, 48, 161, 163,
    ];
    raw.extend_from_slice(b"From: sender@qq.com\r\nTo: me@qq.com\r\nSubject: ");
    raw.extend_from_slice(subj_gb18030);
    raw.extend_from_slice(b"\r\nDate: Thu, 04 Dec 2026 12:00:00 +0800\r\nContent-Type: text/plain; charset=gb18030\r\n\r\n");
    raw.extend_from_slice(body_gb18030);
    raw
}

fn imap_account(provider: ProviderKind, imap_port: u16, smtp_port: u16) -> AccountConfig {
    let now = Utc::now();
    AccountConfig {
        id: format!("acc-{provider:?}"),
        email: "user@qq.com".to_string(),
        display_name: Some("CN User".to_string()),
        provider,
        auth_kind: AuthKind::AppPassword,
        imap: Some(ServerEndpoint {
            host: "127.0.0.1".to_string(),
            port: imap_port,
            tls: TlsMode::Plaintext,
        }),
        smtp: Some(ServerEndpoint {
            host: "127.0.0.1".to_string(),
            port: smtp_port,
            tls: TlsMode::Plaintext,
        }),
        oauth_client_id: None,
        api_base_url: None,
        sync_enabled: true,
        created_at: now,
        updated_at: now,
    }
}

#[test]
fn sy03_verifies_provider_presets_for_qq_163_icloud_and_custom() {
    let qq = ProviderPreset::for_provider(ProviderKind::QQ);
    assert_eq!(qq.imap.as_ref().unwrap().host, "imap.qq.com");
    assert_eq!(qq.imap.as_ref().unwrap().port, 993);

    let netease = ProviderPreset::for_provider(ProviderKind::NetEase163);
    assert_eq!(netease.imap.as_ref().unwrap().host, "imap.163.com");
    assert_eq!(netease.smtp.as_ref().unwrap().host, "smtp.163.com");

    let icloud = ProviderPreset::for_provider(ProviderKind::ICloud);
    assert_eq!(icloud.imap.as_ref().unwrap().host, "imap.mail.me.com");
    assert_eq!(icloud.smtp.as_ref().unwrap().tls, TlsMode::StartTls);

    let custom = ProviderPreset::for_provider(ProviderKind::CustomIMAP);
    assert!(custom.imap.is_none());
}

#[tokio::test]
async fn sy03_imap_qq_gb18030_folder_mapping_163_id_and_two_phase_sync() {
    let raw_gb18030 = build_qq_gb18030_raw_email();
    let imap_state = Arc::new(Mutex::new(ImapMockState {
        gb18030_raw_message: raw_gb18030.clone(),
        throttle_once: true,
        ..Default::default()
    }));
    let imap_port = start_imap_mock_server(Arc::clone(&imap_state)).await;
    let coordinator = MailSyncCoordinator::new();

    // Test NetEase 163 IMAP ID handshake + Phase 1 (HeadersFast hot 30-day) + rate limit retry
    let account_163 = imap_account(ProviderKind::NetEase163, imap_port, 0);
    let creds = CredentialPayload::Password {
        username: "user@163.com".to_string(),
        secret: "app-secret".to_string(),
    };

    let phase1 = coordinator
        .sync_account_with_options(
            &account_163,
            &creds,
            &SyncOptions {
                cursor: None,
                phase: SyncPhase::HeadersFast,
                hot_window_days: 30,
                batch_limit: Some(50),
                retry_policy: RetryPolicy {
                    max_attempts: 3,
                    initial_backoff_ms: 10,
                    max_backoff_ms: 50,
                },
            },
            None,
        )
        .await
        .expect("Phase 1 HeadersFast should succeed after throttle retry");

    assert_eq!(phase1.phase, SyncPhase::HeadersFast);
    assert!(imap_state.lock().unwrap().id_command_seen, "NetEase 163 must send IMAP ID handshake");
    assert!(phase1.folders.iter().any(|f| f.role == FolderRole::Inbox));
    assert!(phase1.folders.iter().any(|f| f.role == FolderRole::Sent));
    assert!(phase1.folders.iter().any(|f| f.role == FolderRole::Trash));
    assert!(phase1.outcome.next_cursor.is_some(), "Phase 1 must emit cursor for cold backfill");

    // Phase 2: BodiesBackfill resuming from Phase 1 cursor on QQ Mail with raw GB18030 bytes
    let account_qq = imap_account(ProviderKind::QQ, imap_port, 0);
    let phase2 = coordinator
        .sync_account_with_options(
            &account_qq,
            &creds,
            &SyncOptions {
                cursor: phase1.outcome.next_cursor.clone(),
                phase: SyncPhase::BodiesBackfill,
                hot_window_days: 30,
                batch_limit: Some(50),
                retry_policy: RetryPolicy::default(),
            },
            None,
        )
        .await
        .expect("Phase 2 BodiesBackfill should fetch full raw GB18030 RFC822");

    assert_eq!(phase2.phase, SyncPhase::BodiesBackfill);
    let msg = phase2
        .fetched_messages
        .first()
        .expect("backfill should return fetched messages");
    assert_eq!(
        msg.raw_rfc822.as_deref(),
        Some(raw_gb18030.as_slice()),
        "raw GB18030 bytes must be preserved losslessly for aethermail-auto MIME repair"
    );
}

#[tokio::test]
async fn sy03_imap_idle_realtime_push_wakeup_emits_events() {
    let imap_state = Arc::new(Mutex::new(ImapMockState {
        gb18030_raw_message: build_qq_gb18030_raw_email(),
        push_idle_exists: true,
        ..Default::default()
    }));
    let imap_port = start_imap_mock_server(Arc::clone(&imap_state)).await;
    let coordinator = MailSyncCoordinator::new();
    let account = imap_account(ProviderKind::QQ, imap_port, 0);
    let creds = CredentialPayload::Password {
        username: "user@qq.com".into(),
        secret: "app-secret".into(),
    };

    let (tx, mut rx) = mpsc::unbounded_channel();
    let (shutdown_tx, shutdown_rx) = watch::channel(false);

    let handle = tokio::spawn(async move {
        coordinator
            .watch_imap_idle(&account, &creds, "INBOX", tx, shutdown_rx)
            .await
    });

    let ev = tokio::time::timeout(Duration::from_secs(2), async {
        loop {
            match rx.recv().await {
                Some(e @ CoreEvent::MessagesChanged { .. })
                | Some(
                    e @ CoreEvent::SyncCompleted {
                        phase: SyncPhase::IdlePush,
                        ..
                    },
                ) => break Some(e),
                Some(_) => continue,
                None => break None,
            }
        }
    })
    .await
    .expect("IMAP IDLE should emit push event before timeout")
    .expect("channel should yield event");

    let _ = shutdown_tx.send(true);
    let idle_res = handle.await.unwrap();
    assert!(idle_res.is_ok(), "IDLE loop should exit cleanly on shutdown: {idle_res:?}");
    assert!(matches!(
        ev,
        CoreEvent::MessagesChanged { .. }
            | CoreEvent::SyncCompleted {
                phase: SyncPhase::IdlePush,
                ..
            }
    ));
}

#[tokio::test]
async fn sy03_smtp_send_with_attachment_and_outbox_retry() {
    let smtp_state = Arc::new(Mutex::new(SmtpMockState {
        fail_temp_421_once: true,
        ..Default::default()
    }));
    let smtp_port = start_smtp_mock_server(Arc::clone(&smtp_state)).await;
    let coordinator = MailSyncCoordinator::new();
    let account = imap_account(ProviderKind::QQ, 0, smtp_port);
    let creds = CredentialPayload::Password {
        username: "user@qq.com".into(),
        secret: "qq-auth-code".into(),
    };

    let compose = ComposeMessage {
        account_id: account.id.clone(),
        to: vec![EmailAddress {
            name: Some("Recipient".into()),
            address: "dest@example.com".into(),
        }],
        cc: vec![],
        bcc: vec![],
        subject: "带附件的测试邮件".to_string(),
        text_body: Some("请查收附件。".to_string()),
        html_body: None,
        in_reply_to: None,
        references: vec![],
        attachments: vec![ComposeAttachment {
            filename: "report.pdf".to_string(),
            content_type: "application/pdf".to_string(),
            data_base64: STANDARD.encode(b"%PDF-1.4\nhello"),
        }],
    };

    let sent_id = coordinator
        .send_message_with_retry(
            &account,
            &creds,
            &compose,
            &RetryPolicy {
                max_attempts: 3,
                initial_backoff_ms: 10,
                max_backoff_ms: 40,
            },
        )
        .await
        .expect("SMTP send should retry 421 and succeed");

    assert!(sent_id.is_some());
    let st = smtp_state.lock().unwrap();
    assert_eq!(st.received_data.len(), 1);
    assert!(st.received_data[0].contains("report.pdf"));
    assert!(st.received_data[0].contains("application/pdf"));
}

#[test]
fn sy03_decodes_imap_modified_utf7_chinese_folders() {
    use aethermail_sync::imap::decode_imap_mutf7;
    assert_eq!(decode_imap_mutf7("&V4NXPpCuTvY-"), "垃圾邮件");
    assert_eq!(decode_imap_mutf7("&XfJT0ZAB-"), "已发送");
    assert_eq!(decode_imap_mutf7("&XfJSIJZk-"), "已删除");
    assert_eq!(decode_imap_mutf7("&g0l6P3ux-"), "草稿箱");
    assert_eq!(decode_imap_mutf7("A&-B"), "A&B");
    assert_eq!(decode_imap_mutf7("INBOX"), "INBOX");
}

#[tokio::test]
async fn sy03_smtp_auth_login_fallback_and_gmail_app_password_routing() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let smtp_port = listener.local_addr().unwrap().port();
    let received = Arc::new(Mutex::new(Vec::<String>::new()));
    let received_clone = Arc::clone(&received);

    tokio::spawn(async move {
        let Ok((stream, _)) = listener.accept().await else { return };
        let (read_half, mut write_half) = stream.into_split();
        let mut reader = BufReader::new(read_half);
        let _ = write_half.write_all(b"220 login-only.smtp.local ESMTP\r\n").await;
        let mut line = String::new();
        let mut in_data = false;
        let mut data_buf = String::new();
        loop {
            line.clear();
            let Ok(n) = reader.read_line(&mut line).await else { break };
            if n == 0 { break; }
            if in_data {
                if line.trim_end_matches(&['\r', '\n'][..]) == "." {
                    in_data = false;
                    received_clone.lock().unwrap().push(data_buf.clone());
                    data_buf.clear();
                    let _ = write_half.write_all(b"250 2.0.0 OK queued\r\n").await;
                } else {
                    data_buf.push_str(&line);
                }
                continue;
            }
            let upper = line.trim().to_ascii_uppercase();
            if upper.starts_with("EHLO") {
                let _ = write_half.write_all(b"250-login-only\r\n250 AUTH LOGIN\r\n").await;
            } else if upper == "AUTH LOGIN" {
                let _ = write_half.write_all(b"334 VXNlcm5hbWU6\r\n").await;
                let mut u = String::new();
                let _ = reader.read_line(&mut u).await;
                let _ = write_half.write_all(b"334 UGFzc3dvcmQ6\r\n").await;
                let mut p = String::new();
                let _ = reader.read_line(&mut p).await;
                let _ = write_half.write_all(b"235 Authentication succeeded\r\n").await;
            } else if upper.starts_with("MAIL FROM") || upper.starts_with("RCPT TO") {
                let _ = write_half.write_all(b"250 OK\r\n").await;
            } else if upper == "DATA" {
                in_data = true;
                let _ = write_half.write_all(b"354 End data\r\n").await;
            } else if upper == "QUIT" {
                let _ = write_half.write_all(b"221 Bye\r\n").await;
                break;
            } else {
                let _ = write_half.write_all(b"250 OK\r\n").await;
            }
        }
    });

    let mut account = imap_account(ProviderKind::Gmail, 0, smtp_port);
    account.email = "alex@gmail.com".to_string();
    account.auth_kind = AuthKind::AppPassword;
    let creds = CredentialPayload::Password {
        username: "alex@gmail.com".into(),
        secret: "gmail-app-password".into(),
    };
    let compose = ComposeMessage {
        account_id: account.id.clone(),
        to: vec![EmailAddress { name: None, address: "bob@example.com".into() }],
        cc: vec![],
        bcc: vec![],
        subject: "中文主题测试".into(),
        text_body: Some("正文".into()),
        html_body: None,
        in_reply_to: None,
        references: vec![],
        attachments: vec![],
    };

    let coordinator = MailSyncCoordinator::new();
    let res = coordinator
        .send_message_with_retry(&account, &creds, &compose, &RetryPolicy::default())
        .await
        .expect("Gmail AppPassword via SMTP AUTH LOGIN should succeed");
    assert!(res.is_some());
    let raw = received.lock().unwrap()[0].clone();
    assert!(raw.contains("=?UTF-8?B?"), "non-ASCII subject should be RFC2047 encoded: {raw}");
}

#[tokio::test]
async fn sy04_imap_authenticationfailed_returns_auth_error_without_retry_loop() {
    let imap_state = Arc::new(Mutex::new(ImapMockState {
        reject_auth: true,
        ..Default::default()
    }));
    let imap_port = start_imap_mock_server(Arc::clone(&imap_state)).await;
    let coordinator = MailSyncCoordinator::new();
    let account = imap_account(ProviderKind::QQ, imap_port, 0);
    let creds = CredentialPayload::Password {
        username: "user@qq.com".into(),
        secret: "wrong-secret".into(),
    };

    let (tx, mut rx) = mpsc::unbounded_channel();
    let err = coordinator
        .sync_account_with_options(&account, &creds, &SyncOptions::default(), Some(&tx))
        .await
        .expect_err("AUTHENTICATIONFAILED should fail with Auth error");
    assert!(matches!(err, CoreError::Auth(_)));

    // Verify no infinite retry loop (LOGIN attempted only once)
    let login_count = imap_state
        .lock()
        .unwrap()
        .commands
        .iter()
        .filter(|c| c.to_ascii_uppercase().contains("LOGIN"))
        .count();
    assert_eq!(login_count, 1);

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

#[test]
fn sy05_tls_connector_initializes_without_crypto_provider_panic() {
    aethermail_sync::tls::build_tls_connector()
        .expect("TLS connector should initialize cleanly without CryptoProvider panic");
}
