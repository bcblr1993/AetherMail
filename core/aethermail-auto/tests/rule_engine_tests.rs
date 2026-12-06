use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::Instant;

use aethermail_auto::{DelayedArchiveQueue, MailAutoProcessor};
use aethermail_types::{
    AccountConfig, AttachmentMeta, AutoProcessor, BackfillRequest, CoreError, CoreEvent,
    CoreResult, EmailAddress, ExtractionKind, Folder, FolderRole, HeaderPair, ListMessagesQuery,
    LogicalOp, MailStorage, MessageCategory, MessageDetail, MessageMutation, MessagePage,
    MessageSummary, PageCursor, RuleAction, RuleConditionGroup, RuleDefinition, RuleField,
    RuleOperator, RulePredicate, StorageStats,
};
use chrono::{Duration, Utc};

#[derive(Default)]
struct InMemoryStorage {
    messages: Mutex<HashMap<String, MessageDetail>>,
    rules: Mutex<HashMap<String, RuleDefinition>>,
    order: Mutex<Vec<String>>,
}

impl InMemoryStorage {
    fn insert_message(&self, msg: MessageDetail) {
        let id = msg.summary.id.clone();
        self.messages.lock().unwrap().insert(id.clone(), msg);
        self.order.lock().unwrap().push(id);
    }

    fn get_msg(&self, id: &str) -> MessageDetail {
        self.messages.lock().unwrap().get(id).cloned().unwrap()
    }
}

