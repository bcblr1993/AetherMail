use std::time::Duration;

use aethermail_types::{CoreError, CoreResult};
use reqwest::StatusCode;

use crate::RetryPolicy;

pub async fn send_with_retry<F, Fut>(
    policy: &RetryPolicy,
    mut build_req: F,
) -> CoreResult<reqwest::Response>
where
    F: FnMut() -> Fut,
    Fut: std::future::Future<Output = Result<reqwest::Response, reqwest::Error>>,
{
    let attempts = policy.max_attempts.max(1);
    let mut backoff_ms = policy.initial_backoff_ms.max(1);

    for attempt in 0..attempts {
        match build_req().await {
            Ok(resp) => {
                let status = resp.status();
                if status == StatusCode::UNAUTHORIZED {
                    let body = resp.text().await.unwrap_or_default();
                    return Err(CoreError::Auth(format!("HTTP 401 unauthorized: {body}")));
                }
                if (status == StatusCode::TOO_MANY_REQUESTS || status.is_server_error())
                    && attempt + 1 < attempts
                {
                    tokio::time::sleep(Duration::from_millis(backoff_ms)).await;
                    backoff_ms = (backoff_ms * 2).min(policy.max_backoff_ms.max(backoff_ms));
                    continue;
                }
                if !status.is_success() {
                    let body = resp.text().await.unwrap_or_default();
                    return Err(CoreError::Sync(format!("HTTP {status}: {body}")));
                }
                return Ok(resp);
            }
            Err(err) => {
                if attempt + 1 < attempts {
                    tokio::time::sleep(Duration::from_millis(backoff_ms)).await;
                    backoff_ms = (backoff_ms * 2).min(policy.max_backoff_ms.max(backoff_ms));
                    continue;
                }
                return Err(CoreError::Sync(format!("HTTP transport error: {err}")));
            }
        }
    }

    Err(CoreError::Sync("exhausted HTTP retry attempts".into()))
}
