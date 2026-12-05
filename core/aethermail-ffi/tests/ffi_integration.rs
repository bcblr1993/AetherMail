use std::ffi::{CStr, CString};
use std::ptr;
use std::sync::Arc;
use std::thread;

use aethermail_core::{
    AetherCoreHandle, aether_create, aether_destroy, aether_free_string, aether_invoke,
    aether_poll_events,
};
use aethermail_types::{
    AccountConfig, AttachmentBytesResult, AuthKind, BackfillRequest, BackfillResult, ComposeMessage,
    CoreConfig, CoreEvent, CredentialPayload, EmailAddress, ErrorCode, ExtractionKind,
    ExtractionResult, ListMessagesQuery, LogicalOp, MessageDetail, MessageMutation, MessagePage,
    OAuth2BeginResult, PingResult, ProviderKind, RpcCommand, RpcRequest, RpcResponse, RuleAction,
    RuleConditionGroup, RuleDefinition, RuleField, RuleOperator, RulePredicate, SearchRequest,
    SearchResponse, StorageStats,
};
use base64::Engine as _;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use chrono::Utc;
use tempfile::TempDir;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;

struct HandleGuard(*mut AetherCoreHandle);

// SAFETY: AetherCoreHandle wraps thread-safe Rust components (Mutex/Arc/Tokio runtime).
unsafe impl Send for HandleGuard {}
unsafe impl Sync for HandleGuard {}

impl Drop for HandleGuard {
    fn drop(&mut self) {
        unsafe {
            aether_destroy(self.0);
        }
    }
}

fn create_handle(data_dir: &std::path::Path) -> HandleGuard {
    let cfg = CoreConfig {
        data_dir: data_dir.to_string_lossy().to_string(),
        log_level: Some("info".to_string()),
        enable_search: true,
    };
    let cfg_c = CString::new(serde_json::to_string(&cfg).unwrap()).unwrap();
    let mut err_ptr: *mut std::ffi::c_char = ptr::null_mut();
    let handle = unsafe { aether_create(cfg_c.as_ptr(), &mut err_ptr) };
    if !err_ptr.is_null() {
        let msg = unsafe { CStr::from_ptr(err_ptr) }
            .to_string_lossy()
            .into_owned();
        unsafe { aether_free_string(err_ptr) };
        panic!("unexpected aether_create error: {msg}");
    }
    assert!(!handle.is_null());
    HandleGuard(handle)
}

fn invoke_json<T: serde::de::DeserializeOwned>(
    handle: *mut AetherCoreHandle,
    id: &str,
    command: RpcCommand,
) -> RpcResponse<T> {
    let req = RpcRequest {
        id: id.to_string(),
        command,
    };
    let req_c = CString::new(serde_json::to_string(&req).unwrap()).unwrap();
    let resp_ptr = unsafe { aether_invoke(handle, req_c.as_ptr()) };
    assert!(!resp_ptr.is_null());
    let resp_str = unsafe { CStr::from_ptr(resp_ptr) }
        .to_string_lossy()
        .into_owned();
    unsafe { aether_free_string(resp_ptr) };
    serde_json::from_str(&resp_str).expect("valid RpcResponse JSON")
}

fn poll_events(handle: *mut AetherCoreHandle, max: u32) -> Vec<CoreEvent> {
    let ptr = unsafe { aether_poll_events(handle, max) };
    assert!(!ptr.is_null());
    let s = unsafe { CStr::from_ptr(ptr) }.to_string_lossy().into_owned();
    unsafe { aether_free_string(ptr) };
    serde_json::from_str(&s).expect("valid CoreEvent JSON array")
}

