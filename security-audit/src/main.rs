//! Security-audit CronJob (homelab service/security-audit.yaml): runs
//! cargo-audit against main's foster-server/Cargo.lock, checks upstream
//! watches on crates.io, and POSTs the report to the site's ingest port
//! (stored and served by foster-server/src/security_audit.rs).
//!
//! Exit codes: 0 clean, 1 upload or setup failure, 2 vulnerabilities found. A
//! failed Job is the alert (SecurityAuditFailed pages ntfy), and this log is
//! where the details are.

use serde_json::{json, Value};
use std::path::PathBuf;
use std::process::{Command, ExitCode};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

const REPO: &str = "jaydh/jaydanhoward";
const LOCKFILE: &str = "foster-server/Cargo.lock";
const USER_AGENT: &str = "jaydanhoward-sec-audit/1.0";
/// RUSTSEC-2026-0459 (libsqlite3-sys, C SQLite CVE-2026-119375): Cargo.lock
/// lists it via sqlx-sqlite, but the sqlite feature is off so it is never
/// compiled.
const IGNORED: &[&str] = &["RUSTSEC-2026-0459"];

fn main() -> ExitCode {
    match run() {
        Ok(code) => code,
        Err(e) => {
            eprintln!("security-audit: {e}");
            ExitCode::from(1)
        }
    }
}

fn run() -> Result<ExitCode, String> {
    let site_api = std::env::var("SITE_API_ADDR").map_err(|_| "SITE_API_ADDR is not set")?;
    // Projected ServiceAccount token (audience jaydanhoward-ingest), mounted by
    // the CronJob and rotated by the kubelet. No shared secret.
    let token_file = std::env::var("INGEST_TOKEN_FILE")
        .unwrap_or_else(|_| "/var/run/secrets/jaydanhoward-ingest/token".into());
    let token = std::fs::read_to_string(&token_file)
        .map_err(|e| format!("reading {token_file}: {e}"))?
        .trim()
        .to_string();
    let agent = ureq::AgentBuilder::new()
        .timeout(Duration::from_secs(30))
        .user_agent(USER_AGENT)
        .build();

    let workdir = std::env::temp_dir().join(format!("security-audit-{}", std::process::id()));
    std::fs::create_dir_all(&workdir).map_err(|e| e.to_string())?;
    println!("Fetching {LOCKFILE} from {REPO}...");
    let lock = agent
        .get(&format!(
            "https://raw.githubusercontent.com/{REPO}/main/{LOCKFILE}"
        ))
        .call()
        .map_err(|e| format!("fetching {LOCKFILE}: {e}"))?
        .into_string()
        .map_err(|e| e.to_string())?;
    std::fs::write(workdir.join("Cargo.lock"), lock).map_err(|e| e.to_string())?;

    println!("Running cargo-audit...");
    let result = run_audit(&workdir);

    println!("Checking upstream versions on crates.io...");
    let sqlx_latest = latest_stable(&agent, "sqlx");
    let sqlx_rsa = sqlx_latest
        .as_deref()
        .map(|v| dep_reqs(&agent, "sqlx-core", v, "rsa"))
        .unwrap_or_default();
    let watches = json!([{
        "crate": "sqlx",
        "advisory": "RUSTSEC-2023-0071",
        "watching_for": "stable 0.9 without rsa dep",
        "latest_stable": sqlx_latest,
        "actionable": sqlx_latest.as_deref().is_some_and(|v| v.starts_with("0.9")) && sqlx_rsa.is_empty(),
    }]);

    let report = build_report(&result, watches, now_utc());
    let vulns = report["vulnerabilities"]["list"]
        .as_array()
        .cloned()
        .unwrap_or_default();

    println!("Posting report to {site_api}...");
    match agent
        .post(&site_api)
        .set("Authorization", &format!("Bearer {token}"))
        .send_json(&report)
    {
        Ok(r) if r.status() == 200 => println!("Report uploaded successfully."),
        Ok(r) => return Err(format!("Upload failed with status {}.", r.status())),
        Err(ureq::Error::Status(code, _)) => {
            return Err(format!("Upload failed with status {code}."))
        }
        Err(e) => return Err(format!("Upload failed: {e}")),
    }
    let _ = std::fs::remove_dir_all(&workdir);

    if !vulns.is_empty() {
        println!("{} vulnerable dependencies:", vulns.len());
        for v in &vulns {
            let (a, p) = (&v["advisory"], &v["package"]);
            println!(
                "  {} {} {}: {}",
                a["id"].as_str().unwrap_or("?"),
                p["name"].as_str().unwrap_or("?"),
                p["version"].as_str().unwrap_or("?"),
                a["title"].as_str().unwrap_or("?")
            );
        }
        return Ok(ExitCode::from(2));
    }
    Ok(ExitCode::SUCCESS)
}

