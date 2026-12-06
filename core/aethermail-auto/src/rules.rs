use std::collections::HashMap;
use std::sync::{Mutex, OnceLock};

use aethermail_types::{
    BackfillRequest, BackfillResult, CoreError, CoreEvent, CoreResult, FolderRole, ListMessagesQuery,
    LogicalOp, MailStorage, MessageCategory, MessageDetail, MessageMutation, PageCursor,
    RuleAction, RuleConditionGroup, RuleDefinition, RuleField, RuleOperator, RulePredicate,
};
use chrono::{DateTime, Utc};
use regex::Regex;

/// Pending delayed-archive task scheduled by a rule.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DelayedArchiveTask {
    pub message_id: String,
    pub account_id: String,
    pub execute_at: DateTime<Utc>,
}

/// Queue for scheduling and executing delayed archive actions.
#[derive(Debug, Default, Clone)]
pub struct DelayedArchiveQueue {
    tasks: Vec<DelayedArchiveTask>,
}

impl DelayedArchiveQueue {
    pub fn new() -> Self {
        Self { tasks: Vec::new() }
    }

    pub fn schedule(
        &mut self,
        message_id: impl Into<String>,
        account_id: impl Into<String>,
        execute_at: DateTime<Utc>,
    ) -> CoreResult<()> {
        let message_id = message_id.into();
        let account_id = account_id.into();
        if let Some(existing) = self.tasks.iter_mut().find(|t| t.message_id == message_id) {
            existing.execute_at = execute_at;
        } else {
            self.tasks.push(DelayedArchiveTask {
                message_id,
                account_id,
                execute_at,
            });
        }
        Ok(())
    }

    pub fn drain_due(&mut self, now: DateTime<Utc>) -> CoreResult<Vec<DelayedArchiveTask>> {
        let mut due = Vec::new();
        let mut remaining = Vec::with_capacity(self.tasks.len());
        for task in self.tasks.drain(..) {
            if task.execute_at <= now {
                due.push(task);
            } else {
                remaining.push(task);
            }
        }
        self.tasks = remaining;
        Ok(due)
    }

    pub fn len(&self) -> usize {
        self.tasks.len()
    }

    pub fn is_empty(&self) -> bool {
        self.tasks.is_empty()
    }
}

fn compiled_regex(pattern: &str, case_sensitive: bool) -> Option<Regex> {
    static CACHE: OnceLock<Mutex<HashMap<(String, bool), Regex>>> = OnceLock::new();
    let cache = CACHE.get_or_init(|| Mutex::new(HashMap::new()));
    let key = (pattern.to_string(), case_sensitive);
    if let Ok(guard) = cache.lock() {
        if let Some(re) = guard.get(&key) {
            return Some(re.clone());
        }
    }
    let full_pat = if case_sensitive {
        pattern.to_string()
    } else {
        format!("(?i){pattern}")
    };
    let re = Regex::new(&full_pat).ok()?;
    if let Ok(mut guard) = cache.lock() {
        if guard.len() >= 512 {
            guard.clear();
        }
        guard.insert(key, re.clone());
    }
    Some(re)
}

fn category_str(cat: MessageCategory) -> &'static str {
    match cat {
        MessageCategory::Normal => "normal",
        MessageCategory::Otp => "otp",
        MessageCategory::Bill => "bill",
        MessageCategory::Logistics => "logistics",
        MessageCategory::Newsletter => "newsletter",
        MessageCategory::Notification => "notification",
    }
}

