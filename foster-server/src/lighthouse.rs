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

/// Unavailable-report line, shared with the loop's fallback in
/// .github/loop/config.sh.
const UNAVAILABLE: &str = "- Lighthouse report unavailable";

/// GET /lighthouse-summary.txt: the latest report as the short markdown
/// summary the agent loop's grooming and digest read (category scores, core
/// metrics, audits losing points). Always 200, with an "unavailable" line
/// when there is no report yet.
pub async fn serve_summary() -> Response {
    let text = tokio::fs::read_to_string(report_path())
        .await
        .ok()
        .and_then(|html| summarize(&html))
        .unwrap_or_else(|| format!("{UNAVAILABLE}\n"));
    (
        [
            (
                axum::http::header::CONTENT_TYPE,
                "text/plain; charset=utf-8",
            ),
            (axum::http::header::CACHE_CONTROL, "no-store"),
        ],
        text,
    )
        .into_response()
}

const MARKER: &str = "window.__LIGHTHOUSE_JSON__ =";
const CATEGORIES: [&str; 4] = ["performance", "accessibility", "best-practices", "seo"];
const METRICS: [&str; 7] = [
    "first-contentful-paint",
    "largest-contentful-paint",
    "total-blocking-time",
    "cumulative-layout-shift",
    "speed-index",
    "interactive",
    "total-byte-weight",
];

/// The summary of a Lighthouse report page (the JSON embedded after
/// `window.__LIGHTHOUSE_JSON__ =`), or None if it has no readable report.
fn summarize(html: &str) -> Option<String> {
    use serde_json::Value;
    use std::fmt::Write;
    let rest = html[html.find(MARKER)? + MARKER.len()..].trim_start();
    let r: Value = serde_json::Deserializer::from_str(rest)
        .into_iter::<Value>()
        .next()?
        .ok()?;
    if !r.is_object() {
        return None;
    }
    let (cats, audits) = (&r["categories"], &r["audits"]);
    let text = |v: &Value| v.as_str().map(str::to_string).unwrap_or_else(|| "?".into());
    let mut out = String::new();
    let _ = writeln!(
        out,
        "Lighthouse ({}, {}):",
        text(&r["configSettings"]["formFactor"]),
        text(&r["fetchTime"])
    );
    for c in CATEGORIES {
        let score = cats[c]["score"]
            .as_f64()
            .map(|s| format!("{}", (s * 100.0).round() as i64))
            .unwrap_or_else(|| "?".into());
        let _ = writeln!(out, "- {c}: {score}");
    }
    out.push_str("Core metrics:\n");
    for m in METRICS {
        let a = &audits[m];
        if a.is_object() {
            let _ = writeln!(
                out,
                "- {m}: {} (score {})",
                text(&a["displayValue"]),
                a["score"]
            );
        }
    }
    // Audits losing points in a category, worst first: the concrete leads.
    let mut losing: Vec<(f64, &str, String, String)> = Vec::new();
    for c in CATEGORIES {
        for aref in cats[c]["auditRefs"]
            .as_array()
            .map(Vec::as_slice)
            .unwrap_or(&[])
        {
            let id = aref["id"].as_str().unwrap_or("");
            let a = &audits[id];
            if aref["weight"].as_f64().unwrap_or(0.0) > 0.0 {
                if let Some(s) = a["score"].as_f64().filter(|s| *s < 0.9) {
                    let title = a["title"].as_str().unwrap_or(id).to_string();
                    let dv = a["displayValue"].as_str().unwrap_or("").to_string();
                    losing.push((s, c, title, dv));
                }
            }
        }
    }
    if !losing.is_empty() {
        losing.sort_by(|a, b| {
            a.0.total_cmp(&b.0)
                .then_with(|| a.1.cmp(b.1))
                .then_with(|| a.2.cmp(&b.2))
        });
        out.push_str("Audits losing points (score < 0.9):\n");
        for (s, c, title, dv) in losing.into_iter().take(15) {
            let dv = if dv.is_empty() {
                String::new()
            } else {
                format!(" ({dv})")
            };
            let _ = writeln!(out, "- [{c}] {title}: score {s}{dv}");
        }
    }
    Some(out)
}

#[cfg(test)]
mod summary_tests {
    use super::summarize;

    #[test]
    fn summarizes_an_embedded_report() {
        let report = serde_json::json!({
            "fetchTime": "2026-12-31T00:00:00Z",
            "configSettings": {"formFactor": "mobile"},
            "categories": {
                "performance": {"score": 0.884, "auditRefs": [
                    {"id": "total-blocking-time", "weight": 30},
                    {"id": "unweighted", "weight": 0}
                ]},
                "accessibility": {"score": 1.0, "auditRefs": [{"id": "heading-order", "weight": 3}]},
                "best-practices": {"score": null, "auditRefs": []},
                "seo": {"score": 1.0, "auditRefs": []}
            },
            "audits": {
                "total-blocking-time": {"title": "Total Blocking Time", "score": 0.4, "displayValue": "410 ms"},
                "heading-order": {"title": "Heading order", "score": 0.0},
                "unweighted": {"title": "Ignored", "score": 0.0},
                "largest-contentful-paint": {"score": 0.9, "displayValue": "1.9 s"}
            }
        });
        let html = format!("<html><script>window.__LIGHTHOUSE_JSON__ = {report};</script>");
        let s = summarize(&html).unwrap();
        assert!(
            s.starts_with("Lighthouse (mobile, 2026-12-31T00:00:00Z):\n"),
            "{s}"
        );
        assert!(
            s.contains("- performance: 88\n- accessibility: 100\n- best-practices: ?\n"),
            "{s}"
        );
        assert!(
            s.contains("- largest-contentful-paint: 1.9 s (score 0.9)\n"),
            "{s}"
        );
        assert!(
            s.contains("- total-blocking-time: 410 ms (score 0.4)\n"),
            "{s}"
        );
        // Worst first; unweighted audits never listed.
        let losing = s
            .split("Audits losing points (score < 0.9):\n")
            .nth(1)
            .unwrap();
        assert_eq!(
            losing,
            "- [accessibility] Heading order: score 0\n- [performance] Total Blocking Time: score 0.4 (410 ms)\n"
        );
    }

    #[test]
    fn no_report_is_none() {
        assert!(summarize("<html>nothing here</html>").is_none());
        assert!(summarize("window.__LIGHTHOUSE_JSON__ = not json").is_none());
    }
}
