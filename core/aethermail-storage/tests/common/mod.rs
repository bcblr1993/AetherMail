#![allow(dead_code)]

use std::path::{Path, PathBuf};

use aethermail_types::{
    AccountConfig, AttachmentMeta, AuthKind, BillExtraction, EmailAddress, ExtractionData,
    ExtractionKind, ExtractionResult, Folder, FolderRole, HeaderPair, LogisticsExtraction,
    LogicalOp, MessageCategory, MessageDetail, MessageSummary, OtpExtraction, ProviderKind,
    RuleAction, RuleConditionGroup, RuleDefinition, RuleField, RuleOperator, RulePredicate,
};
use chrono::{DateTime, Duration, Utc};
use uuid::Uuid;

pub struct TestDir {
    path: PathBuf,
}

impl TestDir {
    pub fn new(prefix: &str) -> Self {
        let path = std::env::temp_dir().join(format!("{prefix}-{}", Uuid::new_v4()));
        std::fs::create_dir_all(&path).expect("create test temp dir");
        Self { path }
    }

    pub fn path(&self) -> &Path {
        &self.path
    }
}

impl Drop for TestDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.path);
    }
}

pub fn make_account(id: &str, email: &str, provider: ProviderKind) -> AccountConfig {
    let now = Utc::now();
    AccountConfig {
        id: id.to_string(),
        email: email.to_string(),
        display_name: Some(format!("User {id}")),
        provider,
        auth_kind: AuthKind::OAuth2Pkce,
        imap: None,
        smtp: None,
        oauth_client_id: Some("client-123".to_string()),
        api_base_url: None,
        sync_enabled: true,
        created_at: now,
        updated_at: now,
    }
}

pub fn make_folder(id: &str, account_id: &str, name: &str, role: FolderRole) -> Folder {
    Folder {
        id: id.to_string(),
        account_id: account_id.to_string(),
        remote_id: format!("remote-{id}"),
        name: name.to_string(),
        role,
        unread_count: 0,
        total_count: 0,
        uid_validity: Some(1001),
        sync_cursor: None,
    }
}

pub fn make_message(
    id: &str,
    account_id: &str,
    folder_id: &str,
    received_at: DateTime<Utc>,
) -> MessageDetail {
    let raw_hash = blake3::hash(format!("raw-{id}").as_bytes())
        .to_hex()
        .to_string();
    MessageDetail {
        summary: MessageSummary {
            id: id.to_string(),
            account_id: account_id.to_string(),
            folder_id: folder_id.to_string(),
            thread_id: Some(format!("thread-{id}")),
            remote_id: format!("remote-{id}"),
            uid: Some(1),
            message_id_header: Some(format!("<{id}@aethermail.test>")),
            subject: format!("Subject {id}"),
            from: EmailAddress {
                name: Some("Sender".to_string()),
                address: "sender@example.com".to_string(),
            },
            to: vec![EmailAddress {
                name: Some("Recipient".to_string()),
                address: "me@example.com".to_string(),
            }],
            snippet: format!("Snippet for {id}"),
            received_at,
            sent_at: Some(received_at - Duration::seconds(5)),
            is_read: false,
            is_starred: false,
            has_attachments: false,
            category: MessageCategory::Normal,
            labels: vec![],
            tracking_pixels_stripped: 0,
        },
        cc: vec![],
        bcc: vec![],
        reply_to: vec![],
        text_body: Some(format!("Plain body for {id}")),
        html_body: Some(format!("<p>HTML body for {id}</p>")),
        sanitized_html_body: Some(format!("<p>HTML body for {id}</p>")),
        raw_blake3_hash: raw_hash,
        attachments: vec![],
        extraction: None,
        headers: vec![HeaderPair {
            name: "X-Test".to_string(),
            value: id.to_string(),
        }],
    }
}

