//! Real production model, ported verbatim from
//! `src/routes/lighthouse/post.rs`: an external CI job (see
//! `lighthouse/entrypoint.sh` in the real repo) POSTs a static Lighthouse
//! HTML report to this Basic-Auth-protected endpoint once per deploy. The
//! site does not audit itself live — that was a PoC-only adaptation for a
//! demo with no CI pipeline of its own.

use axum::extract::Multipart;
use axum::http::{header::HeaderMap, StatusCode};
use axum::response::{IntoResponse, Response};
use base64::Engine;
use subtle::ConstantTimeEq;

const MAX_FILE_SIZE: usize = 10 * 1024 * 1024;

#[derive(thiserror::Error, Debug)]
enum LighthouseError {
    #[error("invalid credentials.")]
    InvalidCredentials,
    #[error("feature is disabled")]
    Disabled,
}

fn basic_authentication(headers: &HeaderMap) -> Result<(), LighthouseError> {
    let header_value = headers
        .get("authorization")
        .ok_or(LighthouseError::InvalidCredentials)?;
    let header_str = header_value.to_str().map_err(|_| LighthouseError::InvalidCredentials)?;
    let encoded = header_str
        .strip_prefix("Basic ")
        .ok_or(LighthouseError::InvalidCredentials)?;
    let decoded = base64::engine::general_purpose::STANDARD
        .decode(encoded)
        .map_err(|_| LighthouseError::InvalidCredentials)?;
    let decoded = String::from_utf8(decoded).map_err(|_| LighthouseError::InvalidCredentials)?;

    let mut parts = decoded.splitn(2, ':');
    let username = parts.next().ok_or(LighthouseError::InvalidCredentials)?;
    let password = parts.next().ok_or(LighthouseError::InvalidCredentials)?;

    match std::env::var("LIGHTHOUSE_UPDATE_TOKEN") {
        Ok(val) => {
            let user_ok: bool = username.as_bytes().ct_eq(b"jay").into();
            let pass_ok: bool = password.as_bytes().ct_eq(val.as_bytes()).into();
            if !user_ok || !pass_ok {
                return Err(LighthouseError::InvalidCredentials);
            }
        }
        Err(_) => return Err(LighthouseError::Disabled),
    }

    Ok(())
}

pub async fn upload_lighthouse_report(headers: HeaderMap, mut multipart: Multipart) -> Response {
    match basic_authentication(&headers) {
        Ok(()) => {}
        Err(LighthouseError::Disabled) => return StatusCode::FORBIDDEN.into_response(),
        Err(_) => {
            return (
                StatusCode::UNAUTHORIZED,
                [(
                    axum::http::header::WWW_AUTHENTICATE,
                    axum::http::header::HeaderValue::from_static("Basic realm=\"lighthouse\""),
                )],
            )
                .into_response();
        }
    }

    let mut file_contents: Vec<u8> = Vec::new();
    loop {
        let field = match multipart.next_field().await {
            Ok(Some(f)) => f,
            Ok(None) => break,
            Err(_) => return StatusCode::BAD_REQUEST.into_response(),
        };
        let data = match field.bytes().await {
            Ok(d) => d,
            Err(_) => return StatusCode::BAD_REQUEST.into_response(),
        };
        if file_contents.len() + data.len() > MAX_FILE_SIZE {
            return (StatusCode::PAYLOAD_TOO_LARGE, "File size exceeds maximum allowed size of 10MB")
                .into_response();
        }
        file_contents.extend_from_slice(&data);
    }

    // Write to a temp file and rename, so a reader never sees half a report.
    let path = report_path();
    let tmp = format!("{path}.tmp");
    if let Err(e) = std::fs::write(&tmp, &file_contents).and_then(|()| std::fs::rename(&tmp, &path)) {
        eprintln!("lighthouse: saving the report to {path} failed: {e}");
        return StatusCode::INTERNAL_SERVER_ERROR.into_response();
    }
    StatusCode::OK.into_response()
}

/// Where the uploaded report lives. In the cluster that's `REPORTS_DIR`, a
/// writable volume shared by every replica: the image's /app/static is
/// read-only, and a report written there only existed on the one pod that
/// received the upload. Without it (local `cargo run`), the static dir.
fn report_path() -> String {
    let dir = std::env::var("REPORTS_DIR").ok().filter(|d| !d.is_empty()).unwrap_or_else(|| {
        if std::path::Path::new("/app/static").exists() {
            "/app/static".to_string()
        } else {
            concat!(env!("CARGO_MANIFEST_DIR"), "/static").to_string()
        }
    });
    format!("{dir}/lighthouse.html")
}

/// GET /lighthouse.html: the latest uploaded report, or 404 before the first.
pub async fn serve_report() -> Response {
    match tokio::fs::read(report_path()).await {
        Ok(body) => ([(axum::http::header::CONTENT_TYPE, "text/html; charset=utf-8")], body).into_response(),
        Err(_) => StatusCode::NOT_FOUND.into_response(),
    }
}