impl MailStorage for InMemoryStorage {
    fn list_accounts(&self) -> CoreResult<Vec<AccountConfig>> {
        Ok(Vec::new())
    }
    fn upsert_account(&self, account: &AccountConfig) -> CoreResult<AccountConfig> {
        Ok(account.clone())
    }
    fn delete_account(&self, _account_id: &str) -> CoreResult<()> {
        Ok(())
    }
    fn list_folders(&self, _account_id: &str) -> CoreResult<Vec<Folder>> {
        Ok(Vec::new())
    }
    fn upsert_folder(&self, folder: &Folder) -> CoreResult<Folder> {
        Ok(folder.clone())
    }
    fn list_messages(&self, query: &ListMessagesQuery) -> CoreResult<MessagePage> {
        let guard = self.messages.lock().unwrap();
        let mut items: Vec<MessageSummary> = guard
            .values()
            .filter(|m| {
                query
                    .account_id
                    .as_ref()
                    .is_none_or(|acc| &m.summary.account_id == acc)
            })
            .map(|m| m.summary.clone())
            .collect();
        items.sort_by(|a, b| {
            b.received_at
                .timestamp_millis()
                .cmp(&a.received_at.timestamp_millis())
                .then_with(|| b.id.cmp(&a.id))
        });
        if let Some(cursor) = &query.cursor {
            items.retain(|m| {
                (m.received_at.timestamp_millis(), m.id.clone())
                    < (cursor.received_at_ms, cursor.message_id.clone())
            });
        }
        let limit = if query.limit == 0 { 50 } else { query.limit as usize };
        let has_more = items.len() > limit;
        items.truncate(limit);
        let next_cursor = if has_more {
            items.last().map(|last| PageCursor {
                received_at_ms: last.received_at.timestamp_millis(),
                message_id: last.id.clone(),
            })
        } else {
            None
        };
        Ok(MessagePage {
            total_estimate: Some(guard.len() as u64),
            items,
            next_cursor,
        })
    }
    fn get_message(&self, message_id: &str) -> CoreResult<MessageDetail> {
        self.messages
            .lock()
            .unwrap()
            .get(message_id)
            .cloned()
            .ok_or_else(|| CoreError::NotFound(message_id.to_string()))
    }
    fn mutate_messages(
        &self,
        message_ids: &[String],
        mutation: &MessageMutation,
    ) -> CoreResult<u64> {
        let mut guard = self.messages.lock().unwrap();
        let mut count = 0u64;
        for id in message_ids {
            if let Some(msg) = guard.get_mut(id) {
                match mutation {
                    MessageMutation::MarkRead(v) => {
                        if msg.summary.is_read != *v {
                            msg.summary.is_read = *v;
                            count += 1;
                        }
                    }
                    MessageMutation::MarkStarred(v) => {
                        if msg.summary.is_starred != *v {
                            msg.summary.is_starred = *v;
                            count += 1;
                        }
                    }
                    MessageMutation::MoveToFolder { folder_id } => {
                        if &msg.summary.folder_id != folder_id {
                            msg.summary.folder_id = folder_id.clone();
                            count += 1;
                        }
                    }
                    MessageMutation::AddLabel(label) => {
                        if !msg.summary.labels.contains(label) {
                            msg.summary.labels.push(label.clone());
                            count += 1;
                        }
                    }
                    MessageMutation::RemoveLabel(label) => {
                        let before = msg.summary.labels.len();
                        msg.summary.labels.retain(|l| l != label);
                        if msg.summary.labels.len() != before {
                            count += 1;
                        }
                    }
                    MessageMutation::Delete { .. } => {
                        count += 1;
                    }
                }
            }
        }
        Ok(count)
    }
    fn store_blob(&self, _bytes: &[u8]) -> CoreResult<String> {
        Ok(String::new())
    }
    fn load_blob(&self, _blake3_hash: &str) -> CoreResult<Vec<u8>> {
        Ok(Vec::new())
    }
    fn get_attachment_meta(&self, _attachment_id: &str) -> CoreResult<AttachmentMeta> {
        Err(CoreError::NotFound("none".into()))
    }
    fn list_extractions(
        &self,
        _account_id: Option<&str>,
        _kind: Option<ExtractionKind>,
        _limit: u32,
        _offset: u32,
    ) -> CoreResult<Vec<aethermail_types::ExtractionResult>> {
        Ok(Vec::new())
    }
    fn list_rules(&self) -> CoreResult<Vec<RuleDefinition>> {
        Ok(self.rules.lock().unwrap().values().cloned().collect())
    }
    fn upsert_rule(&self, rule: &RuleDefinition) -> CoreResult<RuleDefinition> {
        self.rules
            .lock()
            .unwrap()
            .insert(rule.id.clone(), rule.clone());
        Ok(rule.clone())
    }
    fn delete_rule(&self, rule_id: &str) -> CoreResult<()> {
        self.rules.lock().unwrap().remove(rule_id);
        Ok(())
    }
    fn stats(&self) -> CoreResult<StorageStats> {
        Ok(StorageStats {
            account_count: 1,
            message_count: self.messages.lock().unwrap().len() as u64,
            unique_blob_count: 0,
            logical_blob_bytes: 0,
            physical_blob_bytes: 0,
            sqlite_bytes: 0,
            wal_bytes: 0,
        })
    }
}

fn sample_message(
    id: &str,
    account_id: &str,
    from: &str,
    subject: &str,
    body: &str,
    category: MessageCategory,
    has_attachments: bool,
) -> MessageDetail {
    let now = Utc::now();
    MessageDetail {
        summary: MessageSummary {
            id: id.to_string(),
            account_id: account_id.to_string(),
            folder_id: "inbox".to_string(),
            thread_id: None,
            remote_id: format!("rem-{id}"),
            uid: None,
            message_id_header: None,
            subject: subject.to_string(),
            from: EmailAddress {
                name: Some("Sender".to_string()),
                address: from.to_string(),
            },
            to: vec![EmailAddress {
                name: None,
                address: "me@aether.test".to_string(),
            }],
            snippet: body.chars().take(60).collect(),
            received_at: now,
            sent_at: Some(now),
            is_read: false,
            is_starred: false,
            has_attachments,
            category,
            labels: Vec::new(),
            tracking_pixels_stripped: 0,
        },
        cc: Vec::new(),
        bcc: Vec::new(),
        reply_to: Vec::new(),
        text_body: Some(body.to_string()),
        html_body: None,
        sanitized_html_body: None,
        raw_blake3_hash: "0".repeat(64),
        attachments: Vec::new(),
        extraction: None,
        headers: vec![HeaderPair {
            name: "X-Mailer".to_string(),
            value: "QQMail-Web".to_string(),
        }],
    }
}