pub fn make_attachment(
    id: &str,
    message_id: &str,
    filename: &str,
    payload: &[u8],
) -> AttachmentMeta {
    AttachmentMeta {
        id: id.to_string(),
        message_id: message_id.to_string(),
        filename: filename.to_string(),
        content_type: "application/pdf".to_string(),
        size_bytes: payload.len() as u64,
        content_id: None,
        is_inline: false,
        blake3_hash: blake3::hash(payload).to_hex().to_string(),
    }
}

pub fn make_otp_extraction(id: &str, message_id: &str, account_id: &str) -> ExtractionResult {
    ExtractionResult {
        id: id.to_string(),
        message_id: message_id.to_string(),
        account_id: account_id.to_string(),
        kind: ExtractionKind::Otp,
        data: ExtractionData::Otp(OtpExtraction {
            code: "482910".to_string(),
            service_name: Some("GitHub".to_string()),
            expires_in_seconds: Some(300),
            expires_at: Some(Utc::now() + Duration::minutes(5)),
            purpose: Some("login".to_string()),
            confidence: 0.98,
        }),
        extracted_at: Utc::now(),
    }
}

pub fn make_bill_extraction(id: &str, message_id: &str, account_id: &str) -> ExtractionResult {
    ExtractionResult {
        id: id.to_string(),
        message_id: message_id.to_string(),
        account_id: account_id.to_string(),
        kind: ExtractionKind::Bill,
        data: ExtractionData::Bill(BillExtraction {
            amount: "3482.50".to_string(),
            amount_minor_units: Some(348250),
            currency: "CNY".to_string(),
            merchant: Some("招商银行".to_string()),
            due_date: Some("2026-12-25".to_string()),
            billing_period: Some("2026-11".to_string()),
            invoice_number: Some("CMB-202611-001".to_string()),
            status: Some("unpaid".to_string()),
            confidence: 0.96,
        }),
        extracted_at: Utc::now(),
    }
}

pub fn make_logistics_extraction(
    id: &str,
    message_id: &str,
    account_id: &str,
) -> ExtractionResult {
    ExtractionResult {
        id: id.to_string(),
        message_id: message_id.to_string(),
        account_id: account_id.to_string(),
        kind: ExtractionKind::Logistics,
        data: ExtractionData::Logistics(LogisticsExtraction {
            tracking_number: "SF1429883102918".to_string(),
            carrier: Some("顺丰速运".to_string()),
            carrier_code: Some("SF".to_string()),
            status: Some("已揽收".to_string()),
            estimated_delivery: Some("2026-12-06".to_string()),
            origin: Some("深圳".to_string()),
            destination: Some("上海".to_string()),
            confidence: 0.95,
        }),
        extracted_at: Utc::now(),
    }
}

pub fn make_nested_rule(id: &str, account_id: Option<&str>) -> RuleDefinition {
    let now = Utc::now();
    RuleDefinition {
        id: id.to_string(),
        name: format!("Rule {id}"),
        enabled: true,
        priority: 10,
        account_id: account_id.map(str::to_string),
        stop_processing: true,
        condition: RuleConditionGroup {
            op: LogicalOp::And,
            predicates: vec![RulePredicate {
                field: RuleField::HasAttachment,
                operator: RuleOperator::IsTrue,
                value: String::new(),
                case_sensitive: false,
            }],
            groups: vec![RuleConditionGroup {
                op: LogicalOp::Or,
                predicates: vec![
                    RulePredicate {
                        field: RuleField::FromDomain,
                        operator: RuleOperator::Equals,
                        value: "cmbchina.com".to_string(),
                        case_sensitive: false,
                    },
                    RulePredicate {
                        field: RuleField::Subject,
                        operator: RuleOperator::Contains,
                        value: "电子账单".to_string(),
                        case_sensitive: false,
                    },
                ],
                groups: vec![],
            }],
        },
        actions: vec![
            RuleAction::SetCategory {
                category: MessageCategory::Bill,
            },
            RuleAction::AddLabel {
                label: "Finance".to_string(),
            },
            RuleAction::Star,
        ],
        created_at: now,
        updated_at: now,
    }
}