/// cargo-audit's JSON report, or `{}` if it produced none. It sits next to
/// this binary in the image.
fn run_audit(workdir: &std::path::Path) -> Value {
    let exe = std::env::current_exe().ok();
    let cargo_audit = exe
        .as_deref()
        .and_then(|p| p.parent())
        .map(|d| d.join("cargo-audit"))
        .filter(|p| p.exists())
        .unwrap_or_else(|| PathBuf::from("cargo-audit"));
    let mut cmd = Command::new(cargo_audit);
    cmd.current_dir(workdir)
        .args(["audit", "--db"])
        .arg(workdir.join("advisory-db"))
        .args(["--json", "--file", "Cargo.lock"]);
    for id in IGNORED {
        cmd.args(["--ignore", id]);
    }
    cmd.output()
        .ok()
        .and_then(|o| serde_json::from_slice(&o.stdout).ok())
        .unwrap_or_else(|| json!({}))
}

fn latest_stable(agent: &ureq::Agent, krate: &str) -> Option<String> {
    let data: Value = agent
        .get(&format!("https://crates.io/api/v1/crates/{krate}/versions"))
        .call()
        .ok()?
        .into_json()
        .ok()?;
    data["versions"]
        .as_array()?
        .iter()
        .filter(|v| v["yanked"] == false)
        .filter_map(|v| v["num"].as_str())
        .find(|n| !n.contains('-'))
        .map(str::to_string)
}

fn dep_reqs(agent: &ureq::Agent, krate: &str, version: &str, dep: &str) -> Vec<String> {
    let data: Option<Value> = agent
        .get(&format!(
            "https://crates.io/api/v1/crates/{krate}/{version}/dependencies"
        ))
        .call()
        .ok()
        .and_then(|r| r.into_json().ok());
    data.as_ref()
        .and_then(|d| d["dependencies"].as_array())
        .map(|deps| {
            deps.iter()
                .filter(|d| d["crate_id"] == dep)
                .filter_map(|d| d["req"].as_str().map(str::to_string))
                .collect()
        })
        .unwrap_or_default()
}

/// The report the site stores, in the same shape the Python version posted.
fn build_report(result: &Value, watches: Value, scanned_at: String) -> Value {
    let vulns = result["vulnerabilities"]["list"]
        .as_array()
        .cloned()
        .unwrap_or_default();
    let warns: Vec<Value> = result["warnings"]
        .as_object()
        .map(|m| {
            m.values()
                .filter_map(Value::as_array)
                .flatten()
                .cloned()
                .collect()
        })
        .unwrap_or_default();
    let or_empty = |v: &Value| if v.is_null() { json!({}) } else { v.clone() };
    json!({
        "scanned_at": scanned_at,
        "database": or_empty(&result["database"]),
        "lockfile": or_empty(&result["lockfile"]),
        "settings": or_empty(&result["settings"]),
        "vulnerabilities": {"found": !vulns.is_empty(), "count": vulns.len(), "list": vulns},
        "warnings": {"unmaintained": warns},
        "upstream_watches": watches,
    })
}

/// Now as `YYYY-MM-DDTHH:MM:SSZ`.
fn now_utc() -> String {
    let secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    format_utc(secs)
}

fn format_utc(secs: u64) -> String {
    let (days, rem) = (secs / 86_400, secs % 86_400);
    // Civil date from days since 1970-01-01 (Howard Hinnant's algorithm).
    let z = days as i64 + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = yoe + era * 400 + i64::from(m <= 2);
    format!(
        "{y:04}-{m:02}-{d:02}T{:02}:{:02}:{:02}Z",
        rem / 3600,
        rem % 3600 / 60,
        rem % 60
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn formats_utc() {
        assert_eq!(format_utc(0), "1970-01-01T00:00:00Z");
        assert_eq!(format_utc(1_798_675_200), "2026-12-31T00:00:00Z");
        assert_eq!(format_utc(951_782_400 + 3661), "2000-02-29T01:01:01Z");
    }

    #[test]
    fn report_has_the_python_shape() {
        let result = json!({
            "database": {"advisory-count": 3},
            "vulnerabilities": {"list": [{"advisory": {"id": "RUSTSEC-1"}}]},
            "warnings": {"unmaintained": [{"kind": "u"}], "yanked": [{"kind": "y"}]}
        });
        let r = build_report(&result, json!([]), "t".into());
        assert_eq!(r["vulnerabilities"]["found"], true);
        assert_eq!(r["vulnerabilities"]["count"], 1);
        assert_eq!(r["warnings"]["unmaintained"].as_array().unwrap().len(), 2);
        assert_eq!(r["lockfile"], json!({}));
        assert_eq!(r["database"]["advisory-count"], 3);
        let empty = build_report(&json!({}), json!([]), "t".into());
        assert_eq!(empty["vulnerabilities"]["found"], false);
    }
}