async fn start_mock_gmail_server() -> (String, std::sync::Arc<std::sync::Mutex<Vec<String>>>) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let base_url = format!("http://{addr}");
    let sent_payloads = Arc::new(std::sync::Mutex::new(Vec::new()));
    let sent_clone = Arc::clone(&sent_payloads);

    let raw_otp_eml = concat!(
        "From: GitHub <noreply@github.com>\r\n",
        "To: user@example.com\r\n",
        "Subject: [GitHub] Please verify your device\r\n",
        "Message-ID: <otp-1@github.com>\r\n",
        "Content-Type: multipart/mixed; boundary=\"bnd-1\"\r\n",
        "\r\n",
        "--bnd-1\r\n",
        "Content-Type: text/html; charset=utf-8\r\n",
        "\r\n",
        "<html><body>Your GitHub verification code is <b>492817</b>. Valid for 10 minutes.",
        "<img src=\"https://pixel.example/open.gif\" width=\"1\" height=\"1\"/></body></html>\r\n",
        "--bnd-1\r\n",
        "Content-Type: text/plain; name=\"recovery.txt\"\r\n",
        "Content-Disposition: attachment; filename=\"recovery.txt\"\r\n",
        "\r\n",
        "backup-code-xyz\r\n",
        "--bnd-1--\r\n"
    );
    let raw_b64 = URL_SAFE_NO_PAD.encode(raw_otp_eml.as_bytes());

    tokio::spawn(async move {
        loop {
            let Ok((mut stream, _)) = listener.accept().await else {
                break;
            };
            let raw_b64 = raw_b64.clone();
            let sent_clone = Arc::clone(&sent_clone);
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
                let header_str = String::from_utf8_lossy(&buf[..header_end]).to_string();
                let mut lines = header_str.split("\r\n");
                let req_line = lines.next().unwrap_or("");
                let mut parts = req_line.split_whitespace();
                let method = parts.next().unwrap_or("GET");
                let target = parts.next().unwrap_or("/");
                let mut content_len = 0usize;
                for line in lines {
                    if let Some((k, v)) = line.split_once(':') {
                        if k.trim().eq_ignore_ascii_case("content-length") {
                            content_len = v.trim().parse().unwrap_or(0);
                        }
                    }
                }
                while buf.len() < header_end + content_len {
                    let n = match stream.read(&mut tmp).await {
                        Ok(0) | Err(_) => break,
                        Ok(n) => n,
                    };
                    buf.extend_from_slice(&tmp[..n]);
                }
                let body = String::from_utf8_lossy(
                    &buf[header_end..buf.len().min(header_end + content_len)],
                )
                .to_string();

                let path = target.split('?').next().unwrap_or(target);
                let (status, resp_body) = match (method, path) {
                    ("GET", "/gmail/v1/users/me/profile") => (
                        "200 OK",
                        r#"{"emailAddress":"user@example.com","historyId":"1001"}"#.to_string(),
                    ),
                    ("GET", "/gmail/v1/users/me/labels") => (
                        "200 OK",
                        r#"{"labels":[{"id":"INBOX","name":"INBOX"},{"id":"SENT","name":"SENT"}]}"#
                            .to_string(),
                    ),
                    ("GET", "/gmail/v1/users/me/messages") => (
                        "200 OK",
                        r#"{"messages":[{"id":"gm-1","threadId":"th-1"}]}"#.to_string(),
                    ),
                    ("GET", "/gmail/v1/users/me/messages/gm-1") => (
                        "200 OK",
                        serde_json::json!({
                            "id": "gm-1",
                            "threadId": "th-1",
                            "labelIds": ["INBOX", "UNREAD"],
                            "snippet": "Your GitHub verification code is 492817",
                            "internalDate": "1764860000000",
                            "raw": raw_b64
                        })
                        .to_string(),
                    ),
                    ("POST", "/gmail/v1/users/me/messages/send") => {
                        sent_clone.lock().unwrap().push(body);
                        ("200 OK", r#"{"id":"sent-900","threadId":"th-sent"}"#.to_string())
                    }
                    _ => ("404 Not Found", r#"{"error":{"message":"not found"}}"#.to_string()),
                };

                let http_resp = format!(
                    "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{resp_body}",
                    resp_body.len()
                );
                let _ = stream.write_all(http_resp.as_bytes()).await;
            });
        }
    });

    (base_url, sent_payloads)
}

