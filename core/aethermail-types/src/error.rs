use serde::{Deserialize, Serialize};
use thiserror::Error;

/// Stable error codes returned over the FFI JSON RPC boundary.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ErrorCode {
    InvalidRequest,
    NotFound,
    StorageError,
    SearchError,
    AutoError,
    SyncError,
    AuthError,
    ValidationError,
    InternalError,
    NotImplemented,
}

/// Typed core error shared across workspace crates.
#[derive(Debug, Error)]
pub enum CoreError {
    #[error("invalid request: {0}")]
    InvalidRequest(String),

    #[error("not found: {0}")]
    NotFound(String),

    #[error("storage error: {0}")]
    Storage(String),

    #[error("search error: {0}")]
    Search(String),

    #[error("auto processing error: {0}")]
    Auto(String),

    #[error("sync error: {0}")]
    Sync(String),

    #[error("authentication error: {0}")]
    Auth(String),

    #[error("validation error: {0}")]
    Validation(String),

    #[error("not implemented: {0}")]
    NotImplemented(String),

    #[error("internal error: {0}")]
    Internal(String),
}

impl CoreError {
    pub fn code(&self) -> ErrorCode {
        match self {
            Self::InvalidRequest(_) => ErrorCode::InvalidRequest,
            Self::NotFound(_) => ErrorCode::NotFound,
            Self::Storage(_) => ErrorCode::StorageError,
            Self::Search(_) => ErrorCode::SearchError,
            Self::Auto(_) => ErrorCode::AutoError,
            Self::Sync(_) => ErrorCode::SyncError,
            Self::Auth(_) => ErrorCode::AuthError,
            Self::Validation(_) => ErrorCode::ValidationError,
            Self::NotImplemented(_) => ErrorCode::NotImplemented,
            Self::Internal(_) => ErrorCode::InternalError,
        }
    }

    pub fn is_retryable(&self) -> bool {
        matches!(self, Self::Sync(_))
    }
}

pub type CoreResult<T> = Result<T, CoreError>;
