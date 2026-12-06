use aethermail_types::{
    CoreError, CoreResult, OAuth2BeginResult, OAuth2TokenResult, ProviderKind, ProviderPreset,
};
use base64::Engine as _;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use chrono::{Duration, Utc};
use serde::Deserialize;
use sha2::{Digest, Sha256};
use url::Url;
use uuid::Uuid;

#[derive(Debug, Deserialize)]
struct TokenEndpointResponse {
    access_token: String,
    refresh_token: Option<String>,
    expires_in: Option<i64>,
    scope: Option<String>,
}

pub fn begin_oauth2_pkce(
    provider: ProviderKind,
    client_id: &str,
    redirect_uri: &str,
    auth_url_override: Option<&str>,
) -> CoreResult<OAuth2BeginResult> {
    if client_id.trim().is_empty() || redirect_uri.trim().is_empty() {
        return Err(CoreError::Validation(
            "client_id and redirect_uri are required".into(),
        ));
    }

    let preset = ProviderPreset::for_provider(provider);
    let base_auth = auth_url_override
        .map(str::to_string)
        .or(preset.oauth_auth_url)
        .ok_or_else(|| {
            CoreError::Validation(format!("provider {provider:?} does not support OAuth2"))
        })?;

    let mut verifier_bytes = Vec::with_capacity(32);
    verifier_bytes.extend_from_slice(Uuid::new_v4().as_bytes());
    verifier_bytes.extend_from_slice(Uuid::new_v4().as_bytes());
    let code_verifier = URL_SAFE_NO_PAD.encode(&verifier_bytes);
    let challenge = URL_SAFE_NO_PAD.encode(Sha256::digest(code_verifier.as_bytes()));
    let state = Uuid::new_v4().to_string();

    let mut url = Url::parse(&base_auth)
        .map_err(|e| CoreError::Validation(format!("invalid oauth auth url: {e}")))?;
    {
        let mut qp = url.query_pairs_mut();
        qp.append_pair("client_id", client_id);
        qp.append_pair("redirect_uri", redirect_uri);
        qp.append_pair("response_type", "code");
        qp.append_pair("scope", &preset.oauth_scopes.join(" "));
        qp.append_pair("state", &state);
        qp.append_pair("code_challenge", &challenge);
        qp.append_pair("code_challenge_method", "S256");
        qp.append_pair("access_type", "offline");
        qp.append_pair("prompt", "consent");
    }

    Ok(OAuth2BeginResult {
        authorization_url: url.to_string(),
        state,
        code_verifier,
    })
}

pub async fn complete_oauth2_pkce(
    client: &reqwest::Client,
    provider: ProviderKind,
    client_id: &str,
    code: &str,
    code_verifier: &str,
    redirect_uri: &str,
    token_url_override: Option<&str>,
) -> CoreResult<OAuth2TokenResult> {
    let preset = ProviderPreset::for_provider(provider);
    let token_url = token_url_override
        .map(str::to_string)
        .or(preset.oauth_token_url)
        .ok_or_else(|| {
            CoreError::Validation(format!("provider {provider:?} does not support OAuth2"))
        })?;

    let resp = client
        .post(&token_url)
        .form(&[
            ("grant_type", "authorization_code"),
            ("client_id", client_id),
            ("code", code),
            ("code_verifier", code_verifier),
            ("redirect_uri", redirect_uri),
        ])
        .send()
        .await
        .map_err(|e| CoreError::Sync(format!("oauth2 token exchange failed: {e}")))?;

    parse_token_response(resp).await
}

pub async fn refresh_oauth2_token(
    client: &reqwest::Client,
    provider: ProviderKind,
    client_id: &str,
    refresh_token: &str,
    token_url_override: Option<&str>,
) -> CoreResult<OAuth2TokenResult> {
    let preset = ProviderPreset::for_provider(provider);
    let token_url = token_url_override
        .map(str::to_string)
        .or(preset.oauth_token_url)
        .ok_or_else(|| {
            CoreError::Validation(format!("provider {provider:?} does not support OAuth2"))
        })?;

    let mut form: Vec<(&str, String)> = vec![
        ("grant_type", "refresh_token".to_string()),
        ("client_id", client_id.to_string()),
        ("refresh_token", refresh_token.to_string()),
    ];
    if !preset.oauth_scopes.is_empty() && provider == ProviderKind::Outlook {
        form.push(("scope", preset.oauth_scopes.join(" ")));
    }

    let resp = client
        .post(&token_url)
        .form(&form)
        .send()
        .await
        .map_err(|e| CoreError::Sync(format!("oauth2 token refresh failed: {e}")))?;

    parse_token_response(resp).await
}

async fn parse_token_response(resp: reqwest::Response) -> CoreResult<OAuth2TokenResult> {
    let status = resp.status();
    if status == reqwest::StatusCode::UNAUTHORIZED || status == reqwest::StatusCode::BAD_REQUEST {
        let body = resp.text().await.unwrap_or_default();
        return Err(CoreError::Auth(format!(
            "OAuth2 token endpoint returned {status}: {body}"
        )));
    }
    if !status.is_success() {
        let body = resp.text().await.unwrap_or_default();
        return Err(CoreError::Sync(format!(
            "OAuth2 token endpoint error {status}: {body}"
        )));
    }

    let parsed: TokenEndpointResponse = resp
        .json()
        .await
        .map_err(|e| CoreError::Sync(format!("invalid OAuth2 token JSON: {e}")))?;

    let expires_at = parsed
        .expires_in
        .map(|sec| Utc::now() + Duration::seconds(sec));

    Ok(OAuth2TokenResult {
        access_token: parsed.access_token,
        refresh_token: parsed.refresh_token,
        expires_at,
        scope: parsed.scope,
    })
}
