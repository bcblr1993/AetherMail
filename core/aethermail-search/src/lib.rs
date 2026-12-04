use std::path::PathBuf;

use aethermail_types::{
    CoreError, CoreResult, MessageDetail, ParsedSearchQuery, SearchEngine, SearchRequest,
    SearchResponse,
};

/// Tantivy + jieba-rs bilingual full-text search index.
#[derive(Debug, Clone)]
pub struct MailSearchIndex {
    index_dir: PathBuf,
}

impl MailSearchIndex {
    pub fn open(index_dir: impl Into<PathBuf>) -> CoreResult<Self> {
        Ok(Self {
            index_dir: index_dir.into(),
        })
    }

    pub fn index_dir(&self) -> &PathBuf {
        &self.index_dir
    }
}

impl SearchEngine for MailSearchIndex {
    fn parse_query(&self, _raw: &str) -> CoreResult<ParsedSearchQuery> {
        Err(CoreError::NotImplemented("search::parse_query".into()))
    }

    fn index_message(&self, _message: &MessageDetail) -> CoreResult<()> {
        Err(CoreError::NotImplemented("search::index_message".into()))
    }

    fn delete_message(&self, _message_id: &str) -> CoreResult<()> {
        Err(CoreError::NotImplemented("search::delete_message".into()))
    }

    fn commit(&self) -> CoreResult<()> {
        Err(CoreError::NotImplemented("search::commit".into()))
    }

    fn search(&self, _request: &SearchRequest) -> CoreResult<SearchResponse> {
        Err(CoreError::NotImplemented("search::search".into()))
    }
}