#[test]
fn ffi01_and_ffi02_lifecycle_errors_and_null_safety() {
    let tmp = TempDir::new().unwrap();

    // NULL / invalid config tests
    let mut err_ptr: *mut std::ffi::c_char = ptr::null_mut();
    let null_handle = unsafe { aether_create(ptr::null(), &mut err_ptr) };
    assert!(null_handle.is_null());
    assert!(!err_ptr.is_null());
    unsafe { aether_free_string(err_ptr) };

    let bad_cfg = CString::new(r#"{"data_dir":""}"#).unwrap();
    let mut err_ptr2: *mut std::ffi::c_char = ptr::null_mut();
    let empty_dir_handle = unsafe { aether_create(bad_cfg.as_ptr(), &mut err_ptr2) };
    assert!(empty_dir_handle.is_null());
    assert!(!err_ptr2.is_null());
    unsafe { aether_free_string(err_ptr2) };

    // Safe no-op calls on NULL
    unsafe {
        aether_destroy(ptr::null_mut());
        aether_free_string(ptr::null_mut());
    }
    let null_events = poll_events(ptr::null_mut(), 10);
    assert!(null_events.is_empty());

    let null_invoke_ptr = unsafe { aether_invoke(ptr::null_mut(), ptr::null()) };
    let null_invoke_str = unsafe { CStr::from_ptr(null_invoke_ptr) }
        .to_string_lossy()
        .into_owned();
    unsafe { aether_free_string(null_invoke_ptr) };
    let err_resp: RpcResponse<serde_json::Value> = serde_json::from_str(&null_invoke_str).unwrap();
    assert!(!err_resp.ok);
    assert_eq!(err_resp.error.unwrap().code, ErrorCode::InvalidRequest);

    // Valid runtime + malformed JSON + Ping + NotFound + PKCE + StorageStats
    let guard = create_handle(tmp.path());

    let malformed = CString::new("{not-json").unwrap();
    let malformed_ptr = unsafe { aether_invoke(guard.0, malformed.as_ptr()) };
    let malformed_str = unsafe { CStr::from_ptr(malformed_ptr) }
        .to_string_lossy()
        .into_owned();
    unsafe { aether_free_string(malformed_ptr) };
    let malformed_resp: RpcResponse<serde_json::Value> =
        serde_json::from_str(&malformed_str).unwrap();
    assert!(!malformed_resp.ok);
    assert_eq!(
        malformed_resp.error.unwrap().code,
        ErrorCode::InvalidRequest
    );

    let ping: RpcResponse<PingResult> = invoke_json(guard.0, "req-ping", RpcCommand::Ping);
    assert!(ping.ok);
    assert_eq!(ping.result.unwrap().protocol_version, 1);

    let missing_msg: RpcResponse<MessageDetail> = invoke_json(
        guard.0,
        "req-missing",
        RpcCommand::GetMessage {
            message_id: "does-not-exist".into(),
        },
    );
    assert!(!missing_msg.ok);
    assert_eq!(missing_msg.error.unwrap().code, ErrorCode::NotFound);

    let pkce: RpcResponse<OAuth2BeginResult> = invoke_json(
        guard.0,
        "req-pkce",
        RpcCommand::BeginOAuth2Pkce {
            provider: ProviderKind::Gmail,
            client_id: "cid-123".into(),
            redirect_uri: "http://127.0.0.1:41234/cb".into(),
            auth_url_override: None,
        },
    );
    assert!(pkce.ok);
    let pkce_res = pkce.result.unwrap();
    assert!(pkce_res.authorization_url.contains("code_challenge="));
    assert!(!pkce_res.code_verifier.is_empty());

    let stats: RpcResponse<StorageStats> =
        invoke_json(guard.0, "req-stats", RpcCommand::GetStorageStats);
    assert!(stats.ok);
    assert_eq!(stats.result.unwrap().account_count, 0);
}

#[test]
fn ffi01_end_to_end_sync_search_auto_rules_and_send_via_c_abi() {
    let rt = tokio::runtime::Runtime::new().unwrap();
    let (base_url, sent_payloads) = rt.block_on(start_mock_gmail_server());

    let tmp = TempDir::new().unwrap();
    let guard = create_handle(tmp.path());

    // 1. Upsert account pointing to mock Gmail server
    let now = Utc::now();
    let account = AccountConfig {
        id: "acc-gmail".into(),
        email: "user@example.com".into(),
        display_name: Some("User".into()),
        provider: ProviderKind::Gmail,
        auth_kind: AuthKind::OAuth2Pkce,
        imap: None,
        smtp: None,
        oauth_client_id: Some("cid".into()),
        api_base_url: Some(base_url),
        sync_enabled: true,
        created_at: now,
        updated_at: now,
    };
    let acc_resp: RpcResponse<AccountConfig> = invoke_json(
        guard.0,
        "up-acc",
        RpcCommand::UpsertAccount { account },
    );
    assert!(acc_resp.ok);

    // 2. Sync account via C ABI -> parses MIME, strips pixel, extracts OTP, stores blobs, indexes Tantivy
    let creds = CredentialPayload::OAuth2 {
        access_token: "tok-123".into(),
        refresh_token: Some("ref-123".into()),
        expires_at: None,
        scope: None,
    };
    let sync_resp: RpcResponse<bool> = invoke_json(
        guard.0,
        "sync-1",
        RpcCommand::SyncAccount {
            account_id: "acc-gmail".into(),
            credentials: creds.clone(),
            full_sync: true,
        },
    );
    assert!(sync_resp.ok);

    // 3. Poll events -> SyncStarted, ExtractionDetected, MessagesChanged, SyncCompleted
    let events = poll_events(guard.0, 64);
    assert!(events
        .iter()
        .any(|e| matches!(e, CoreEvent::SyncStarted { .. })));
    assert!(events
        .iter()
        .any(|e| matches!(e, CoreEvent::ExtractionDetected { .. })));
    assert!(events
        .iter()
        .any(|e| matches!(e, CoreEvent::MessagesChanged { .. })));
    assert!(events
        .iter()
        .any(|e| matches!(e, CoreEvent::SyncCompleted { .. })));
    assert!(poll_events(guard.0, 64).is_empty());

    // 4. List messages & get detail & attachment bytes & extractions
    let page_resp: RpcResponse<MessagePage> = invoke_json(
        guard.0,
        "list-1",
        RpcCommand::ListMessages {
            query: ListMessagesQuery {
                account_id: Some("acc-gmail".into()),
                limit: 20,
                ..Default::default()
            },
        },
    );
    let page = page_resp.result.unwrap();
    assert_eq!(page.items.len(), 1);
    let msg_id = page.items[0].id.clone();
    assert_eq!(page.items[0].tracking_pixels_stripped, 1);

    let detail_resp: RpcResponse<MessageDetail> = invoke_json(
        guard.0,
        "get-1",
        RpcCommand::GetMessage {
            message_id: msg_id.clone(),
        },
    );
    let detail = detail_resp.result.unwrap();
    assert_eq!(detail.attachments.len(), 1);
    assert!(!detail
        .sanitized_html_body
        .as_deref()
        .unwrap()
        .contains("pixel.example"));

    let att_resp: RpcResponse<AttachmentBytesResult> = invoke_json(
        guard.0,
        "att-1",
        RpcCommand::GetAttachmentBytes {
            attachment_id: detail.attachments[0].id.clone(),
        },
    );
    let att_bytes = base64::engine::general_purpose::STANDARD
        .decode(att_resp.result.unwrap().data_base64)
        .unwrap();
    assert_eq!(att_bytes, b"backup-code-xyz");

    let ext_resp: RpcResponse<Vec<ExtractionResult>> = invoke_json(
        guard.0,
        "ext-1",
        RpcCommand::ListExtractions {
            account_id: Some("acc-gmail".into()),
            kind: Some(ExtractionKind::Otp),
            limit: 10,
            offset: 0,
        },
    );
    assert_eq!(ext_resp.result.unwrap().len(), 1);

    // 5. Search messages via Tantivy
    let search_resp: RpcResponse<SearchResponse> = invoke_json(
        guard.0,
        "srch-1",
        RpcCommand::SearchMessages {
            request: SearchRequest {
                query: "492817".into(),
                account_id: Some("acc-gmail".into()),
                limit: 10,
                offset: 0,
                highlight: true,
            },
        },
    );
    assert_eq!(search_resp.result.unwrap().total_hits, 1);

    // 6. Save rule & run historical backfill with RuleBackfillProgress event
    let rule = RuleDefinition {
        id: "rule-otp-star".into(),
        name: "Star GitHub OTP".into(),
        enabled: true,
        priority: 1,
        account_id: Some("acc-gmail".into()),
        stop_processing: false,
        condition: RuleConditionGroup {
            op: LogicalOp::And,
            predicates: vec![RulePredicate {
                field: RuleField::Subject,
                operator: RuleOperator::Contains,
                value: "GitHub".into(),
                case_sensitive: false,
            }],
            groups: vec![],
        },
        actions: vec![RuleAction::Star, RuleAction::AddLabel { label: "Security".into() }],
        created_at: now,
        updated_at: now,
    };
    let rule_resp: RpcResponse<RuleDefinition> =
        invoke_json(guard.0, "rule-1", RpcCommand::UpsertRule { rule });
    assert!(rule_resp.ok);

    let bf_resp: RpcResponse<BackfillResult> = invoke_json(
        guard.0,
        "bf-1",
        RpcCommand::RunRuleBackfill {
            request: BackfillRequest {
                rule_id: "rule-otp-star".into(),
                account_id: Some("acc-gmail".into()),
                batch_size: 50,
                dry_run: false,
            },
        },
    );
    let bf = bf_resp.result.unwrap();
    assert_eq!(bf.matched_count, 1);
    assert_eq!(bf.modified_count, 1);
    let bf_events = poll_events(guard.0, 32);
    assert!(bf_events
        .iter()
        .any(|e| matches!(e, CoreEvent::RuleBackfillProgress { done: true, .. })));

    // 7. Mutate with "archive" sentinel and verify message moved
    let mut_resp: RpcResponse<bool> = invoke_json(
        guard.0,
        "mut-1",
        RpcCommand::MutateMessages {
            message_ids: vec![msg_id.clone()],
            mutation: MessageMutation::MoveToFolder {
                folder_id: "archive".into(),
            },
        },
    );
    assert!(mut_resp.ok);

    // 8. Send message & verify SendCompleted event
    let send_resp: RpcResponse<bool> = invoke_json(
        guard.0,
        "send-1",
        RpcCommand::SendMessage {
            message: ComposeMessage {
                account_id: "acc-gmail".into(),
                to: vec![EmailAddress {
                    name: Some("Bob".into()),
                    address: "bob@example.com".into(),
                }],
                cc: vec![],
                bcc: vec![],
                subject: "Hello from FFI".into(),
                text_body: Some("Hi Bob".into()),
                html_body: None,
                in_reply_to: None,
                references: vec![],
                attachments: vec![],
            },
            credentials: creds,
            local_ref: "local-out-1".into(),
        },
    );
    assert!(send_resp.ok);
    assert_eq!(sent_payloads.lock().unwrap().len(), 1);
    let send_events = poll_events(guard.0, 16);
    assert!(send_events.iter().any(|e| matches!(
        e,
        CoreEvent::SendCompleted {
            local_ref,
            remote_id: Some(_),
            ..
        } if local_ref == "local-out-1"
    )));

    // 9. Verify sent message persisted in local Sent folder and indexed in Tantivy
    let sent_page: RpcResponse<MessagePage> = invoke_json(
        guard.0,
        "list-sent",
        RpcCommand::ListMessages {
            query: ListMessagesQuery {
                account_id: Some("acc-gmail".into()),
                folder_role: Some(aethermail_types::FolderRole::Sent),
                limit: 10,
                ..Default::default()
            },
        },
    );
    assert_eq!(sent_page.result.unwrap().items.len(), 1);

    let sent_search: RpcResponse<SearchResponse> = invoke_json(
        guard.0,
        "srch-sent",
        RpcCommand::SearchMessages {
            request: SearchRequest {
                query: "Hello from FFI".into(),
                account_id: Some("acc-gmail".into()),
                limit: 10,
                offset: 0,
                highlight: false,
            },
        },
    );
    assert_eq!(sent_search.result.unwrap().total_hits, 1);

    // 10. Verify "trash" sentinel moves message to Trash role folder
    let trash_resp: RpcResponse<bool> = invoke_json(
        guard.0,
        "trash-1",
        RpcCommand::MutateMessages {
            message_ids: vec![msg_id],
            mutation: MessageMutation::MoveToFolder {
                folder_id: "trash".into(),
            },
        },
    );
    assert!(trash_resp.ok);
    let trash_page: RpcResponse<MessagePage> = invoke_json(
        guard.0,
        "list-trash",
        RpcCommand::ListMessages {
            query: ListMessagesQuery {
                account_id: Some("acc-gmail".into()),
                folder_role: Some(aethermail_types::FolderRole::Trash),
                limit: 10,
                ..Default::default()
            },
        },
    );
    assert_eq!(trash_page.result.unwrap().items.len(), 1);
}

#[test]
fn ffi03_multithreaded_concurrent_invoke_and_poll_stress() {
    let tmp = TempDir::new().unwrap();
    let guard = Arc::new(create_handle(tmp.path()));

    let mut handles = Vec::new();
    for tid in 0..16 {
        let g = Arc::clone(&guard);
        handles.push(thread::spawn(move || {
            for iter in 0..70 {
                let req_id = format!("t{tid}-i{iter}");
                let ping: RpcResponse<PingResult> =
                    invoke_json(g.0, &req_id, RpcCommand::Ping);
                assert!(ping.ok);
                assert_eq!(ping.id, req_id);

                if iter % 5 == 0 {
                    let _ = poll_events(g.0, 16);
                }
                if iter % 10 == 0 {
                    let stats: RpcResponse<StorageStats> =
                        invoke_json(g.0, &format!("{req_id}-s"), RpcCommand::GetStorageStats);
                    assert!(stats.ok);
                }
            }
        }));
    }

    for h in handles {
        h.join().expect("worker thread should not panic");
    }
}
