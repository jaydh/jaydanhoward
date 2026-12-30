//! Internal upload API for the in-cluster report jobs: the Lighthouse CronJob
//! (`lighthouse/entrypoint.sh`) and the security audit CronJob
//! (`security-audit/entrypoint.py`).
//!
//! It runs on its own port, [`PORT`], which the Cloudflare tunnel never
//! routes (only 8000 is public), and the homelab network policy admits only
//! the two job pods to it.
//!
//! There's no shared secret. Each job runs as its own ServiceAccount and sends
//! a projected ServiceAccount token (`Authorization: Bearer ...`) whose
//! audience is [`AUDIENCE`]. The kubelet issues it, it expires in minutes, and
//! it's useless anywhere else. The site validates it with a TokenReview
//! against the API server, and each route accepts exactly one ServiceAccount.

use std::time::Duration;

use axum::extract::Request;
use axum::http::{header::AUTHORIZATION, StatusCode};
use axum::middleware::{from_fn, Next};
use axum::response::{IntoResponse, Response};
use axum::routing::post;
use axum::Router;
use k8s_openapi::api::authentication::v1::{TokenReview, TokenReviewSpec, TokenReviewStatus};
use kube::api::{Api, PostParams};
use kube::Client;
use sqlx::PgPool;

use crate::site_middleware::RateLimiter;
use crate::{lighthouse, security_audit};

pub const PORT: u16 = 8002;
/// Audience of the projected tokens (see the CronJobs' serviceAccountToken
/// volumes in the homelab repo). TokenReview rejects tokens minted for
/// anything else, including the default kube-apiserver audience.
pub const AUDIENCE: &str = "jaydanhoward-ingest";
pub const LIGHTHOUSE_SA: &str = "system:serviceaccount:service:jdh-lighthouse";
pub const SECURITY_AUDIT_SA: &str = "system:serviceaccount:service:jdh-security-audit";

fn bearer(req: &Request) -> Option<&str> {
    req.headers()
        .get(AUTHORIZATION)?
        .to_str()
        .ok()?
        .strip_prefix("Bearer ")
        .filter(|t| !t.is_empty())
}

/// Whether a TokenReview result is the `expected` ServiceAccount, with a
/// token minted for [`AUDIENCE`].
fn authorized(status: Option<&TokenReviewStatus>, expected: &str) -> bool {
    let Some(s) = status else { return false };
    s.authenticated == Some(true)
        && s.user.as_ref().and_then(|u| u.username.as_deref()) == Some(expected)
        && s.audiences
            .as_ref()
            .is_some_and(|a| a.iter().any(|x| x == AUDIENCE))
}

async fn review(client: &Client, token: &str) -> Result<Option<TokenReviewStatus>, kube::Error> {
    let review = TokenReview {
        spec: TokenReviewSpec {
            token: Some(token.to_owned()),
            audiences: Some(vec![AUDIENCE.to_owned()]),
        },
        ..Default::default()
    };
    let api: Api<TokenReview> = Api::all(client.clone());
    Ok(api.create(&PostParams::default(), &review).await?.status)
}

async fn require(client: Client, expected: &'static str, req: Request, next: Next) -> Response {
    let Some(token) = bearer(&req) else {
        return StatusCode::UNAUTHORIZED.into_response();
    };
    match review(&client, token).await {
        Ok(status) if authorized(status.as_ref(), expected) => next.run(req).await,
        Ok(_) => StatusCode::UNAUTHORIZED.into_response(),
        Err(e) => {
            eprintln!("ingest: TokenReview failed: {e}");
            StatusCode::SERVICE_UNAVAILABLE.into_response()
        }
    }
}

/// Routes for the internal listener. Requests are rate limited (5/min per
/// route) before the TokenReview, so a flood can't hammer the API server.
pub fn router(client: Client, pool: PgPool) -> Router {
    let limiter = RateLimiter::new(5, Duration::from_secs(60));
    let route = |expected: &'static str| {
        let client = client.clone();
        let limiter = limiter.clone();
        (
            from_fn(move |req, next| {
                let limiter = limiter.clone();
                async move { limiter.check_middleware(req, next).await }
            }),
            from_fn(move |req, next| require(client.clone(), expected, req, next)),
        )
    };
    let (lh_limit, lh_auth) = route(LIGHTHOUSE_SA);
    let (sa_limit, sa_auth) = route(SECURITY_AUDIT_SA);
    Router::new()
        .route(
            "/api/lighthouse",
            post(lighthouse::upload_lighthouse_report)
                .layer(lh_auth)
                .layer(lh_limit),
        )
        .route(
            "/api/security-audit",
            post(security_audit::upload_security_audit)
                .layer(sa_auth)
                .layer(sa_limit)
                .with_state(pool),
        )
}

#[cfg(test)]
mod tests {
    use super::*;
    use k8s_openapi::api::authentication::v1::UserInfo;

    fn status(authenticated: bool, user: &str, audiences: &[&str]) -> TokenReviewStatus {
        TokenReviewStatus {
            authenticated: Some(authenticated),
            user: Some(UserInfo {
                username: Some(user.to_owned()),
                ..Default::default()
            }),
            audiences: Some(audiences.iter().map(|s| (*s).to_owned()).collect()),
            ..Default::default()
        }
    }

    #[test]
    fn accepts_the_expected_service_account() {
        assert!(authorized(
            Some(&status(true, LIGHTHOUSE_SA, &[AUDIENCE])),
            LIGHTHOUSE_SA
        ));
    }

    #[test]
    fn rejects_the_other_job() {
        assert!(!authorized(
            Some(&status(true, SECURITY_AUDIT_SA, &[AUDIENCE])),
            LIGHTHOUSE_SA
        ));
    }

    #[test]
    fn rejects_unauthenticated_and_wrong_audience() {
        assert!(!authorized(
            Some(&status(false, LIGHTHOUSE_SA, &[AUDIENCE])),
            LIGHTHOUSE_SA
        ));
        assert!(!authorized(
            Some(&status(
                true,
                LIGHTHOUSE_SA,
                &["https://kubernetes.default.svc"]
            )),
            LIGHTHOUSE_SA
        ));
        assert!(!authorized(None, LIGHTHOUSE_SA));
    }
}
