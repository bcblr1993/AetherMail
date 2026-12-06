use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

use aethermail_search::MailSearchIndex;
use aethermail_types::{
    AttachmentMeta, EmailAddress, MessageCategory, MessageDetail, MessageSummary, QueryNode,
    SearchEngine, SearchFilter, SearchRequest,
};
use chrono::{DateTime, Duration, TimeZone, Utc};

static NEXT_ID: AtomicU64 = AtomicU64::new(1);

struct TestDir {
    path: PathBuf,
}

impl TestDir {
    fn new(prefix: &str) -> Self {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_nanos();
        let seq = NEXT_ID.fetch_add(1, Ordering::Relaxed);
        let path = std::env::temp_dir().join(format!("{prefix}-{}-{nanos}-{seq}", std::process::id()));
        std::fs::create_dir_all(&path).expect("create search test dir");
        Self { path }
    }

    fn path(&self) -> &Path {
        &self.path
    }
}

impl Drop for TestDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.path);
    }
}

#[allow(clippy::too_many_arguments)]
fn make_msg(
    id: &str,
    account_id: &str,
    from_name: Option<&str>,
    from_addr: &str,
    to_addr: &str,
    subject: &str,
    body: &str,
    received_at: DateTime<Utc>,
    category: MessageCategory,
    is_read: bool,
    has_attachments: bool,
) -> MessageDetail {
    MessageDetail {
        summary: MessageSummary {
            id: id.to_string(),
            account_id: account_id.to_string(),
            folder_id: format!("{account_id}-inbox"),
            thread_id: Some(format!("thread-{id}")),
            remote_id: format!("remote-{id}"),
            uid: Some(1),
            message_id_header: Some(format!("<{id}@aethermail.test>")),
            subject: subject.to_string(),
            from: EmailAddress {
                name: from_name.map(str::to_string),
                address: from_addr.to_string(),
            },
            to: vec![EmailAddress {
                name: Some("Me".to_string()),
                address: to_addr.to_string(),
            }],
            snippet: body.chars().take(120).collect(),
            received_at,
            sent_at: Some(received_at),
            is_read,
            is_starred: false,
            has_attachments,
            category,
            labels: vec![],
            tracking_pixels_stripped: 0,
        },
        cc: vec![],
        bcc: vec![],
        reply_to: vec![],
        text_body: Some(body.to_string()),
        html_body: None,
        sanitized_html_body: None,
        raw_blake3_hash: format!("blake3-{id}"),
        attachments: if has_attachments {
            vec![AttachmentMeta {
                id: format!("att-{id}"),
                message_id: id.to_string(),
                filename: "statement.pdf".to_string(),
                content_type: "application/pdf".to_string(),
                size_bytes: 1024,
                content_id: None,
                is_inline: false,
                blake3_hash: format!("att-hash-{id}"),
            }]
        } else {
            vec![]
        },
        extraction: None,
        headers: vec![],
    }
}

fn search_simple(index: &MailSearchIndex, query: &str) -> Vec<String> {
    let resp = index
        .search(&SearchRequest {
            query: query.to_string(),
            account_id: None,
            limit: 50,
            offset: 0,
            highlight: true,
        })
        .expect("search execution");
    resp.hits.into_iter().map(|h| h.message.id).collect()
}

