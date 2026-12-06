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

#[test]
fn ffi04_bidirectional_mutation_writeback_and_backfill_and_oauth_refresh() {
    use std::sync::Mutex;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let imap_commands = Arc::new(Mutex::new(Vec::<String>::new()));
    let imap_cmds_srv = Arc::clone(&imap_commands);
    let rt = tokio::runtime::Runtime::new().unwrap();

    // 1. Local Mock IMAP server supporting UID SEARCH ALL ([1, 2, 3]), UID FETCH, and UID STORE
    let imap_port = rt.block_on(async move {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        tokio::spawn(async move {
            loop {
                let Ok((stream, _)) = listener.accept().await else {
                    break;
                };
                let cmds = Arc::clone(&imap_cmds_srv);
                tokio::spawn(async move {
                    let (r, mut w) = stream.into_split();
                    let mut br = BufReader::new(r);
                    let _ = w.write_all(b"* OK Mock IMAP v1.4 Ready\r\n").await;
                    let mut line = String::new();
                    loop {
                        line.clear();
                        if br.read_line(&mut line).await.unwrap_or(0) == 0 {
                            break;
                        }
                        let trimmed = line.trim();
                        if trimmed.is_empty() {
                            continue;
                        }
                        cmds.lock().unwrap().push(trimmed.to_string());
                        let mut parts = trimmed.splitn(2, ' ');
                        let tag = parts.next().unwrap_or("A0");
                        let upper = parts.next().unwrap_or("").to_ascii_uppercase();
                        if upper.starts_with("CAPABILITY") {
                            let _ = w.write_all(format!("* CAPABILITY IMAP4rev1 IDLE UIDPLUS\r\n{tag} OK\r\n").as_bytes()).await;
                        } else if upper.starts_with("LIST") {
                            let _ = w.write_all(format!("* LIST (\\HasNoChildren) \"/\" \"INBOX\"\r\n{tag} OK\r\n").as_bytes()).await;
                        } else if upper.starts_with("SELECT") {
                            let _ = w.write_all(format!("* 3 EXISTS\r\n* OK [UIDVALIDITY 7] valid\r\n{tag} OK\r\n").as_bytes()).await;
                        } else if upper.starts_with("UID SEARCH") {
                            let _ = w.write_all(format!("* SEARCH 1 2 3\r\n{tag} OK\r\n").as_bytes()).await;
                        } else if upper.starts_with("UID FETCH") {
                            let uid_token = upper
                                .strip_prefix("UID FETCH ")
                                .and_then(|r| r.split_whitespace().next())
                                .unwrap_or("3");
                            for part in uid_token.split(',') {
                                let uid: u32 = part.parse().unwrap_or(3);
                                let raw = format!("From: sender@example.com\r\nSubject: Msg UID {uid}\r\n\r\nBody {uid}\r\n");
                                let hdr = format!("* {uid} FETCH (UID {uid} FLAGS () INTERNALDATE \"05-Dec-2026 10:00:00 +0800\" BODY[] {{{}}}\r\n", raw.len());
                                let _ = w.write_all(hdr.as_bytes()).await;
                                let _ = w.write_all(raw.as_bytes()).await;
                                let _ = w.write_all(b")\r\n").await;
                            }
                            let _ = w.write_all(format!("{tag} OK\r\n").as_bytes()).await;
                        } else if upper.starts_with("LOGOUT") {
                            let _ = w.write_all(format!("* BYE\r\n{tag} OK\r\n").as_bytes()).await;
                            break;
                        } else {
                            let _ = w.write_all(format!("{tag} OK\r\n").as_bytes()).await;
                        }
                    }
                });
            }
        });
        port
    });

    // 2. Local Mock Gmail HTTP + /oauth/token refresh server
    let refresh_hits = Arc::new(Mutex::new(0u32));
    let refresh_hits_srv = Arc::clone(&refresh_hits);
    let gmail_base = rt.block_on(async move {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        tokio::spawn(async move {
            loop {
                let Ok((mut stream, _)) = listener.accept().await else {
                    break;
                };
                let hits = Arc::clone(&refresh_hits_srv);
                tokio::spawn(async move {
                    let mut buf = [0u8; 4096];
                    let n = tokio::io::AsyncReadExt::read(&mut stream, &mut buf).await.unwrap_or(0);
                    let req = String::from_utf8_lossy(&buf[..n]);
                    let first = req.lines().next().unwrap_or("");
                    let body = if first.contains("/oauth/token") {
                        *hits.lock().unwrap() += 1;
                        serde_json::json!({
                            "access_token": "fresh-tok-999",
                            "refresh_token": "fresh-ref-999",
                            "expires_in": 3600,
                            "token_type": "Bearer"
                        }).to_string()
                    } else if first.contains("/profile") {
                        serde_json::json!({ "emailAddress": "oauth@gmail.com", "historyId": "200" }).to_string()
                    } else if first.contains("/labels") {
                        serde_json::json!({ "labels": [{ "id": "INBOX", "name": "INBOX" }] }).to_string()
                    } else {
                        serde_json::json!({ "messages": [] }).to_string()
                    };
                    let resp = format!("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}", body.len(), body);
                    let _ = stream.write_all(resp.as_bytes()).await;
                });
            }
        });
        format!("http://127.0.0.1:{port}")
    });

    let tmp = TempDir::new().unwrap();
    let guard = create_handle(tmp.path());
    let now = Utc::now();

    // Upsert IMAP account & run initial sync (batch_limit=25 picks UID 3? Let's test backfillHistory from before_uid=3!)
    let imap_acc = AccountConfig {
        id: "acc-imap-v14".into(),
        email: "user@qq.com".into(),
        display_name: Some("QQ".into()),
        provider: ProviderKind::QQ,
        auth_kind: AuthKind::AppPassword,
        imap: Some(aethermail_types::ServerEndpoint {
            host: "127.0.0.1".into(),
            port: imap_port,
            tls: aethermail_types::TlsMode::Plaintext,
        }),
        smtp: None,
        oauth_client_id: None,
        api_base_url: None,
        sync_enabled: true,
        created_at: now,
        updated_at: now,
    };
    let imap_creds = CredentialPayload::Password {
        username: "user@qq.com".into(),
        secret: "auth".into(),
    };
    let r1: RpcResponse<AccountConfig> = invoke_json(guard.0, "up-imap", RpcCommand::UpsertAccount { account: imap_acc });
    assert!(r1.ok);

    // Backfill before_uid=3 with batch_limit=1 -> fetches UID 2 and reports oldest_uid=2, has_more=true
    let bf1: RpcResponse<aethermail_types::BackfillHistoryResult> = invoke_json(
        guard.0,
        "bf-1",
        RpcCommand::BackfillHistory {
            account_id: "acc-imap-v14".into(),
            credentials: imap_creds.clone(),
            before_uid: Some(3),
            page_token: None,
            batch_limit: 1,
            history_days: None,
        },
    );
    let bf1_res = bf1.result.expect("backfill result");
    assert_eq!(bf1_res.fetched_count, 1);
    assert_eq!(bf1_res.oldest_uid, Some(2));
    assert!(bf1_res.has_more);

    // Mutate UID 2 locally (credentials cached from backfill -> background auto-flush + serialized FlushPendingMutations)
    let mut_resp: RpcResponse<bool> = invoke_json(
        guard.0,
        "mut-1",
        RpcCommand::MutateMessages {
            message_ids: vec!["acc-imap-v14::2".into()],
            mutation: MessageMutation::MarkRead(true),
        },
    );
    assert!(mut_resp.ok);

    let flush_resp: RpcResponse<aethermail_types::FlushMutationsResult> = invoke_json(
        guard.0,
        "flush-1",
        RpcCommand::FlushPendingMutations {
            account_id: "acc-imap-v14".into(),
            credentials: imap_creds.clone(),
        },
    );
    let flush_res = flush_resp.result.expect("flush result");
    assert_eq!(flush_res.remaining, 0);
    assert!(flush_res.flushed <= 1);
    assert!(imap_commands.lock().unwrap().iter().any(|c| c.contains("UID STORE 2 +FLAGS.SILENT (\\Seen)")));

    // Upsert Gmail account with expired OAuth2 token -> SyncAccount triggers auto refresh + CoreEvent::OAuthTokensRefreshed
    let gmail_acc = AccountConfig {
        id: "acc-gmail-refresh".into(),
        email: "oauth@gmail.com".into(),
        display_name: Some("Gmail".into()),
        provider: ProviderKind::Gmail,
        auth_kind: AuthKind::OAuth2Pkce,
        imap: None,
        smtp: None,
        oauth_client_id: Some("cid-refresh".into()),
        api_base_url: Some(gmail_base),
        sync_enabled: true,
        created_at: now,
        updated_at: now,
    };
    let _: RpcResponse<AccountConfig> = invoke_json(guard.0, "up-gmail", RpcCommand::UpsertAccount { account: gmail_acc });
    let expired_creds = CredentialPayload::OAuth2 {
        access_token: "stale-tok".into(),
        refresh_token: Some("old-ref".into()),
        expires_at: Some(now - chrono::Duration::minutes(5)),
        scope: Some("mail".into()),
    };
    let g_sync: RpcResponse<bool> = invoke_json(
        guard.0,
        "sync-gmail-refresh",
        RpcCommand::SyncAccount {
            account_id: "acc-gmail-refresh".into(),
            credentials: expired_creds,
            full_sync: false,
        },
    );
    assert!(g_sync.ok);
    assert_eq!(*refresh_hits.lock().unwrap(), 1);
    let events = poll_events(guard.0, 64);
    assert!(events.iter().any(|e| matches!(
        e,
        CoreEvent::OAuthTokensRefreshed { account_id, access_token, .. }
        if account_id == "acc-gmail-refresh" && access_token == "fresh-tok-999"
    )));

    // Drop first runtime (releasing Tantivy lock) then verify deterministic offline queue flush on fresh handle
    drop(guard);
    let guard_offline = create_handle(tmp.path());
    let mut_star: RpcResponse<bool> = invoke_json(
        guard_offline.0,
        "mut-star",
        RpcCommand::MutateMessages {
            message_ids: vec!["acc-imap-v14::2".into()],
            mutation: MessageMutation::MarkStarred(true),
        },
    );
    assert!(mut_star.ok);
    let flush_offline: RpcResponse<aethermail_types::FlushMutationsResult> = invoke_json(
        guard_offline.0,
        "flush-offline",
        RpcCommand::FlushPendingMutations {
            account_id: "acc-imap-v14".into(),
            credentials: imap_creds,
        },
    );
    let flush_off_res = flush_offline.result.expect("offline flush result");
    assert_eq!(flush_off_res.flushed, 1);
    assert_eq!(flush_off_res.remaining, 0);
    assert!(imap_commands.lock().unwrap().iter().any(|c| c.contains("UID STORE 2 +FLAGS.SILENT (\\Flagged)")));
}

