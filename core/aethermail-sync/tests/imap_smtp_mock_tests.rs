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
    defer_idle_push_to_second: bool,
    fail_uid_move: bool,
    idle_count: u32,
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
                    } else if upper.starts_with("UID MOVE") {
                        let fail_move = state.lock().unwrap().fail_uid_move;
                        if fail_move {
                            let _ = write_half
                                .write_all(format!("{tag} NO [CANNOT] MOVE not supported\r\n").as_bytes())
                                .await;
                        } else {
                            let _ = write_half
                                .write_all(format!("{tag} OK UID MOVE completed\r\n").as_bytes())
                                .await;
                        }
                    } else if upper.starts_with("IDLE") {
                        let (idle_num, should_push) = {
                            let mut st = state.lock().unwrap();
                            st.idle_count += 1;
                            let n = st.idle_count;
                            let push = st.push_idle_exists && (!st.defer_idle_push_to_second || n >= 2);
                            (n, push)
                        };
                        let _ = idle_num;
                        let _ = write_half.write_all(b"+ idling\r\n").await;
                        if should_push {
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
                ..SyncOptions::default()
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
                ..SyncOptions::default()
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

#[tokio::test]
async fn sy06_imap_unquoted_list_and_batched_body_peek_and_local_tls() {
    // 1. Test unquoted LIST delimiter handling (`"/" INBOX`), \Noselect filtering, and BODY.PEEK[]
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let saw_body_peek = Arc::new(Mutex::new(false));
    let saw_rfc822_mark_seen = Arc::new(Mutex::new(false));
    let peek_flag = Arc::clone(&saw_body_peek);
    let rfc822_flag = Arc::clone(&saw_rfc822_mark_seen);

    tokio::spawn(async move {
        if let Ok((stream, _)) = listener.accept().await {
            let (r, mut w) = stream.into_split();
            let mut reader = BufReader::new(r);
            let _ = w.write_all(b"* OK Ready\r\n").await;
            let mut line = String::new();
            loop {
                line.clear();
                if reader.read_line(&mut line).await.unwrap_or(0) == 0 {
                    break;
                }
                let trimmed = line.trim();
                let mut parts = trimmed.splitn(2, ' ');
                let tag = parts.next().unwrap_or("A0");
                let upper = parts.next().unwrap_or("").to_ascii_uppercase();
                if upper.starts_with("CAPABILITY") {
                    let _ = w.write_all(format!("* CAPABILITY IMAP4rev1\r\n{tag} OK\r\n").as_bytes()).await;
                } else if upper.starts_with("LOGIN") {
                    let _ = w.write_all(format!("{tag} OK LOGIN\r\n").as_bytes()).await;
                } else if upper.starts_with("LIST") {
                    let resp = format!(
                        "* LIST (\\Noselect \\HasChildren) \"/\" \"[Gmail]\"\r\n\
                         * LIST (\\HasNoChildren) \"/\" INBOX\r\n\
                         * LIST (\\HasNoChildren \\Sent) \"/\" \"Sent Messages\"\r\n\
                         {tag} OK LIST\r\n"
                    );
                    let _ = w.write_all(resp.as_bytes()).await;
                } else if upper.starts_with("SELECT") {
                    let _ = w.write_all(format!("{tag} OK [READ-WRITE] SELECT\r\n").as_bytes()).await;
                } else if upper.starts_with("UID SEARCH") {
                    if upper.contains("ALL") {
                        let _ = w.write_all(format!("* SEARCH 11 12\r\n{tag} OK\r\n").as_bytes()).await;
                    } else {
                        let _ = w.write_all(format!("* SEARCH\r\n{tag} OK\r\n").as_bytes()).await;
                    }
                } else if upper.starts_with("UID FETCH") {
                    if upper.contains("BODY.PEEK[]") {
                        *peek_flag.lock().unwrap() = true;
                    }
                    if upper.contains("RFC822") {
                        *rfc822_flag.lock().unwrap() = true;
                    }
                    let body = b"From: Alice <a@test.com>\r\nSubject: Batch Test\r\n\r\nHello unread mail";
                    if upper.contains("11,12") {
                        let hdr11 = format!("* 1 FETCH (UID 11 FLAGS () INTERNALDATE \"05-Dec-2026 10:00:00 +0800\" BODY[] {{{}}}\r\n", body.len());
                        let _ = w.write_all(hdr11.as_bytes()).await;
                        let _ = w.write_all(body).await;
                        let _ = w.write_all(b")\r\n").await;
                        let hdr12 = format!("* 2 FETCH (UID 12 FLAGS (\\Flagged) BODY[] {{{}}}\r\n", body.len());
                        let _ = w.write_all(hdr12.as_bytes()).await;
                        let _ = w.write_all(body).await;
                        let _ = w.write_all(format!(")\r\n{tag} OK UID FETCH\r\n").as_bytes()).await;
                    } else {
                        let _ = w.write_all(format!("{tag} OK UID FETCH\r\n").as_bytes()).await;
                    }
                } else if upper.starts_with("LOGOUT") {
                    let _ = w.write_all(format!("{tag} OK LOGOUT\r\n").as_bytes()).await;
                    break;
                } else {
                    let _ = w.write_all(format!("{tag} OK\r\n").as_bytes()).await;
                }
            }
        }
    });

    let coordinator = MailSyncCoordinator::new();
    let account = imap_account(ProviderKind::CustomIMAP, port, 0);
    let creds = CredentialPayload::Password {
        username: "u@test.com".into(),
        secret: "sec".into(),
    };
    let out = coordinator
        .sync_account_with_options(&account, &creds, &SyncOptions::default(), None)
        .await
        .expect("unquoted LIST + batched BODY.PEEK[] sync should succeed");

    assert!(*saw_body_peek.lock().unwrap(), "must fetch using BODY.PEEK[]");
    assert!(!*saw_rfc822_mark_seen.lock().unwrap(), "must NOT use RFC822 which marks unread messages Seen");
    assert!(!out.folders.iter().any(|f| f.remote_id == "[Gmail]" || f.remote_id == "/"));
    let inbox = out.folders.iter().find(|f| f.role == FolderRole::Inbox).expect("unquoted INBOX parsed");
    assert_eq!(inbox.remote_id, "INBOX");
    assert_eq!(inbox.id, format!("{}::INBOX", account.id));
    assert!(out.fetched_messages.iter().any(|m| m.uid == Some(11) && !m.is_read));
    assert!(out.fetched_messages.iter().any(|m| m.uid == Some(12) && m.is_starred));
}

#[tokio::test]
async fn sy07_http_connect_proxy_and_scutil_parser_and_local_tls_server() {
    // Verify scutil --proxy parsing
    let scutil_out = "<dictionary> {\n  HTTPEnable : 1\n  HTTPProxy : 127.0.0.1\n  HTTPPort : 7890\n  HTTPSEnable : 1\n  HTTPSProxy : 127.0.0.1\n  HTTPSPort : 7890\n  SOCKSEnable : 1\n  SOCKSProxy : 127.0.0.1\n  SOCKSPort : 7891\n}\n";
    let parsed = aethermail_sync::tls::parse_scutil_proxy_output(scutil_out);
    assert_eq!(parsed.http_or_https.as_ref().map(|p| (p.host.as_str(), p.port)), Some(("127.0.0.1", 7890)));
    assert_eq!(parsed.socks5.as_ref().map(|p| (p.host.as_str(), p.port)), Some(("127.0.0.1", 7891)));

    // Spin up a local TLS echo server (via rcgen + tokio-rustls) AND an HTTP CONNECT proxy
    aethermail_sync::tls::ensure_tls_provider_installed();
    let cert = rcgen::generate_simple_self_signed(vec!["localhost".to_string()]).unwrap();
    let cert_der = rustls::pki_types::CertificateDer::from(cert.cert.der().to_vec());
    let key_der = rustls::pki_types::PrivateKeyDer::Pkcs8(
        rustls::pki_types::PrivatePkcs8KeyDer::from(cert.key_pair.serialize_der()),
    );
    let server_cfg = rustls::ServerConfig::builder_with_provider(Arc::new(
        rustls::crypto::aws_lc_rs::default_provider(),
    ))
    .with_safe_default_protocol_versions()
    .unwrap()
    .with_no_client_auth()
    .with_single_cert(vec![cert_der.clone()], key_der)
    .unwrap();
    let acceptor = tokio_rustls::TlsAcceptor::from(Arc::new(server_cfg));

    let tls_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let tls_port = tls_listener.local_addr().unwrap().port();
    tokio::spawn(async move {
        if let Ok((sock, _)) = tls_listener.accept().await {
            if let Ok(mut tls_stream) = acceptor.accept(sock).await {
                let _ = tls_stream.write_all(b"* OK Local Real TLS Ready\r\n").await;
            }
        }
    });

    let proxy_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let proxy_port = proxy_listener.local_addr().unwrap().port();
    tokio::spawn(async move {
        if let Ok((client_sock, _)) = proxy_listener.accept().await {
            let (cr, mut cw) = client_sock.into_split();
            let mut br = BufReader::new(cr);
            let mut req_line = String::new();
            let _ = br.read_line(&mut req_line).await;
            loop {
                let mut h = String::new();
                if br.read_line(&mut h).await.unwrap_or(0) == 0 || h.trim().is_empty() {
                    break;
                }
            }
            let _ = cw.write_all(b"HTTP/1.1 200 Connection Established\r\n\r\n").await;
            let mut client_tcp = br.into_inner().reunite(cw).unwrap();
            if let Ok(mut target_tcp) = tokio::net::TcpStream::connect(("127.0.0.1", tls_port)).await {
                let _ = tokio::io::copy_bidirectional(&mut client_tcp, &mut target_tcp).await;
            }
        }
    });

    let tunneled = aethermail_sync::tls::connect_via_http_proxy(
        &aethermail_sync::tls::ProxyEndpoint {
            host: "127.0.0.1".to_string(),
            port: proxy_port,
            username: None,
            password: None,
        },
        "localhost",
        tls_port,
    )
    .await
    .expect("HTTP CONNECT tunnel should succeed");

    let mut roots = rustls::RootCertStore::empty();
    roots.add(cert_der).unwrap();
    let client_cfg = rustls::ClientConfig::builder_with_provider(Arc::new(
        rustls::crypto::aws_lc_rs::default_provider(),
    ))
    .with_safe_default_protocol_versions()
    .unwrap()
    .with_root_certificates(roots)
    .with_no_client_auth();
    let connector = tokio_rustls::TlsConnector::from(Arc::new(client_cfg));
    let mut tls_client = connector
        .connect(rustls::pki_types::ServerName::try_from("localhost").unwrap(), tunneled)
        .await
        .expect("Real TLS handshake over HTTP CONNECT proxy should succeed");
    let mut br = BufReader::new(&mut tls_client);
    let mut greeting = String::new();
    br.read_line(&mut greeting).await.unwrap();
    assert_eq!(greeting.trim(), "* OK Local Real TLS Ready");
}

#[tokio::test]
async fn sy08_imap_backfill_before_uid_and_mutate_move_fallback() {
    let raw_msg = b"From: tester@example.com\r\nSubject: Old mail\r\n\r\nOld body\r\n".to_vec();
    let imap_state = Arc::new(Mutex::new(ImapMockState {
        gb18030_raw_message: raw_msg,
        fail_uid_move: true,
        ..Default::default()
    }));
    let imap_port = start_imap_mock_server(Arc::clone(&imap_state)).await;

    let coordinator = MailSyncCoordinator::new();
    let account = imap_account(ProviderKind::QQ, imap_port, 0);
    let creds = CredentialPayload::Password {
        username: "user@qq.com".to_string(),
        secret: "auth-code".to_string(),
    };

    // Mock server UID SEARCH ALL returns [1, 2, 3]; with before_uid=3 & batch_limit=1, returns [2] & has_more_history=true
    let batch = coordinator
        .sync_account_with_options(
            &account,
            &creds,
            &SyncOptions {
                phase: SyncPhase::BodiesBackfill,
                before_uid: Some(3),
                batch_limit: Some(1),
                ..SyncOptions::default()
            },
            None,
        )
        .await
        .expect("backfill before_uid=3");

    assert_eq!(batch.fetched_messages.len(), 1);
    assert_eq!(batch.fetched_messages[0].uid, Some(2));
    assert_eq!(batch.oldest_uid, Some(2));
    assert!(batch.has_more_history, "UID 1 still remains older than 2");
    assert_eq!(batch.total_remote_hint, Some(2));

    // mutate_imap should fall back from failed UID MOVE to UID COPY + UID STORE \Deleted + EXPUNGE
    coordinator
        .mutate_remote_messages(
            &account,
            &creds,
            Some("INBOX"),
            &["2".to_string()],
            &aethermail_types::MessageMutation::MoveToFolder {
                folder_id: "Archive".to_string(),
            },
        )
        .await
        .expect("COPY fallback should succeed");

    let cmds = imap_state.lock().unwrap().commands.clone();
    assert!(cmds.iter().any(|c| c.contains("UID MOVE 2 \"Archive\"")));
    assert!(cmds.iter().any(|c| c.contains("UID COPY 2 \"Archive\"")));
    assert!(cmds.iter().any(|c| c.contains("UID STORE 2 +FLAGS.SILENT (\\Deleted)")));
    assert!(cmds.iter().any(|c| c.contains("EXPUNGE")));
}

#[tokio::test]
async fn sy09_imap_idle_keepalive_and_push_event() {
    let imap_state = Arc::new(Mutex::new(ImapMockState {
        push_idle_exists: true,
        defer_idle_push_to_second: true,
        gb18030_raw_message: b"From: alert@example.com\r\nSubject: IDLE\r\n\r\nPush\r\n".to_vec(),
        ..Default::default()
    }));
    let imap_port = start_imap_mock_server(Arc::clone(&imap_state)).await;
    let account = imap_account(ProviderKind::QQ, imap_port, 0);
    let creds = CredentialPayload::Password {
        username: "user@qq.com".to_string(),
        secret: "auth-code".to_string(),
    };

    let (tx, mut rx) = mpsc::unbounded_channel();
    let (shutdown_tx, shutdown_rx) = watch::channel(false);

    let handle = tokio::spawn(async move {
        aethermail_sync::imap::watch_imap_idle_with_keepalive(&account, &creds, "INBOX", tx, shutdown_rx, 1).await
    });

    // Cycle 1: 1s keepalive triggers DONE and re-enters IDLE. Cycle 2 pushes `* 4 EXISTS`.
    let mut got_push = false;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(4);
    while tokio::time::Instant::now() < deadline {
        if let Ok(Some(ev)) = tokio::time::timeout(Duration::from_millis(200), rx.recv()).await {
            if matches!(ev, CoreEvent::SyncCompleted { phase: SyncPhase::IdlePush, .. }) {
                got_push = true;
                break;
            }
        }
    }
    let _ = shutdown_tx.send(true);
    let _ = tokio::time::timeout(Duration::from_secs(2), handle).await;

    assert!(got_push, "should receive IdlePush SyncCompleted after keepalive cycle");
    assert!(imap_state.lock().unwrap().idle_count >= 2, "IDLE should restart after keepalive DONE");
}

#[tokio::test]
async fn sy10_imap_uidvalidity_reset_non_utf8_and_uidplus_absence_expunge() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let cmds = Arc::new(Mutex::new(Vec::<String>::new()));
    let cmds_srv = Arc::clone(&cmds);

    tokio::spawn(async move {
        loop {
            let Ok((stream, _)) = listener.accept().await else { break };
            let cmds_c = Arc::clone(&cmds_srv);
            tokio::spawn(async move {
                let (r, mut w) = stream.into_split();
                let mut br = BufReader::new(r);
                let _ = w.write_all(b"* OK Ready\r\n").await;
                let mut line = String::new();
                loop {
                    line.clear();
                    if br.read_line(&mut line).await.unwrap_or(0) == 0 { break; }
                    let trimmed = line.trim().to_string();
                    cmds_c.lock().unwrap().push(trimmed.clone());
                    let mut parts = trimmed.splitn(2, ' ');
                    let tag = parts.next().unwrap_or("A0");
                    let upper = parts.next().unwrap_or("").to_ascii_uppercase();
                    if upper.starts_with("CAPABILITY") {
                        // Intentionally omit UIDPLUS to test bare EXPUNGE fallback
                        let _ = w.write_all(format!("* CAPABILITY IMAP4rev1\r\n{tag} OK\r\n").as_bytes()).await;
                    } else if upper.starts_with("LOGIN") {
                        let _ = w.write_all(format!("{tag} OK LOGIN\r\n").as_bytes()).await;
                    } else if upper.starts_with("LIST") {
                        // Raw non-UTF8 GBK bytes in custom folder name
                        let mut resp = b"* LIST (\\HasNoChildren) \"/\" \"INBOX\"\r\n* LIST (\\HasNoChildren) \"/\" \"".to_vec();
                        resp.extend_from_slice(&[0xD5, 0xCA, 0xB5, 0xA5]); // raw GBK
                        resp.extend_from_slice(format!("\"\r\n{tag} OK\r\n").as_bytes());
                        let _ = w.write_all(&resp).await;
                    } else if upper.starts_with("SELECT") {
                        let _ = w.write_all(format!("* 1 EXISTS\r\n* OK [UIDVALIDITY 999] valid\r\n{tag} OK\r\n").as_bytes()).await;
                    } else if upper.starts_with("UID SEARCH") {
                        let _ = w.write_all(format!("* SEARCH 1\r\n{tag} OK\r\n").as_bytes()).await;
                    } else if upper.starts_with("UID FETCH") {
                        let body = b"From: a@b.com\r\nSubject: MultiLit\r\n\r\nBody\r\n";
                        let _ = w.write_all(format!("* 1 FETCH (UID 1 FLAGS () BODY[] {{{}}}\r\n", body.len()).as_bytes()).await;
                        let _ = w.write_all(body).await;
                        let _ = w.write_all(format!(")\r\n{tag} OK\r\n").as_bytes()).await;
                    } else if upper.starts_with("UID MOVE") {
                        let _ = w.write_all(format!("{tag} NO unsupported\r\n").as_bytes()).await;
                    } else if upper.starts_with("LOGOUT") {
                        let _ = w.write_all(format!("{tag} OK BYE\r\n").as_bytes()).await;
                        break;
                    } else {
                        let _ = w.write_all(format!("{tag} OK\r\n").as_bytes()).await;
                    }
                }
            });
        }
    });

    let coordinator = MailSyncCoordinator::new();
    let account = imap_account(ProviderKind::CustomIMAP, port, 0);
    let creds = CredentialPayload::Password { username: "u".into(), secret: "p".into() };

    // expected_uid_validity=100 differs from server UIDVALIDITY=999 -> ignores uidnext:500 and fetches UID 1!
    let out = coordinator
        .sync_account_with_options(
            &account,
            &creds,
            &SyncOptions {
                cursor: Some("uidnext:500".to_string()),
                expected_uid_validity: Some(100),
                phase: SyncPhase::Incremental,
                ..SyncOptions::default()
            },
            None,
        )
        .await
        .expect("UIDVALIDITY reset sync should succeed despite raw GBK LIST");
    assert_eq!(out.uid_validity, Some(999));
    assert_eq!(out.fetched_messages.len(), 1);
    assert_eq!(out.fetched_messages[0].uid, Some(1));

    // Without UIDPLUS, Move fallback must emit bare EXPUNGE
    coordinator
        .mutate_remote_messages(
            &account,
            &creds,
            Some("INBOX"),
            &["1".to_string()],
            &aethermail_types::MessageMutation::MoveToFolder {
                folder_id: "Archive".to_string(),
            },
        )
        .await
        .expect("move fallback without UIDPLUS");
    assert!(cmds.lock().unwrap().iter().any(|c| c.ends_with(" EXPUNGE")));
}

#[tokio::test]
async fn sy11_smtp_bare_lf_5xx_no_retry_and_html_with_attachment_bcc() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let smtp_port = listener.local_addr().unwrap().port();
    let mail_from_attempts = Arc::new(Mutex::new(0usize));
    let mf_srv = Arc::clone(&mail_from_attempts);
    let received_raw = Arc::new(Mutex::new(Vec::<String>::new()));
    let recv_srv = Arc::clone(&received_raw);
    let reject_550 = Arc::new(Mutex::new(false));
    let rej_srv = Arc::clone(&reject_550);

    tokio::spawn(async move {
        loop {
            let Ok((stream, _)) = listener.accept().await else { break };
            let mf = Arc::clone(&mf_srv);
            let rv = Arc::clone(&recv_srv);
            let rj = Arc::clone(&rej_srv);
            tokio::spawn(async move {
                let (r, mut w) = stream.into_split();
                let mut br = BufReader::new(r);
                let _ = w.write_all(b"220 mock.smtp\r\n").await;
                let mut line = String::new();
                let mut in_data = false;
                let mut data = String::new();
                loop {
                    line.clear();
                    if br.read_line(&mut line).await.unwrap_or(0) == 0 { break; }
                    if in_data {
                        if line == ".\r\n" {
                            in_data = false;
                            rv.lock().unwrap().push(data.clone());
                            data.clear();
                            // Bare 3-digit reply without trailing space!
                            let _ = w.write_all(b"250\r\n").await;
                        } else {
                            data.push_str(&line);
                        }
                        continue;
                    }
                    let up = line.trim().to_ascii_uppercase();
                    if up.starts_with("EHLO") {
                        let _ = w.write_all(b"250 AUTH PLAIN\r\n").await;
                    } else if up.starts_with("AUTH") {
                        let _ = w.write_all(b"235 OK\r\n").await;
                    } else if up.starts_with("MAIL FROM") {
                        *mf.lock().unwrap() += 1;
                        if *rj.lock().unwrap() {
                            let _ = w.write_all(b"550 5.1.0 Sender rejected\r\n").await;
                        } else {
                            let _ = w.write_all(b"250 OK\r\n").await;
                        }
                    } else if up.starts_with("RCPT TO") {
                        let _ = w.write_all(b"250 OK\r\n").await;
                    } else if up == "DATA" {
                        in_data = true;
                        let _ = w.write_all(b"354 Go\r\n").await;
                    } else if up == "QUIT" {
                        let _ = w.write_all(b"221 Bye\r\n").await;
                        break;
                    }
                }
            });
        }
    });

    let coordinator = MailSyncCoordinator::new();
    let account = imap_account(ProviderKind::QQ, 0, smtp_port);
    let creds = CredentialPayload::Password { username: "u@qq.com".into(), secret: "p".into() };
    let compose = ComposeMessage {
        account_id: account.id.clone(),
        to: vec![EmailAddress { name: None, address: "to@example.com".into() }],
        cc: vec![],
        bcc: vec![EmailAddress { name: None, address: "bcc@example.com".into() }],
        subject: "HTML + Att".into(),
        text_body: Some("line1\n.dotted_line".into()),
        html_body: Some("<p>Rich HTML</p>".into()),
        in_reply_to: Some("<orig@example.com>".into()),
        references: vec!["<ref1@example.com>".into()],
        attachments: vec![ComposeAttachment {
            filename: "a.bin".into(),
            content_type: "application/octet-stream".into(),
            data_base64: STANDARD.encode(vec![42u8; 120]),
        }],
    };

    coordinator
        .send_message_with_retry(&account, &creds, &compose, &RetryPolicy::default())
        .await
        .expect("SMTP bare-250 + bare-LF dot-stuff + HTML+att should succeed");
    let raw_sent = received_raw.lock().unwrap()[0].clone();
    assert!(raw_sent.contains("<p>Rich HTML</p>"));
    assert!(raw_sent.contains("Bcc: bcc@example.com"));
    assert!(raw_sent.contains("References: <ref1@example.com>"));
    assert!(raw_sent.contains("..dotted_line\r\n"));

    // Permanent 550 must NOT retry 4 times
    *mail_from_attempts.lock().unwrap() = 0;
    *reject_550.lock().unwrap() = true;
    let err = coordinator
        .send_message_with_retry(&account, &creds, &compose, &RetryPolicy { max_attempts: 4, initial_backoff_ms: 5, max_backoff_ms: 10 })
        .await
        .expect_err("550 must fail");
    assert!(matches!(err, CoreError::Validation(_)));
    assert_eq!(*mail_from_attempts.lock().unwrap(), 1);
}