fn match_str(actual: &str, operator: RuleOperator, expected: &str, case_sensitive: bool) -> bool {
    let (a_owned, e_owned);
    let (a, e) = if case_sensitive {
        (actual, expected)
    } else {
        a_owned = actual.to_lowercase();
        e_owned = expected.to_lowercase();
        (a_owned.as_str(), e_owned.as_str())
    };

    match operator {
        RuleOperator::Equals => a == e,
        RuleOperator::NotEquals => a != e,
        RuleOperator::Contains => a.contains(e),
        RuleOperator::NotContains => !a.contains(e),
        RuleOperator::StartsWith => a.starts_with(e),
        RuleOperator::EndsWith => a.ends_with(e),
        RuleOperator::MatchesRegex => compiled_regex(expected, case_sensitive)
            .is_some_and(|re| re.is_match(actual)),
        RuleOperator::IsTrue => !actual.is_empty() && actual != "false" && actual != "0",
        RuleOperator::IsFalse => actual.is_empty() || actual == "false" || actual == "0",
    }
}

fn eval_predicate(pred: &RulePredicate, msg: &MessageDetail) -> bool {
    match &pred.field {
        RuleField::AccountId => {
            match_str(&msg.summary.account_id, pred.operator, &pred.value, pred.case_sensitive)
        }
        RuleField::FromAddress => {
            match_str(&msg.summary.from.address, pred.operator, &pred.value, pred.case_sensitive)
        }
        RuleField::FromDomain => {
            let domain = msg
                .summary
                .from
                .address
                .split('@')
                .nth(1)
                .unwrap_or("");
            match_str(domain, pred.operator, &pred.value, pred.case_sensitive)
        }
        RuleField::ToAddress => msg
            .summary
            .to
            .iter()
            .any(|addr| match_str(&addr.address, pred.operator, &pred.value, pred.case_sensitive)),
        RuleField::Subject => {
            match_str(&msg.summary.subject, pred.operator, &pred.value, pred.case_sensitive)
        }
        RuleField::BodyText => {
            let body = msg
                .text_body
                .as_deref()
                .or(msg.sanitized_html_body.as_deref())
                .or(msg.html_body.as_deref())
                .unwrap_or("");
            match_str(body, pred.operator, &pred.value, pred.case_sensitive)
        }
        RuleField::HasAttachment => {
            let has = msg.summary.has_attachments || !msg.attachments.is_empty();
            match pred.operator {
                RuleOperator::IsTrue => has,
                RuleOperator::IsFalse => !has,
                _ => match_str(
                    if has { "true" } else { "false" },
                    pred.operator,
                    &pred.value,
                    pred.case_sensitive,
                ),
            }
        }
        RuleField::Category => {
            let cat = category_str(msg.summary.category);
            match_str(cat, pred.operator, &pred.value, pred.case_sensitive)
        }
        RuleField::Header(name) => {
            let val = msg
                .headers
                .iter()
                .find(|h| h.name.eq_ignore_ascii_case(name))
                .map(|h| h.value.as_str())
                .unwrap_or("");
            match_str(val, pred.operator, &pred.value, pred.case_sensitive)
        }
    }
}

fn eval_group(group: &RuleConditionGroup, msg: &MessageDetail) -> bool {
    if group.predicates.is_empty() && group.groups.is_empty() {
        return false;
    }
    match group.op {
        LogicalOp::And => {
            group.predicates.iter().all(|p| eval_predicate(p, msg))
                && group.groups.iter().all(|g| eval_group(g, msg))
        }
        LogicalOp::Or => {
            group.predicates.iter().any(|p| eval_predicate(p, msg))
                || group.groups.iter().any(|g| eval_group(g, msg))
        }
    }
}

fn rule_matches(rule: &RuleDefinition, msg: &MessageDetail) -> bool {
    if !rule.enabled {
        return false;
    }
    if let Some(acc) = &rule.account_id {
        if acc != &msg.summary.account_id {
            return false;
        }
    }
    eval_group(&rule.condition, msg)
}

/// Evaluates ordered automation rules against a message, respecting priority and `stop_processing`.
pub fn evaluate_rules(rules: &[RuleDefinition], message: &MessageDetail) -> Vec<RuleAction> {
    let mut ordered: Vec<&RuleDefinition> = rules.iter().collect();
    ordered.sort_by_key(|r| r.priority);

    let mut collected = Vec::new();
    for rule in ordered {
        if rule_matches(rule, message) {
            collected.extend(rule.actions.iter().cloned());
            if rule.stop_processing {
                break;
            }
        }
    }
    collected
}

