//! Real production model, ported near-verbatim from
//! `src/routes/security_audit.rs`: a separate periodic scanner (a small
//! standalone image running `cargo-audit` against this repo's lockfiles —
//! see the real `security-audit/entrypoint.py` and CI milestone 7's
//! `security-audit-image-push` job) POSTs the JSON report to the internal
//! ingest endpoint (`ingest.rs`), authenticated with its ServiceAccount token. This process never runs
//! cargo-audit itself; it only stores and displays the latest report (see
//! `cluster.rs::fetch_security_audit` for the display side).

use axum::extract::State;
use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use sqlx::PgPool;

const MAX_BODY_SIZE: usize = 1024 * 1024;

/// Stores an uploaded report. Only reachable on the internal ingest port,
/// behind ServiceAccount-token auth (see `ingest.rs`).
pub async fn upload_security_audit(
    State(pool): State<PgPool>,
    body: axum::body::Bytes,
) -> Response {
    if body.len() > MAX_BODY_SIZE {
        return (StatusCode::PAYLOAD_TOO_LARGE, "Exceeds 1MB limit").into_response();
    }

    let report: serde_json::Value = match serde_json::from_slice(&body) {
        Ok(v) => v,
        Err(_) => return (StatusCode::BAD_REQUEST, "Invalid JSON").into_response(),
    };

    match sqlx::query("INSERT INTO security_audit (report, uploaded_at) VALUES ($1, NOW())")
        .bind(&report)
        .execute(&pool)
        .await
    {
        Ok(_) => StatusCode::OK.into_response(),
        Err(_) => StatusCode::INTERNAL_SERVER_ERROR.into_response(),
    }
}