fn pred(field: RuleField, operator: RuleOperator, value: &str) -> RulePredicate {
    RulePredicate {
        field,
        operator,
        value: value.to_string(),
        case_sensitive: false,
    }
}

#[test]
fn au06_evaluates_composable_and_or_rules_across_all_fields_and_operators() {
    let processor = MailAutoProcessor::new();
    let now = Utc::now();

    // Nested: Account == acc-qq AND ((FromDomain EndsWith amazon.com AND HasAttachment IsTrue) OR (Category Equals bill AND Subject MatchesRegex "INV-\d+"))
    let rule = RuleDefinition {
        id: "rule-invoices".to_string(),
        name: "Auto-organize invoices".to_string(),
        enabled: true,
        priority: 10,
        account_id: Some("acc-qq".to_string()),
        stop_processing: true,
        condition: RuleConditionGroup {
            op: LogicalOp::And,
            predicates: vec![
                pred(RuleField::AccountId, RuleOperator::Equals, "acc-qq"),
                pred(
                    RuleField::Header("X-Mailer".into()),
                    RuleOperator::StartsWith,
                    "QQMail",
                ),
                pred(RuleField::BodyText, RuleOperator::NotContains, "unsubscribe"),
            ],
            groups: vec![RuleConditionGroup {
                op: LogicalOp::Or,
                predicates: vec![],
                groups: vec![
                    RuleConditionGroup {
                        op: LogicalOp::And,
                        predicates: vec![
                            pred(RuleField::FromDomain, RuleOperator::EndsWith, "amazon.com"),
                            pred(RuleField::HasAttachment, RuleOperator::IsTrue, ""),
                        ],
                        groups: vec![],
                    },
                    RuleConditionGroup {
                        op: LogicalOp::And,
                        predicates: vec![
                            pred(RuleField::Category, RuleOperator::Equals, "bill"),
                            pred(RuleField::Subject, RuleOperator::MatchesRegex, r"INV-\d+"),
                        ],
                        groups: vec![],
                    },
                ],
            }],
        },
        actions: vec![
            RuleAction::AddLabel {
                label: "Finance".to_string(),
            },
            RuleAction::Star,
            RuleAction::MarkRead,
            RuleAction::SkipNotification,
            RuleAction::MoveToFolder {
                folder_role: Some(FolderRole::Archive),
                folder_name: None,
            },
        ],
        created_at: now,
        updated_at: now,
    };

    // Rule 2 (lower priority, higher number) should be blocked by stop_processing = true
    let fallback_rule = RuleDefinition {
        id: "rule-fallback".to_string(),
        name: "Fallback label".to_string(),
        enabled: true,
        priority: 20,
        account_id: None,
        stop_processing: false,
        condition: RuleConditionGroup {
            op: LogicalOp::And,
            predicates: vec![pred(RuleField::ToAddress, RuleOperator::NotEquals, "")],
            groups: vec![],
        },
        actions: vec![RuleAction::AddLabel {
            label: "ShouldNotAppear".to_string(),
        }],
        created_at: now,
        updated_at: now,
    };

    let disabled_rule = RuleDefinition {
        id: "rule-disabled".to_string(),
        name: "Disabled".to_string(),
        enabled: false,
        priority: 1,
        account_id: None,
        stop_processing: true,
        condition: RuleConditionGroup {
            op: LogicalOp::And,
            predicates: vec![pred(RuleField::Subject, RuleOperator::Contains, "INV")],
            groups: vec![],
        },
        actions: vec![RuleAction::MarkSpam],
        created_at: now,
        updated_at: now,
    };

    let matching_msg = sample_message(
        "m1",
        "acc-qq",
        "billing@amazon.com",
        "AWS Statement INV-9910",
        "Your monthly AWS invoice is attached.",
        MessageCategory::Bill,
        true,
    );

    let actions = processor.evaluate_rules(&[fallback_rule, disabled_rule, rule], &matching_msg);
    assert_eq!(actions.len(), 5, "should execute all 5 actions from rule-invoices and stop");
    assert!(actions.contains(&RuleAction::AddLabel {
        label: "Finance".to_string()
    }));
    assert!(actions.contains(&RuleAction::Star));
    assert!(actions.contains(&RuleAction::MarkRead));
    assert!(actions.contains(&RuleAction::SkipNotification));
    assert!(actions.contains(&RuleAction::MoveToFolder {
        folder_role: Some(FolderRole::Archive),
        folder_name: None,
    }));
    assert!(!actions.contains(&RuleAction::AddLabel {
        label: "ShouldNotAppear".to_string()
    }));
    assert!(!actions.contains(&RuleAction::MarkSpam));
}