fn resolve_target_folder_id_cached(
    storage: &dyn MailStorage,
    folder_cache: &mut HashMap<String, Vec<aethermail_types::Folder>>,
    account_id: &str,
    role: Option<FolderRole>,
    name: Option<&str>,
) -> Option<String> {
    if !folder_cache.contains_key(account_id)
        && let Ok(folders) = storage.list_folders(account_id)
    {
        folder_cache.insert(account_id.to_string(), folders);
    }
    if let Some(folders) = folder_cache.get(account_id) {
        if let Some(r) = role {
            if let Some(f) = folders.iter().find(|f| f.role == r) {
                return Some(f.id.clone());
            }
        }
        if let Some(n) = name {
            if let Some(f) = folders.iter().find(|f| f.name.eq_ignore_ascii_case(n)) {
                return Some(f.id.clone());
            }
        }
    }
    name.map(str::to_string)
}

fn apply_actions_batched(
    storage: &dyn MailStorage,
    matched_details: &[MessageDetail],
    actions: &[RuleAction],
    folder_cache: &mut HashMap<String, Vec<aethermail_types::Folder>>,
) -> CoreResult<Vec<String>> {
    use std::collections::HashSet;
    let mut modified_ids: HashSet<String> = HashSet::new();

    for action in actions {
        match action {
            RuleAction::MarkRead => {
                let ids: Vec<String> = matched_details
                    .iter()
                    .filter(|d| !d.summary.is_read)
                    .map(|d| d.summary.id.clone())
                    .collect();
                if !ids.is_empty() && storage.mutate_messages(&ids, &MessageMutation::MarkRead(true))? > 0 {
                    modified_ids.extend(ids);
                }
            }
            RuleAction::Star => {
                let ids: Vec<String> = matched_details
                    .iter()
                    .filter(|d| !d.summary.is_starred)
                    .map(|d| d.summary.id.clone())
                    .collect();
                if !ids.is_empty() && storage.mutate_messages(&ids, &MessageMutation::MarkStarred(true))? > 0 {
                    modified_ids.extend(ids);
                }
            }
            RuleAction::AddLabel { label } => {
                let ids: Vec<String> = matched_details
                    .iter()
                    .filter(|d| !d.summary.labels.contains(label))
                    .map(|d| d.summary.id.clone())
                    .collect();
                if !ids.is_empty()
                    && storage.mutate_messages(&ids, &MessageMutation::AddLabel(label.clone()))? > 0
                {
                    modified_ids.extend(ids);
                }
            }
            RuleAction::MoveToFolder {
                folder_role,
                folder_name,
            } => {
                let mut by_target: HashMap<String, Vec<String>> = HashMap::new();
                for d in matched_details {
                    if let Some(target) = resolve_target_folder_id_cached(
                        storage,
                        folder_cache,
                        &d.summary.account_id,
                        *folder_role,
                        folder_name.as_deref(),
                    ) && d.summary.folder_id != target
                    {
                        by_target.entry(target).or_default().push(d.summary.id.clone());
                    }
                }
                for (target, ids) in by_target {
                    if storage.mutate_messages(
                        &ids,
                        &MessageMutation::MoveToFolder { folder_id: target },
                    )? > 0
                    {
                        modified_ids.extend(ids);
                    }
                }
            }
            RuleAction::MarkSpam => {
                let mut by_target: HashMap<String, Vec<String>> = HashMap::new();
                for d in matched_details {
                    if let Some(target) = resolve_target_folder_id_cached(
                        storage,
                        folder_cache,
                        &d.summary.account_id,
                        Some(FolderRole::Spam),
                        None,
                    ) && d.summary.folder_id != target
                    {
                        by_target.entry(target).or_default().push(d.summary.id.clone());
                    }
                }
                for (target, ids) in by_target {
                    if storage.mutate_messages(
                        &ids,
                        &MessageMutation::MoveToFolder { folder_id: target },
                    )? > 0
                    {
                        modified_ids.extend(ids);
                    }
                }
            }
            RuleAction::SetCategory { category } => {
                let ids: Vec<String> = matched_details
                    .iter()
                    .filter(|d| d.summary.category != *category)
                    .map(|d| d.summary.id.clone())
                    .collect();
                if !ids.is_empty() && storage.set_message_category(&ids, *category)? > 0 {
                    modified_ids.extend(ids);
                }
            }
            RuleAction::SkipNotification => {}
        }
    }

    Ok(modified_ids.into_iter().collect())
}