#[test]
fn sr01_cn_en_mixed_tokenization() {
    let dir = TestDir::new("sr01-tokenization");
    let index = MailSearchIndex::open(dir.path()).expect("open search index");
    let now = Utc::now();

    let msgs = vec![
        make_msg(
            "m-cmb",
            "acc-qq",
            Some("招商银行信用卡中心"),
            "billing-noreply@cmbchina.com",
            "user@qq.com",
            "您的招商银行电子账单已出",
            "尊敬的持卡人，您的招商银行11月电子账单已生成，本期应还 ¥3,482.50，订单号 ORD-2026-998811。",
            now,
            MessageCategory::Bill,
            false,
            true,
        ),
        make_msg(
            "m-github",
            "acc-gmail",
            Some("GitHub"),
            "noreply@github.com",
            "dev@gmail.com",
            "GitHub 登录验证码",
            "Your GitHub security verification code is 849201. 验证码 849201 10分钟内有效。",
            now - Duration::minutes(10),
            MessageCategory::Otp,
            false,
            false,
        ),
        make_msg(
            "m-sf",
            "acc-qq",
            Some("顺丰速运"),
            "notice@sf-express.com",
            "user@qq.com",
            "顺丰速运运单 SF1429883102918 已揽收",
            "您的快件 SF1429883102918 已由深圳转运中心发出，请注意查收。",
            now - Duration::minutes(20),
            MessageCategory::Logistics,
            true,
            false,
        ),
        make_msg(
            "m-noise",
            "acc-gmail",
            Some("Newsletter"),
            "news@example.com",
            "dev@gmail.com",
            "Weekly Rust Digest",
            "New Tantivy release notes and compiler improvements.",
            now - Duration::minutes(30),
            MessageCategory::Newsletter,
            true,
            false,
        ),
    ];

    index.index_batch(&msgs).expect("index batch");
    index.commit().expect("commit");

    assert_eq!(search_simple(&index, "招商银行电子账单"), vec!["m-cmb"]);
    assert_eq!(search_simple(&index, "招商银行"), vec!["m-cmb"]);
    assert_eq!(search_simple(&index, "GitHub 登录验证码"), vec!["m-github"]);
    assert_eq!(search_simple(&index, "SF1429883102918"), vec!["m-sf"]);
    assert_eq!(search_simple(&index, "ORD-2026-998811"), vec!["m-cmb"]);
    assert_eq!(
        search_simple(&index, "billing-noreply@cmbchina.com"),
        vec!["m-cmb"]
    );
    assert_eq!(search_simple(&index, "顺丰速运"), vec!["m-sf"]);
}

#[test]
fn sr02_parse_query_ast_and_all_filters() {
    let dir = TestDir::new("sr02-parse");
    let index = MailSearchIndex::open(dir.path()).expect("open search index");

    let parsed = index
        .parse_query(
            r#"from:alice@example.com to:bob@company.com subject:invoice has:attachment after:2026-11-01 before:2026-12-31 type:bill account:acc-1 unread:true "exact match" -from:spam@example.com"#,
        )
        .expect("parse_query");

    assert!(parsed.root.is_some(), "expected non-empty AST root");
    assert!(parsed.filters.contains(&SearchFilter::From("alice@example.com".to_string())));
    assert!(parsed.filters.contains(&SearchFilter::To("bob@company.com".to_string())));
    assert!(parsed.filters.contains(&SearchFilter::Subject("invoice".to_string())));
    assert!(parsed.filters.contains(&SearchFilter::HasAttachment(true)));
    assert!(parsed.filters.contains(&SearchFilter::MessageType(MessageCategory::Bill)));
    assert!(parsed.filters.contains(&SearchFilter::Account("acc-1".to_string())));
    assert!(parsed.filters.contains(&SearchFilter::Unread(true)));
    assert!(parsed.filters.iter().any(|f| matches!(f, SearchFilter::After(_))));
    assert!(parsed.filters.iter().any(|f| matches!(f, SearchFilter::Before(_))));
    assert!(
        parsed.free_text.iter().any(|t| t == "exact match"),
        "expected quoted phrase in free_text, got {:?}",
        parsed.free_text
    );

    let or_parsed = index
        .parse_query("type:otp OR type:logistics")
        .expect("parse OR query");
    assert!(
        matches!(or_parsed.root, Some(QueryNode::Or(_))),
        "expected OR AST node, got {:?}",
        or_parsed.root
    );
}

