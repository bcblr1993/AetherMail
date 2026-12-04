use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};

use crate::mail::{MessageCategory, MessageSummary};

/// Structured syntax filters parsed from user search input.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "filter", content = "value", rename_all = "snake_case")]
pub enum SearchFilter {
    From(String),
    To(String),
    Subject(String),
    HasAttachment(bool),
    After(DateTime<Utc>),
    Before(DateTime<Utc>),
    MessageType(MessageCategory),
    Account(String),
    Unread(bool),
    Folder(String),
}

/// Boolean AST node representing a parsed search query.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "node", content = "value", rename_all = "snake_case")]
pub enum QueryNode {
    Term(String),
    Phrase(String),
    Filter(SearchFilter),
    Not(Box<QueryNode>),
    And(Vec<QueryNode>),
    Or(Vec<QueryNode>),
}

/// Parsed representation of a search query string.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ParsedSearchQuery {
    pub raw: String,
    pub root: Option<QueryNode>,
    pub filters: Vec<SearchFilter>,
    pub free_text: Vec<String>,
}

/// Input parameters for full-text and structured search.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SearchRequest {
    pub query: String,
    pub account_id: Option<String>,
    pub limit: u32,
    pub offset: u32,
    pub highlight: bool,
}

/// Single search result entry with score and optional highlight snippets.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SearchHit {
    pub message: MessageSummary,
    pub score: f32,
    pub highlighted_subject: Option<String>,
    pub highlighted_snippet: String,
    pub matched_fields: Vec<String>,
}

/// Search execution result returned by Tantivy search engine.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SearchResponse {
    pub hits: Vec<SearchHit>,
    pub total_hits: u64,
    pub took_ms: u64,
    pub parsed_query: ParsedSearchQuery,
}