/// Executes a single rule over existing messages in storage with progress reporting.
pub fn run_backfill_with_progress<F>(
    storage: &dyn MailStorage,
    request: &BackfillRequest,
    on_progress: F,
) -> CoreResult<BackfillResult>
where
    F: FnMut(CoreEvent),
{
    let (result, _) = run_backfill_collecting_ids(storage, request, on_progress)?;
    Ok(result)
}

/// Executes a single rule over existing messages, returning both summary and modified message IDs.
pub fn run_backfill_collecting_ids<F>(
    storage: &dyn MailStorage,
    request: &BackfillRequest,
    mut on_progress: F,
) -> CoreResult<(BackfillResult, Vec<String>)>
where
    F: FnMut(CoreEvent),
{
    let rules = storage.list_rules()?;
    let rule = rules
        .into_iter()
        .find(|r| r.id == request.rule_id)
        .ok_or_else(|| CoreError::NotFound(format!("rule {}", request.rule_id)))?;

    let account_filter = request.account_id.clone().or_else(|| rule.account_id.clone());
    let batch_size = request.batch_size.max(1);
    let mut cursor: Option<PageCursor> = None;
    let mut scanned_count = 0u64;
    let mut matched_count = 0u64;
    let mut all_modified_ids: Vec<String> = Vec::new();
    let mut seen_modified = std::collections::HashSet::new();
    let mut folder_cache: HashMap<String, Vec<aethermail_types::Folder>> = HashMap::new();

    loop {
        let page = storage.list_messages(&ListMessagesQuery {
            account_id: account_filter.clone(),
            folder_id: None,
            folder_role: None,
            category: None,
            unread_only: None,
            starred_only: None,
            cursor: cursor.clone(),
            limit: batch_size,
        })?;

        if page.items.is_empty() {
            break;
        }

        let mut page_matched: Vec<MessageDetail> = Vec::new();
        for summary in &page.items {
            scanned_count += 1;
            let detail = storage.get_message(&summary.id)?;
            if eval_group(&rule.condition, &detail) {
                matched_count += 1;
                if !request.dry_run {
                    page_matched.push(detail);
                }
            }
        }

        if !request.dry_run && !page_matched.is_empty() {
            let page_modified =
                apply_actions_batched(storage, &page_matched, &rule.actions, &mut folder_cache)?;
            for id in page_modified {
                if seen_modified.insert(id.clone()) {
                    all_modified_ids.push(id);
                }
            }
        }

        on_progress(CoreEvent::RuleBackfillProgress {
            rule_id: request.rule_id.clone(),
            scanned: scanned_count,
            matched: matched_count,
            done: false,
        });

        match page.next_cursor {
            Some(next) => cursor = Some(next),
            None => break,
        }
    }

    on_progress(CoreEvent::RuleBackfillProgress {
        rule_id: request.rule_id.clone(),
        scanned: scanned_count,
        matched: matched_count,
        done: true,
    });

    Ok((
        BackfillResult {
            rule_id: request.rule_id.clone(),
            scanned_count,
            matched_count,
            modified_count: all_modified_ids.len() as u64,
            dry_run: request.dry_run,
        },
        all_modified_ids,
    ))
}
