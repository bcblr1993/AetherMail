use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};

use crate::mail::{FolderRole, MessageCategory};

/// Logical combinator for a group of predicates or sub-groups.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum LogicalOp {
    And,
    Or,
}

/// Message field evaluated by a rule predicate.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(tag = "field", content = "name", rename_all = "snake_case")]
pub enum RuleField {
    FromAddress,
    FromDomain,
    ToAddress,
    Subject,
    BodyText,
    HasAttachment,
    Category,
    Header(String),
    AccountId,
}

/// Comparison operator for a rule predicate.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RuleOperator {
    Equals,
    NotEquals,
    Contains,
    NotContains,
    StartsWith,
    EndsWith,
    MatchesRegex,
    IsTrue,
    IsFalse,
}

/// Single leaf predicate in a rule condition tree.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RulePredicate {
    pub field: RuleField,
    pub operator: RuleOperator,
    pub value: String,
    pub case_sensitive: bool,
}

/// Recursive AND/OR condition group.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RuleConditionGroup {
    pub op: LogicalOp,
    pub predicates: Vec<RulePredicate>,
    pub groups: Vec<RuleConditionGroup>,
}

/// Action executed when a rule matches a message.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "action", content = "params", rename_all = "snake_case")]
pub enum RuleAction {
    MoveToFolder {
        folder_role: Option<FolderRole>,
        folder_name: Option<String>,
    },
    MarkRead,
    Star,
    AddLabel {
        label: String,
    },
    SetCategory {
        category: MessageCategory,
    },
    SkipNotification,
    MarkSpam,
}

/// Persisted user automation rule.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RuleDefinition {
    pub id: String,
    pub name: String,
    pub enabled: bool,
    pub priority: i32,
    pub account_id: Option<String>,
    pub stop_processing: bool,
    pub condition: RuleConditionGroup,
    pub actions: Vec<RuleAction>,
    pub created_at: DateTime<Utc>,
    pub updated_at: DateTime<Utc>,
}

/// Request to retroactively execute a rule over existing stored messages.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BackfillRequest {
    pub rule_id: String,
    pub account_id: Option<String>,
    pub batch_size: u32,
    pub dry_run: bool,
}

/// Summary returned after historical rule backfill finishes.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BackfillResult {
    pub rule_id: String,
    pub scanned_count: u64,
    pub matched_count: u64,
    pub modified_count: u64,
    pub dry_run: bool,
}