#[test]
fn ffi05_cross_folder_imap_isolation_resync_blob_invariance_auth_pause_and_rule_category() {
    use std::sync::Mutex;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let rt = tokio::runtime::Runtime::new().unwrap();
    let reject_auth = Arc::new(Mutex::new(false));
    let reject_srv = Arc::clone(&reject_auth);

    // Mock IMAP with UID 1 in BOTH INBOX and Sent Messages
    let imap_port = rt.block_on(async move {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        tokio::spawn(async move {
            loop {
                let Ok((stream, _)) = listener.accept().await else { break };
                let rej = Arc::clone(&reject_srv);
                tokio::spawn(async move {
                    let (r, mut w) = stream.into_split();
                    let mut br = BufReader::new(r);
                    let _ = w.write_all(b"* OK Ready\r\n").await;
                    let mut current_box = String::from("INBOX");
                    let mut line = String::new();
                    loop {
                        line.clear();
                        if br.read_line(&mut line).await.unwrap_or(0) == 0 { break; }
                        let trimmed = line.trim();
                        let mut parts = trimmed.splitn(2, ' ');
                        let tag = parts.next().unwrap_or("A0");
                        let upper = parts.next().unwrap_or("").to_ascii_uppercase();
                        if upper.starts_with("CAPABILITY") {
                            let _ = w.write_all(format!("* CAPABILITY IMAP4rev1 UIDPLUS\r\n{tag} OK\r\n").as_bytes()).await;
                        } else if upper.starts_with("LOGIN") {
                            if *rej.lock().unwrap() {
                                let _ = w.write_all(format!("{tag} NO [AUTHENTICATIONFAILED] Bad creds\r\n").as_bytes()).await;
                            } else {
                                let _ = w.write_all(format!("{tag} OK LOGIN\r\n").as_bytes()).await;
                            }
                        } else if upper.starts_with("LIST") {
                            let _ = w.write_all(
                                format!(
                                    "* LIST (\\HasNoChildren) \"/\" \"INBOX\"\r\n\
                                     * LIST (\\HasNoChildren \\Sent) \"/\" \"Sent Messages\"\r\n\
                                     {tag} OK\r\n"
                                )
                                .as_bytes(),
                            )
                            .await;
                        } else if upper.starts_with("SELECT") {
                            if upper.contains("SENT") {
                                current_box = "SENT".to_string();
                            } else {
                                current_box = "INBOX".to_string();
                            }
                            let _ = w.write_all(format!("* 1 EXISTS\r\n* OK [UIDVALIDITY 10] ok\r\n{tag} OK\r\n").as_bytes()).await;
                        } else if upper.starts_with("UID SEARCH") {
                            if upper.contains("UID ") && upper.contains("2:*") {
                                let _ = w.write_all(format!("* SEARCH\r\n{tag} OK\r\n").as_bytes()).await;
                            } else {
                                let _ = w.write_all(format!("* SEARCH 1\r\n{tag} OK\r\n").as_bytes()).await;
                            }
                        } else if upper.starts_with("UID FETCH") {
                            let subj = if current_box == "SENT" { "Sent UID 1" } else { "Inbox UID 1" };
                            let raw = format!("From: a@example.com\r\nSubject: {subj}\r\n\r\nHello {subj}\r\n");
                            let hdr = format!("* 1 FETCH (UID 1 FLAGS () BODY[] {{{}}}\r\n", raw.len());
                            let _ = w.write_all(hdr.as_bytes()).await;
                            let _ = w.write_all(raw.as_bytes()).await;
                            let _ = w.write_all(format!(")\r\n{tag} OK\r\n").as_bytes()).await;
                        } else if upper.starts_with("LOGOUT") {
                            let _ = w.write_all(format!("{tag} OK\r\n").as_bytes()).await;
                            break;
                        } else {
                            let _ = w.write_all(format!("{tag} OK\r\n").as_bytes()).await;
                        }
                    }
                });
            }
        });
        port
    });

    let tmp = TempDir::new().unwrap();
    let guard = create_handle(tmp.path());
    let now = Utc::now();

    // Verify malformed RpcRequest preserves caller "id"
    let bad_req = CString::new(r#"{"id":"keep-my-id","method":"unknown_method"}"#).unwrap();
    let bad_ptr = unsafe { aether_invoke(guard.0, bad_req.as_ptr()) };
    let bad_str = unsafe { CStr::from_ptr(bad_ptr) }.to_string_lossy().into_owned();
    unsafe { aether_free_string(bad_ptr) };
    let bad_resp: RpcResponse<serde_json::Value> = serde_json::from_str(&bad_str).unwrap();
    assert_eq!(bad_resp.id, "keep-my-id");

    let acc = AccountConfig {
        id: "acc-iso".into(),
        email: "u@qq.com".into(),
        display_name: None,
        provider: ProviderKind::QQ,
        auth_kind: AuthKind::AppPassword,
        imap: Some(aethermail_types::ServerEndpoint {
            host: "127.0.0.1".into(),
            port: imap_port,
            tls: aethermail_types::TlsMode::Plaintext,
        }),
        smtp: None,
        oauth_client_id: None,
        api_base_url: None,
        sync_enabled: true,
        created_at: now,
        updated_at: now,
    };
    let creds = CredentialPayload::Password { username: "u@qq.com".into(), secret: "ok".into() };
    let _: RpcResponse<AccountConfig> = invoke_json(guard.0, "up", RpcCommand::UpsertAccount { account: acc });

    // 1. Sync twice with full_sync=true -> both INBOX UID 1 and Sent UID 1 exist (no collision),
    // and logical_blob_bytes does NOT double on second full sync!
    let s1: RpcResponse<bool> = invoke_json(guard.0, "s1", RpcCommand::SyncAccount { account_id: "acc-iso".into(), credentials: creds.clone(), full_sync: true });
    assert!(s1.ok);
    let stats1: RpcResponse<StorageStats> = invoke_json(guard.0, "st1", RpcCommand::GetStorageStats);
    let logical_1 = stats1.result.unwrap().logical_blob_bytes;

    let s2: RpcResponse<bool> = invoke_json(guard.0, "s2", RpcCommand::SyncAccount { account_id: "acc-iso".into(), credentials: creds.clone(), full_sync: true });
    assert!(s2.ok);
    let stats2: RpcResponse<StorageStats> = invoke_json(guard.0, "st2", RpcCommand::GetStorageStats);
    assert_eq!(stats2.result.unwrap().logical_blob_bytes, logical_1, "re-sync must not inflate blob ref_count");

    let all_page: RpcResponse<MessagePage> = invoke_json(guard.0, "list-all", RpcCommand::ListMessages { query: ListMessagesQuery { account_id: Some("acc-iso".into()), limit: 20, ..Default::default() } });
    let items = all_page.result.unwrap().items;
    assert_eq!(items.len(), 2, "INBOX UID 1 and Sent UID 1 must both survive");

    // 2. Rule backfill with SetCategory updates SQLite + Tantivy
    let cat_rule = RuleDefinition {
        id: "r-cat".into(),
        name: "Mark Newsletter".into(),
        enabled: true,
        priority: 1,
        account_id: Some("acc-iso".into()),
        stop_processing: false,
        condition: RuleConditionGroup {
            op: LogicalOp::And,
            predicates: vec![RulePredicate {
                field: RuleField::Subject,
                operator: RuleOperator::Contains,
                value: "Inbox UID 1".into(),
                case_sensitive: false,
            }],
            groups: vec![],
        },
        actions: vec![RuleAction::SetCategory { category: aethermail_types::MessageCategory::Newsletter }],
        created_at: now,
        updated_at: now,
    };
    let _: RpcResponse<RuleDefinition> = invoke_json(guard.0, "ur", RpcCommand::UpsertRule { rule: cat_rule });
    let bf: RpcResponse<BackfillResult> = invoke_json(guard.0, "bf", RpcCommand::RunRuleBackfill {
        request: BackfillRequest { rule_id: "r-cat".into(), account_id: Some("acc-iso".into()), batch_size: 10, dry_run: false },
    });
    assert_eq!(bf.result.unwrap().modified_count, 1);

    let srch: RpcResponse<SearchResponse> = invoke_json(guard.0, "sr", RpcCommand::SearchMessages {
        request: SearchRequest { query: "type:newsletter".into(), account_id: Some("acc-iso".into()), limit: 10, offset: 0, highlight: false },
    });
    assert_eq!(srch.result.unwrap().total_hits, 1);

    // 3. Offline/Auth failure must NOT drop pending_mutations even after 6 failed flushes
    *reject_auth.lock().unwrap() = true;
    let inbox_id = items.iter().find(|m| m.subject == "Inbox UID 1").unwrap().id.clone();
    let _: RpcResponse<bool> = invoke_json(guard.0, "m-auth", RpcCommand::MutateMessages {
        message_ids: vec![inbox_id],
        mutation: MessageMutation::MarkRead(true),
    });
    for i in 0..6 {
        let fl: RpcResponse<aethermail_types::FlushMutationsResult> = invoke_json(guard.0, &format!("fl-{i}"), RpcCommand::FlushPendingMutations {
            account_id: "acc-iso".into(),
            credentials: creds.clone(),
        });
        assert_eq!(fl.result.unwrap().remaining, 1, "Auth failure must keep pending mutation queued");
    }

    // 4. DeleteAccount must clean up all blobs completely
    let del: RpcResponse<bool> = invoke_json(guard.0, "del-acc", RpcCommand::DeleteAccount { account_id: "acc-iso".into() });
    assert!(del.ok);
    let stats_end: RpcResponse<StorageStats> = invoke_json(guard.0, "st-end", RpcCommand::GetStorageStats);
    assert_eq!(stats_end.result.unwrap().unique_blob_count, 0);
}