#[test]
fn au06_delayed_archive_queue_schedules_and_drains_due_tasks() {
    let mut queue = DelayedArchiveQueue::new();
    let now = Utc::now();
    queue
        .schedule("msg-otp-1", "acc-1", now + Duration::seconds(3600))
        .expect("schedule future archive");
    queue
        .schedule("msg-otp-2", "acc-1", now - Duration::seconds(10))
        .expect("schedule due archive");

    let due = queue.drain_due(now).expect("drain due tasks");
    assert_eq!(due.len(), 1);
    assert_eq!(due[0].message_id, "msg-otp-2");
    assert_eq!(queue.len(), 1);
}

#[test]
fn au06_runs_historical_backfill_dry_run_and_apply_with_progress_and_idempotency() {
    let processor = MailAutoProcessor::new();
    let storage = Arc::new(InMemoryStorage::default());
    let now = Utc::now();

    let rule = RuleDefinition {
        id: "rule-otp-archive".to_string(),
        name: "Archive old OTPs".to_string(),
        enabled: true,
        priority: 1,
        account_id: None,
        stop_processing: false,
        condition: RuleConditionGroup {
            op: LogicalOp::And,
            predicates: vec![pred(RuleField::Category, RuleOperator::Equals, "otp")],
            groups: vec![],
        },
        actions: vec![
            RuleAction::AddLabel {
                label: "OTP-Archived".to_string(),
            },
            RuleAction::MarkRead,
        ],
        created_at: now,
        updated_at: now,
    };
    storage.upsert_rule(&rule).unwrap();

    for i in 0..5 {
        let category = if i < 3 {
            MessageCategory::Otp
        } else {
            MessageCategory::Normal
        };
        storage.insert_message(sample_message(
            &format!("m-{i}"),
            "acc-1",
            "auth@github.com",
            "Verification code",
            "Code 123456",
            category,
            false,
        ));
    }

    // Dry run first: 0 mutations, exact match counts
    let mut dry_events = Vec::new();
    let dry_res = processor
        .run_backfill_with_progress(
            storage.as_ref(),
            &BackfillRequest {
                rule_id: "rule-otp-archive".to_string(),
                account_id: None,
                batch_size: 2,
                dry_run: true,
            },
            |ev| dry_events.push(ev),
        )
        .expect("dry run backfill should succeed");

    assert_eq!(dry_res.scanned_count, 5);
    assert_eq!(dry_res.matched_count, 3);
    assert_eq!(dry_res.modified_count, 0);
    assert!(dry_res.dry_run);
    assert!(!storage.get_msg("m-0").summary.is_read);

    // Apply run: mutates 3 messages and emits final done=true RuleBackfillProgress
    let mut apply_events = Vec::new();
    let apply_res = processor
        .run_backfill_with_progress(
            storage.as_ref(),
            &BackfillRequest {
                rule_id: "rule-otp-archive".to_string(),
                account_id: None,
                batch_size: 2,
                dry_run: false,
            },
            |ev| apply_events.push(ev),
        )
        .expect("apply backfill should succeed");

    assert_eq!(apply_res.scanned_count, 5);
    assert_eq!(apply_res.matched_count, 3);
    assert_eq!(apply_res.modified_count, 3);
    assert!(!apply_res.dry_run);
    assert!(storage.get_msg("m-0").summary.is_read);
    assert_eq!(
        storage.get_msg("m-0").summary.labels,
        vec!["OTP-Archived".to_string()]
    );
    assert!(!storage.get_msg("m-4").summary.is_read);

    let last_event = apply_events.last().expect("progress events should be emitted");
    assert!(matches!(
        last_event,
        CoreEvent::RuleBackfillProgress {
            rule_id,
            scanned: 5,
            matched: 3,
            done: true
        } if rule_id == "rule-otp-archive"
    ));

    // Idempotent second run: matched == 3, modified == 0, no duplicate labels
    let rerun_res = processor
        .run_backfill(
            storage.as_ref(),
            &BackfillRequest {
                rule_id: "rule-otp-archive".to_string(),
                account_id: None,
                batch_size: 2,
                dry_run: false,
            },
        )
        .expect("idempotent rerun should succeed");
    assert_eq!(rerun_res.matched_count, 3);
    assert_eq!(rerun_res.modified_count, 0);
    assert_eq!(
        storage.get_msg("m-0").summary.labels,
        vec!["OTP-Archived".to_string()]
    );
}

