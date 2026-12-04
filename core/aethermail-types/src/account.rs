use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};

/// Supported email provider kinds.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ProviderKind {
    Gmail,
    Outlook,
    #[serde(rename = "qq")]
    QQ,
    #[serde(rename = "netease163")]
    NetEase163,
    #[serde(rename = "icloud")]
    ICloud,
    #[serde(rename = "custom_imap")]
    CustomIMAP,
}

/// Authentication mechanism used by an account.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AuthKind {
    OAuth2Pkce,
    AppPassword,
    Password,
}

/// Transport security mode for IMAP/SMTP connections.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case")]
pub enum TlsMode {
    #[default]
    ImplicitTls,
    StartTls,
    Plaintext,
}

/// Host/port/TLS endpoint for IMAP or SMTP.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ServerEndpoint {
    pub host: String,
    pub port: u16,
    pub tls: TlsMode,
}

/// Default connection presets for built-in providers.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProviderPreset {
    pub provider: ProviderKind,
    pub display_name: String,
    pub default_auth: AuthKind,
    pub imap: Option<ServerEndpoint>,
    pub smtp: Option<ServerEndpoint>,
    pub oauth_auth_url: Option<String>,
    pub oauth_token_url: Option<String>,
    pub oauth_scopes: Vec<String>,
}

impl ProviderPreset {
    /// Returns the built-in endpoint and OAuth2 metadata for a provider.
    pub fn for_provider(provider: ProviderKind) -> Self {
        match provider {
            ProviderKind::Gmail => Self {
                provider,
                display_name: "Gmail".to_string(),
                default_auth: AuthKind::OAuth2Pkce,
                imap: Some(ServerEndpoint {
                    host: "imap.gmail.com".to_string(),
                    port: 993,
                    tls: TlsMode::ImplicitTls,
                }),
                smtp: Some(ServerEndpoint {
                    host: "smtp.gmail.com".to_string(),
                    port: 465,
                    tls: TlsMode::ImplicitTls,
                }),
                oauth_auth_url: Some("https://accounts.google.com/o/oauth2/v2/auth".to_string()),
                oauth_token_url: Some("https://oauth2.googleapis.com/token".to_string()),
                oauth_scopes: vec![
                    "https://www.googleapis.com/auth/gmail.modify".to_string(),
                    "https://www.googleapis.com/auth/gmail.send".to_string(),
                    "email".to_string(),
                    "profile".to_string(),
                ],
            },
            ProviderKind::Outlook => Self {
                provider,
                display_name: "Outlook / Microsoft 365".to_string(),
                default_auth: AuthKind::OAuth2Pkce,
                imap: Some(ServerEndpoint {
                    host: "outlook.office365.com".to_string(),
                    port: 993,
                    tls: TlsMode::ImplicitTls,
                }),
                smtp: Some(ServerEndpoint {
                    host: "smtp.office365.com".to_string(),
                    port: 587,
                    tls: TlsMode::StartTls,
                }),
                oauth_auth_url: Some(
                    "https://login.microsoftonline.com/common/oauth2/v2.0/authorize".to_string(),
                ),
                oauth_token_url: Some(
                    "https://login.microsoftonline.com/common/oauth2/v2.0/token".to_string(),
                ),
                oauth_scopes: vec![
                    "Mail.ReadWrite".to_string(),
                    "Mail.Send".to_string(),
                    "User.Read".to_string(),
                    "offline_access".to_string(),
                ],
            },
            ProviderKind::QQ => Self {
                provider,
                display_name: "QQ Mail".to_string(),
                default_auth: AuthKind::AppPassword,
                imap: Some(ServerEndpoint {
                    host: "imap.qq.com".to_string(),
                    port: 993,
                    tls: TlsMode::ImplicitTls,
                }),
                smtp: Some(ServerEndpoint {
                    host: "smtp.qq.com".to_string(),
                    port: 465,
                    tls: TlsMode::ImplicitTls,
                }),
                oauth_auth_url: None,
                oauth_token_url: None,
                oauth_scopes: Vec::new(),
            },
            ProviderKind::NetEase163 => Self {
                provider,
                display_name: "163 Mail".to_string(),
                default_auth: AuthKind::AppPassword,
                imap: Some(ServerEndpoint {
                    host: "imap.163.com".to_string(),
                    port: 993,
                    tls: TlsMode::ImplicitTls,
                }),
                smtp: Some(ServerEndpoint {
                    host: "smtp.163.com".to_string(),
                    port: 465,
                    tls: TlsMode::ImplicitTls,
                }),
                oauth_auth_url: None,
                oauth_token_url: None,
                oauth_scopes: Vec::new(),
            },
            ProviderKind::ICloud => Self {
                provider,
                display_name: "iCloud Mail".to_string(),
                default_auth: AuthKind::AppPassword,
                imap: Some(ServerEndpoint {
                    host: "imap.mail.me.com".to_string(),
                    port: 993,
                    tls: TlsMode::ImplicitTls,
                }),
                smtp: Some(ServerEndpoint {
                    host: "smtp.mail.me.com".to_string(),
                    port: 587,
                    tls: TlsMode::StartTls,
                }),
                oauth_auth_url: None,
                oauth_token_url: None,
                oauth_scopes: Vec::new(),
            },
            ProviderKind::CustomIMAP => Self {
                provider,
                display_name: "Custom IMAP".to_string(),
                default_auth: AuthKind::Password,
                imap: None,
                smtp: None,
                oauth_auth_url: None,
                oauth_token_url: None,
                oauth_scopes: Vec::new(),
            },
        }
    }
}

/// Persisted account configuration (secrets are stored in macOS Keychain, never in SQLite).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AccountConfig {
    pub id: String,
    pub email: String,
    pub display_name: Option<String>,
    pub provider: ProviderKind,
    pub auth_kind: AuthKind,
    pub imap: Option<ServerEndpoint>,
    pub smtp: Option<ServerEndpoint>,
    pub oauth_client_id: Option<String>,
    /// Optional custom base URL override (used for mock servers during integration tests).
    pub api_base_url: Option<String>,
    pub sync_enabled: bool,
    pub created_at: DateTime<Utc>,
    pub updated_at: DateTime<Utc>,
}

/// Transient credentials supplied at runtime from macOS Keychain.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", content = "data", rename_all = "snake_case")]
pub enum CredentialPayload {
    OAuth2 {
        access_token: String,
        refresh_token: Option<String>,
        expires_at: Option<DateTime<Utc>>,
        scope: Option<String>,
    },
    Password {
        username: String,
        secret: String,
    },
}

/// Runtime sync status of an account.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "state", content = "detail", rename_all = "snake_case")]
pub enum AccountStatus {
    Idle,
    Syncing,
    AuthRequired,
    Error { message: String },
}
