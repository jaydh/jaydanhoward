//! Real production model, ported verbatim from
//! `src/routes/lighthouse/post.rs`: an external CI job (see
//! `lighthouse/entrypoint.sh` in the real repo) POSTs a static Lighthouse
//! HTML report to the internal ingest endpoint (`ingest.rs`) every 10 minutes. The
//! site does not audit itself live — that was a PoC-only adaptation for a
//! demo with no CI pipeline of its own.

use axum::extract::Multipart;
use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};

const MAX_FILE_SIZE: usize = 10 * 1024 * 1024;

/// Saves an uploaded report. Only reachable on the internal ingest port,
/// behind ServiceAccount-token auth (see `ingest.rs`).
pub async fn upload_lighthouse_report(mut multipart: Multipart) -> Response {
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
            return (
                StatusCode::PAYLOAD_TOO_LARGE,
                "File size exceeds maximum allowed size of 10MB",
            )
                .into_response();
        }
        file_contents.extend_from_slice(&data);
    }

    // Write to a temp file and rename, so a reader never sees half a report.
    let path = report_path();
    let tmp = format!("{path}.tmp");
    if let Err(e) = std::fs::write(&tmp, &file_contents).and_then(|()| std::fs::rename(&tmp, &path))
    {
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
    let dir = std::env::var("REPORTS_DIR")
        .ok()
        .filter(|d| !d.is_empty())
        .unwrap_or_else(|| {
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
        Ok(body) => (
            [(axum::http::header::CONTENT_TYPE, "text/html; charset=utf-8")],
            body,
        )
            .into_response(),
        Err(_) => StatusCode::NOT_FOUND.into_response(),
    }
}