#[test]
fn au06_rule_engine_throughput_exceeds_2000_msgs_per_sec() {
    let processor = MailAutoProcessor::new();
    let now = Utc::now();

    let rules = vec![
        RuleDefinition {
            id: "r1".to_string(),
            name: "OTP".to_string(),
            enabled: true,
            priority: 1,
            account_id: None,
            stop_processing: true,
            condition: RuleConditionGroup {
                op: LogicalOp::And,
                predicates: vec![
                    pred(RuleField::Category, RuleOperator::Equals, "otp"),
                    pred(RuleField::Subject, RuleOperator::Contains, "code"),
                ],
                groups: vec![],
            },
            actions: vec![RuleAction::AddLabel {
                label: "OTP".to_string(),
            }],
            created_at: now,
            updated_at: now,
        },
        RuleDefinition {
            id: "r2".to_string(),
            name: "Bills".to_string(),
            enabled: true,
            priority: 2,
            account_id: None,
            stop_processing: false,
            condition: RuleConditionGroup {
                op: LogicalOp::Or,
                predicates: vec![
                    pred(RuleField::FromDomain, RuleOperator::EndsWith, "amazon.com"),
                    pred(RuleField::Subject, RuleOperator::MatchesRegex, r"INV-\d+"),
                ],
                groups: vec![],
            },
            actions: vec![RuleAction::Star],
            created_at: now,
            updated_at: now,
        },
    ];

    let msg = sample_message(
        "perf-1",
        "acc-1",
        "billing@amazon.com",
        "Your verification code & INV-1234",
        "Please find your code 123456 and invoice attached.",
        MessageCategory::Otp,
        true,
    );

    let total = 10_000usize;
    let start = Instant::now();
    let mut matched_actions = 0usize;
    for _ in 0..total {
        matched_actions += processor.evaluate_rules(&rules, &msg).len();
    }
    let elapsed = start.elapsed();
    let throughput = total as f64 / elapsed.as_secs_f64();

    assert!(matched_actions > 0, "rules must match in throughput benchmark");
    assert!(
        throughput > 2_000.0,
        "rule engine throughput {throughput:.1} msgs/s below 2,000 msgs/s target"
    );
}

#[test]
fn au08_empty_condition_group_does_not_match_all_messages() {
    let processor = MailAutoProcessor::new();
    let now = Utc::now();
    let empty_rule = RuleDefinition {
        id: "rule-empty".to_string(),
        name: "Empty".to_string(),
        enabled: true,
        priority: 1,
        account_id: None,
        stop_processing: false,
        condition: RuleConditionGroup {
            op: LogicalOp::And,
            predicates: vec![],
            groups: vec![],
        },
        actions: vec![RuleAction::Star],
        created_at: now,
        updated_at: now,
    };
    let msg = sample_message(
        "m-any",
        "acc-1",
        "anyone@example.com",
        "Hello",
        "Body",
        MessageCategory::Normal,
        false,
    );
    let actions = processor.evaluate_rules(&[empty_rule], &msg);
    assert!(actions.is_empty(), "empty AND condition group must not match");
}