#[test]
fn sr02_execute_structured_filters_and_boolean_queries() {
    let dir = TestDir::new("sr02-exec");
    let index = MailSearchIndex::open(dir.path()).expect("open search index");

    let t_nov15 = Utc.with_ymd_and_hms(2026, 11, 15, 10, 0, 0).unwrap();
    let t_dec02 = Utc.with_ymd_and_hms(2026, 12, 2, 10, 0, 0).unwrap();
    let t_dec04 = Utc.with_ymd_and_hms(2026, 12, 4, 10, 0, 0).unwrap();

    let corpus = vec![
        make_msg(
            "f-otp-unread",
            "acc-gmail",
            Some("GitHub"),
            "security@github.com",
            "dev@gmail.com",
            "GitHub verification code",
            "Your exact security code is 123456.",
            t_dec04,
            MessageCategory::Otp,
            false,
            false,
        ),
        make_msg(
            "f-bill-att",
            "acc-qq",
            Some("AWS Billing"),
            "billing@aws.amazon.com",
            "finance@qq.com",
            "AWS Monthly Invoice November",
            "Total due $142.80 USD for account usage.",
            t_dec02,
            MessageCategory::Bill,
            true,
            true,
        ),
        make_msg(
            "f-log-qq",
            "acc-qq",
            Some("顺丰速运"),
            "service@sf-express.com",
            "finance@qq.com",
            "快件已发出",
            "顺丰单号 SF1429883102918 正在派送中。",
            t_nov15,
            MessageCategory::Logistics,
            false,
            false,
        ),
        make_msg(
            "f-spam-bill",
            "acc-qq",
            Some("Fake Promo"),
            "spam@example.com",
            "finance@qq.com",
            "Invoice discount promo",
            "Claim your fake invoice discount today.",
            t_dec02,
            MessageCategory::Bill,
            false,
            false,
        ),
    ];
    index.index_batch(&corpus).expect("index corpus");
    index.commit().expect("commit");

    assert_eq!(search_simple(&index, "from:github.com"), vec!["f-otp-unread"]);
    assert_eq!(search_simple(&index, "to:dev@gmail.com"), vec!["f-otp-unread"]);
    assert_eq!(search_simple(&index, "subject:Invoice account:acc-qq -from:spam@example.com"), vec!["f-bill-att"]);
    assert_eq!(search_simple(&index, "has:attachment"), vec!["f-bill-att"]);
    assert_eq!(search_simple(&index, "type:otp unread:true"), vec!["f-otp-unread"]);
    assert_eq!(search_simple(&index, "type:logistics"), vec!["f-log-qq"]);
    assert_eq!(search_simple(&index, "after:2026-12-03"), vec!["f-otp-unread"]);
    assert_eq!(search_simple(&index, "before:2026-11-20"), vec!["f-log-qq"]);
    assert_eq!(search_simple(&index, r#""exact security code""#), vec!["f-otp-unread"]);

    let or_hits = search_simple(&index, "type:otp OR type:logistics");
    assert_eq!(or_hits.len(), 2);
    assert!(or_hits.contains(&"f-otp-unread".to_string()));
    assert!(or_hits.contains(&"f-log-qq".to_string()));

    // Request-level account_id scoping + pagination
    let scoped = index
        .search(&SearchRequest {
            query: "type:bill".to_string(),
            account_id: Some("acc-qq".to_string()),
            limit: 1,
            offset: 0,
            highlight: false,
        })
        .expect("scoped bill search");
    assert_eq!(scoped.total_hits, 2);
    assert_eq!(scoped.hits.len(), 1);
}

#[test]
fn sr03_snippet_highlighting_cn_en_utf8_safety() {
    let dir = TestDir::new("sr03-highlight");
    let index = MailSearchIndex::open(dir.path()).expect("open search index");
    let now = Utc::now();

    let msg = make_msg(
        "hl-1",
        "acc-qq",
        Some("招商银行"),
        "bill@cmbchina.com",
        "me@qq.com",
        "💳 招商银行电子账单通知",
        "您好，您的招商银行信用卡电子账单已经生成，请核对消费明细与还款日期。",
        now,
        MessageCategory::Bill,
        false,
        false,
    );
    index.index_message(&msg).expect("index msg");
    index.commit().expect("commit");

    let resp = index
        .search(&SearchRequest {
            query: "招商银行 电子账单".to_string(),
            account_id: None,
            limit: 10,
            offset: 0,
            highlight: true,
        })
        .expect("highlighted search");
    assert_eq!(resp.hits.len(), 1);
    let hit = &resp.hits[0];
    let subj_hl = hit
        .highlighted_subject
        .as_deref()
        .expect("highlighted_subject should be present when highlight=true");
    assert!(
        subj_hl.contains("<mark>") && subj_hl.contains("</mark>"),
        "expected <mark> tags in highlighted_subject: {subj_hl}"
    );
    assert!(
        hit.highlighted_snippet.contains("<mark>") && hit.highlighted_snippet.contains("</mark>"),
        "expected <mark> tags in highlighted_snippet: {}",
        hit.highlighted_snippet
    );
    assert!(!hit.matched_fields.is_empty());

    let no_hl = index
        .search(&SearchRequest {
            query: "招商银行".to_string(),
            account_id: None,
            limit: 10,
            offset: 0,
            highlight: false,
        })
        .expect("unhighlighted search");
    assert_eq!(no_hl.hits.len(), 1);
    assert!(!no_hl.hits[0].highlighted_snippet.contains("<mark>"));
}

#[test]
fn sr03_field_weighting_subject_gt_sender_gt_body() {
    let dir = TestDir::new("sr03-weights");
    let index = MailSearchIndex::open(dir.path()).expect("open search index");
    let now = Utc::now();

    let m_body = make_msg(
        "w-body",
        "acc-1",
        Some("Regular Sender"),
        "normal@example.com",
        "me@example.com",
        "Monthly Status Report",
        "Please review reference AetherWeightToken attached below for details.",
        now,
        MessageCategory::Normal,
        true,
        false,
    );
    let m_sender = make_msg(
        "w-sender",
        "acc-1",
        Some("AetherWeightToken Team"),
        "team@aetherweighttoken.example.com",
        "me@example.com",
        "Monthly Status Report",
        "Please review the regular monthly details attached below.",
        now,
        MessageCategory::Normal,
        true,
        false,
    );
    let m_subject = make_msg(
        "w-subject",
        "acc-1",
        Some("Regular Sender"),
        "normal@example.com",
        "me@example.com",
        "AetherWeightToken Monthly Report",
        "Please review the regular monthly details attached below.",
        now,
        MessageCategory::Normal,
        true,
        false,
    );

    index
        .index_batch(&[m_body, m_sender, m_subject])
        .expect("index weight messages");
    index.commit().expect("commit");

    let resp = index
        .search(&SearchRequest {
            query: "AetherWeightToken".to_string(),
            account_id: None,
            limit: 10,
            offset: 0,
            highlight: false,
        })
        .expect("weighted search");
    let ranked_ids: Vec<_> = resp.hits.iter().map(|h| h.message.id.as_str()).collect();
    assert_eq!(ranked_ids, vec!["w-subject", "w-sender", "w-body"]);
    assert!(resp.hits[0].score > resp.hits[1].score);
    assert!(resp.hits[1].score > resp.hits[2].score);
}

#[test]
fn sr04_incremental_add_update_delete_rebuild() {
    let dir = TestDir::new("sr04-incremental");
    let index = MailSearchIndex::open(dir.path()).expect("open search index");
    let now = Utc::now();

    let m1 = make_msg(
        "inc-1",
        "acc-1",
        Some("Alice"),
        "alice@example.com",
        "me@example.com",
        "Initial AlphaSubject",
        "First version body content.",
        now,
        MessageCategory::Normal,
        false,
        false,
    );
    let m2 = make_msg(
        "inc-2",
        "acc-1",
        Some("Bob"),
        "bob@example.com",
        "me@example.com",
        "Second BetaSubject",
        "Second message body content.",
        now,
        MessageCategory::Normal,
        true,
        false,
    );

    index.index_message(&m1).expect("index m1");
    index.index_message(&m2).expect("index m2");
    index.commit().expect("commit initial");
    assert_eq!(index.doc_count().expect("doc_count"), 2);
    assert_eq!(search_simple(&index, "AlphaSubject"), vec!["inc-1"]);

    // Update inc-1: old term must disappear, new term must match, no duplicate doc
    let mut m1_updated = m1.clone();
    m1_updated.summary.subject = "Updated GammaSubject".to_string();
    m1_updated.summary.is_read = true;
    index.index_message(&m1_updated).expect("update m1");
    index.commit().expect("commit update");
    assert_eq!(index.doc_count().expect("doc_count after update"), 2);
    assert!(search_simple(&index, "AlphaSubject").is_empty());
    assert_eq!(search_simple(&index, "GammaSubject"), vec!["inc-1"]);

    // Delete inc-2
    index.delete_message("inc-2").expect("delete inc-2");
    index.commit().expect("commit delete");
    assert_eq!(index.doc_count().expect("doc_count after delete"), 1);
    assert!(search_simple(&index, "BetaSubject").is_empty());

    // Clear and rebuild
    index.clear().expect("clear");
    assert_eq!(index.doc_count().expect("doc_count after clear"), 0);

    let rebuilt = index
        .rebuild_from_messages(&[m1_updated, m2])
        .expect("rebuild");
    assert_eq!(rebuilt, 2);
    assert_eq!(index.doc_count().expect("doc_count after rebuild"), 2);
    assert_eq!(search_simple(&index, "GammaSubject"), vec!["inc-1"]);
    assert_eq!(search_simple(&index, "BetaSubject"), vec!["inc-2"]);
}

#[test]
fn sr05_html_only_body_and_attachment_filenames_are_searchable() {
    let dir = TestDir::new("sr05-html-att");
    let index = MailSearchIndex::open(dir.path()).expect("open search index");
    let now = Utc::now();

    let mut html_only = make_msg(
        "html-only-1",
        "acc-qq",
        Some("京东商城"),
        "order@jd.com",
        "user@qq.com",
        "订单发货通知",
        "",
        now,
        MessageCategory::Logistics,
        false,
        true,
    );
    html_only.text_body = None;
    html_only.summary.snippet = String::new();
    html_only.html_body = Some(
        "<html><head><style>.hiddenClass{color:red;}</style></head><body><p>您的机械键盘包裹已通过&nbsp;京东快递&nbsp;发出，单号 <b>JDVA99887766</b>。</p></body></html>"
            .to_string(),
    );
    html_only.attachments[0].filename = "京东电子发票_202612.pdf".to_string();

    index.index_message(&html_only).expect("index html-only message");
    index.commit().expect("commit");

    assert_eq!(search_simple(&index, "JDVA99887766"), vec!["html-only-1"]);
    assert_eq!(search_simple(&index, "机械键盘"), vec!["html-only-1"]);
    assert_eq!(search_simple(&index, "京东电子发票"), vec!["html-only-1"]);
    assert!(
        search_simple(&index, "hiddenClass").is_empty(),
        "CSS inside <style> tags must not pollute search index"
    );
}

#[test]
fn sr06_subdomain_from_search_and_is_unread_and_folder_name() {
    let dir = TestDir::new("sr06-subdomain-is-unread");
    let index = MailSearchIndex::open(dir.path()).expect("open search index");
    let now = Utc::now();

    let mut m_cmb = make_msg(
        "m-cmb-sub",
        "acc-qq",
        Some("招商银行信用卡"),
        "ccsvc@message.cmbchina.com",
        "user@qq.com",
        "招商银行电子账单",
        "账单明细",
        now,
        MessageCategory::Bill,
        false,
        false,
    );
    m_cmb.summary.folder_id = "acc-qq::INBOX".to_string();

    let mut m_sent = make_msg(
        "m-sent-read",
        "acc-qq",
        Some("Me"),
        "user@qq.com",
        "boss@company.com",
        "Weekly Report",
        "Submitted",
        now - Duration::minutes(5),
        MessageCategory::Normal,
        true,
        false,
    );
    m_sent.summary.folder_id = "acc-qq::Sent Messages".to_string();

    index.index_batch(&[m_cmb, m_sent]).expect("index batch");
    index.commit().expect("commit");

    assert_eq!(search_simple(&index, "from:cmbchina.com"), vec!["m-cmb-sub"]);
    assert_eq!(search_simple(&index, "from:message.cmbchina.com"), vec!["m-cmb-sub"]);
    assert_eq!(search_simple(&index, "is:unread"), vec!["m-cmb-sub"]);
    assert_eq!(search_simple(&index, "is:read"), vec!["m-sent-read"]);
    assert_eq!(search_simple(&index, "folder:inbox"), vec!["m-cmb-sub"]);
    assert_eq!(search_simple(&index, "folder:sent"), vec!["m-sent-read"]);
}
