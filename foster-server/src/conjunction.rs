//! Real conjunction screening — Hoots altitude-band pre-filter, true SGP4
//! propagation, 288-step/5-minute rolling-24h window scan, ternary-search
//! TCA refinement, rayon-parallelized pair scanning. Ported near-verbatim
//! from the real `src/components/conjunction.rs`'s `screening` module (the
//! scientific core is what makes results real, per the migration plan).
//!
//! Deliberately NOT ported: the distributed chunk-claiming work queue
//! (`conjunction_chunks`, `FOR UPDATE SKIP LOCKED`) that lets multiple
//! replicas split the N² pair space without double-counting. This is a
//! single-process screening pass — correct and complete for one replica.
//! If/when the production Deployment's 3 replicas need to split the work
//! (rather than only one of them ever handling a screening request), the
//! chunk-claiming machinery is the piece to port next; it doesn't change
//! the correctness of the algorithm itself, only horizontal coordination.

use rayon::prelude::*;
use serde::Serialize;
use serde_json::Value;
use sgp4::{Constants, Elements};
use sqlx::PgPool;
use std::sync::Arc;
use std::time::SystemTime;
use tokio::sync::Mutex;

const MU: f64 = 398_600.441_8;
const EARTH_RADIUS: f64 = 6_371.0;
const J2000_UNIX_MS: f64 = 946_728_000_000.0;
const STEP_MINUTES: f64 = 5.0;
const STEPS: usize = 288;
const STEP_MS: f64 = STEP_MINUTES * 60_000.0;
const MISS_THRESHOLD_KM: f64 = 10.0;
/// Pairs closing slower than this (10 m/s) are docked or flying together
/// (the ISS and its Poisk module, a fresh launch's train), not conjunctions.
const CO_MOVING_KM_S: f32 = 0.01;
/// Screen automatically once the newest saved screening is this old.
const AUTO_SCREEN_AFTER: std::time::Duration = std::time::Duration::from_secs(24 * 3600);
/// How often each replica checks the age and re-reads the newest screening.
const AUTO_CHECK_EVERY: std::time::Duration = std::time::Duration::from_secs(60);
/// group_name of the row that claims an automatic run (on the one-running
/// unique index from migration 0003); deleted when the run ends.
const AUTO_CLAIM_GROUP: &str = "auto-claim";
const HOOTS_BUFFER_KM: f64 = 30.0;
const TLE_GROUPS: [&str; 3] = ["stations", "gps-ops", "geo"];
/// CelesTrak updates a group every 2 hours and answers a repeat download of
/// an unchanged one with a 403, so a cached group younger than this is used
/// without asking.
const TLE_FRESH_FOR: chrono::TimeDelta = chrono::TimeDelta::hours(2);
/// The oldest cached group still worth screening when a download is refused
/// or fails.
const TLE_MAX_AGE: chrono::TimeDelta = chrono::TimeDelta::days(3);

#[derive(Clone, Serialize)]
#[serde(tag = "status", rename_all = "lowercase")]
pub enum Screening {
    Idle,
    Running,
    Complete {
        total_pairs: usize,
        pairs_after_hoots: usize,
        events_found: usize,
        elapsed_ms: u64,
        events: Vec<ConjunctionEventOut>,
    },
    Failed {
        error: String,
    },
}

#[derive(Clone, Serialize)]
pub struct ConjunctionEventOut {
    pub sat_a: String,
    pub sat_b: String,
    pub tca_unix_ms: f64,
    pub miss_distance_km: f32,
    pub rel_velocity_km_s: f32,
}

pub type ScreeningState = Arc<Mutex<Screening>>;

pub fn initial_state() -> ScreeningState {
    Arc::new(Mutex::new(Screening::Idle))
}

#[derive(Clone)]
pub struct ConjunctionAppState {
    pub screening: ScreeningState,
    pub pool: PgPool,
    /// The newest completed screening in Postgres, re-read every minute so
    /// every replica shows the same results whichever one ran them.
    pub last: Arc<tokio::sync::RwLock<Value>>,
}

fn altitude_band(line2: &str) -> (f64, f64) {
    let e: f64 = line2
        .get(26..33)
        .map(|s| format!("0.{}", s.trim()))
        .and_then(|s| s.parse().ok())
        .unwrap_or(0.0);
    let n_rev_per_day: f64 = line2
        .get(52..63)
        .and_then(|s| s.trim().parse().ok())
        .unwrap_or(15.0);
    let n_rad_s = n_rev_per_day * 2.0 * std::f64::consts::PI / 86_400.0;
    let a = (MU / (n_rad_s * n_rad_s)).cbrt();
    (a * (1.0 - e) - EARTH_RADIUS, a * (1.0 + e) - EARTH_RADIUS)
}

fn hoots_pass(line2_a: &str, line2_b: &str) -> bool {
    if line2_a.len() < 63 || line2_b.len() < 63 {
        return false;
    }
    let (peri_a, apo_a) = altitude_band(line2_a);
    let (peri_b, apo_b) = altitude_band(line2_b);
    peri_a <= apo_b + HOOTS_BUFFER_KM && peri_b <= apo_a + HOOTS_BUFFER_KM
}

pub struct SatProp {
    pub name: String,
    constants: Constants,
    epoch_j2000_years: f64,
    pub line2: String,
}

unsafe impl Send for SatProp {}
unsafe impl Sync for SatProp {}

impl SatProp {
    pub fn new(name: &str, line1: &str, line2: &str) -> Option<Self> {
        let elements =
            Elements::from_tle(Some(name.to_string()), line1.as_bytes(), line2.as_bytes()).ok()?;
        let constants = Constants::from_elements(&elements).ok()?;
        Some(Self {
            name: name.to_string(),
            constants,
            epoch_j2000_years: elements.epoch(),
            line2: line2.to_string(),
        })
    }

    fn eci_pos(&self, time_unix_ms: f64) -> Option<[f64; 3]> {
        let minutes_j2000 = (time_unix_ms - J2000_UNIX_MS) / 60_000.0;
        let epoch_minutes = self.epoch_j2000_years * 365.25 * 24.0 * 60.0;
        let tsince = minutes_j2000 - epoch_minutes;
        self.constants
            .propagate(sgp4::MinutesSinceEpoch(tsince))
            .ok()
            .map(|p| p.position)
    }
}

#[inline]
fn dist(a: &[f64; 3], b: &[f64; 3]) -> f64 {
    let dx = a[0] - b[0];
    let dy = a[1] - b[1];
    let dz = a[2] - b[2];
    (dx * dx + dy * dy + dz * dz).sqrt()
}

fn find_tca(a: &SatProp, b: &SatProp, mut lo: f64, mut hi: f64) -> f64 {
    for _ in 0..24 {
        let m1 = lo + (hi - lo) / 3.0;
        let m2 = hi - (hi - lo) / 3.0;
        let d1 = match (a.eci_pos(m1), b.eci_pos(m1)) {
            (Some(pa), Some(pb)) => dist(&pa, &pb),
            _ => f64::MAX,
        };
        let d2 = match (a.eci_pos(m2), b.eci_pos(m2)) {
            (Some(pa), Some(pb)) => dist(&pa, &pb),
            _ => f64::MAX,
        };
        if d1 < d2 {
            hi = m2
        } else {
            lo = m1
        }
    }
    (lo + hi) / 2.0
}

fn propagate_pair(pa: &SatProp, pb: &SatProp, now_unix_ms: f64) -> Vec<ConjunctionEventOut> {
    let mut pos_a = Vec::with_capacity(STEPS);
    let mut pos_b = Vec::with_capacity(STEPS);
    for i in 0..STEPS {
        let t = now_unix_ms + i as f64 * STEP_MS;
        match (pa.eci_pos(t), pb.eci_pos(t)) {
            (Some(a), Some(b)) => {
                pos_a.push(a);
                pos_b.push(b);
            }
            _ => {
                pos_a.push([f64::MAX, 0.0, 0.0]);
                pos_b.push([f64::MAX, 0.0, 0.0]);
            }
        }
    }
    let dists: Vec<f64> = pos_a
        .iter()
        .zip(pos_b.iter())
        .map(|(a, b)| dist(a, b))
        .collect();
    let mut events = Vec::new();

    for i in 1..dists.len().saturating_sub(1) {
        if dists[i] < MISS_THRESHOLD_KM && dists[i] <= dists[i - 1] && dists[i] <= dists[i + 1] {
            let t_lo = now_unix_ms + (i as f64 - 1.0) * STEP_MS;
            let t_hi = now_unix_ms + (i as f64 + 1.0) * STEP_MS;
            let tca_ms = find_tca(pa, pb, t_lo, t_hi);
            let (tca_a, tca_b) = match (pa.eci_pos(tca_ms), pb.eci_pos(tca_ms)) {
                (Some(a), Some(b)) => (a, b),
                _ => continue,
            };
            let miss_km = dist(&tca_a, &tca_b) as f32;

            const DT_MS: f64 = 30_000.0;
            let rel_vel = match (
                pa.eci_pos(tca_ms + DT_MS),
                pb.eci_pos(tca_ms + DT_MS),
                pa.eci_pos(tca_ms - DT_MS),
                pb.eci_pos(tca_ms - DT_MS),
            ) {
                (Some(a1), Some(b1), Some(a0), Some(b0)) => {
                    let vx = ((a1[0] - b1[0]) - (a0[0] - b0[0])) / (2.0 * DT_MS / 1000.0);
                    let vy = ((a1[1] - b1[1]) - (a0[1] - b0[1])) / (2.0 * DT_MS / 1000.0);
                    let vz = ((a1[2] - b1[2]) - (a0[2] - b0[2])) / (2.0 * DT_MS / 1000.0);
                    (vx * vx + vy * vy + vz * vz).sqrt() as f32
                }
                _ => 0.0,
            };

            if rel_vel < CO_MOVING_KM_S {
                continue;
            }
            events.push(ConjunctionEventOut {
                sat_a: pa.name.clone(),
                sat_b: pb.name.clone(),
                tca_unix_ms: tca_ms,
                miss_distance_km: miss_km,
                rel_velocity_km_s: rel_vel,
            });
        }
    }
    events
}

/// Name, line 1, line 2.
type Tle = (String, String, String);

/// The TLEs in a CelesTrak response; empty for its plain-text 403 notice or
/// any other body that isn't TLE data.
fn parse_tles(body: &str) -> Vec<Tle> {
    body.lines()
        .collect::<Vec<_>>()
        .chunks(3)
        .filter(|c| c.len() == 3 && c[1].starts_with("1 ") && c[2].starts_with("2 "))
        .map(|c| (c[0].trim().to_string(), c[1].to_string(), c[2].to_string()))
        .collect()
}

async fn download_tle_group(group: &str) -> Vec<Tle> {
    let url = format!("https://celestrak.org/NORAD/elements/gp.php?GROUP={group}&FORMAT=tle");
    let response = async {
        reqwest::Client::builder()
            .user_agent("Mozilla/5.0 (compatible; jaydanhoward-foster-migration)")
            .timeout(std::time::Duration::from_secs(30))
            .build()?
            .get(&url)
            .send()
            .await?
            .error_for_status()?
            .text()
            .await
    };
    match response.await {
        Ok(body) => parse_tles(&body),
        Err(e) => {
            eprintln!("conjunction: TLE download for {group} failed: {e}");
            Vec::new()
        }
    }
}

/// Whether a group cached `age` ago needs downloading again.
fn needs_download(age: Option<chrono::TimeDelta>) -> bool {
    age.is_none_or(|a| a >= TLE_FRESH_FOR)
}

/// A group's TLEs, from `tle_cache` while fresh, else downloaded and cached.
/// A failed download falls back to the cache up to TLE_MAX_AGE old. The
/// `conjunction:` prefix keeps these rows (with names) apart from the
/// satellite globe's.
async fn tle_group(pool: &PgPool, group: &str) -> Option<Vec<Tle>> {
    let key = format!("conjunction:{group}");
    let row: Option<(Value, chrono::DateTime<chrono::Utc>)> =
        sqlx::query_as("SELECT satellites, fetched_at FROM tle_cache WHERE group_name = $1")
            .bind(&key)
            .fetch_optional(pool)
            .await
            .ok()
            .flatten();
    let cached = row.and_then(|(json, at)| {
        let tles: Vec<Tle> = serde_json::from_value(json).ok()?;
        Some((tles, chrono::Utc::now() - at))
    });
    if needs_download(cached.as_ref().map(|(_, age)| *age)) {
        let tles = download_tle_group(group).await;
        if !tles.is_empty() {
            let _ = sqlx::query(
                "INSERT INTO tle_cache (group_name, satellites, fetched_at) VALUES ($1, $2, NOW())
                 ON CONFLICT (group_name) DO UPDATE SET satellites = EXCLUDED.satellites, fetched_at = EXCLUDED.fetched_at",
            )
            .bind(&key)
            .bind(serde_json::json!(tles))
            .execute(pool)
            .await;
            return Some(tles);
        }
    }
    cached
        .filter(|(_, age)| *age < TLE_MAX_AGE)
        .map(|(tles, _)| tles)
}

/// Real screening pass: takes real TLEs (stations + gps-ops + geo), applies the Hoots pre-filter, then
/// rayon-parallel SGP4-propagates every surviving pair over a real 24h/5min
/// window with ternary-search TCA refinement. Persists to the real
/// conjunction_screenings/conjunction_events tables (single-process; see
/// module doc comment on the deferred distributed chunk-claiming).
fn run_screening_blocking(pool: PgPool, tles: Vec<Tle>) -> Screening {
    let started = SystemTime::now();

    let props: Vec<Option<SatProp>> = tles
        .iter()
        .map(|(n, l1, l2)| SatProp::new(n, l1, l2))
        .collect();
    let n = props.len();
    let total_pairs: usize = (0..n).map(|i| n.saturating_sub(i + 1)).sum();
    let now_unix_ms = started
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as f64;

    // Single pass per anchor: count Hoots-surviving pairs and collect any
    // real close-approach events from those pairs, together.
    let per_anchor: Vec<(usize, Vec<ConjunctionEventOut>)> = (0..n)
        .into_par_iter()
        .map(|i| {
            let Some(pa) = &props[i] else {
                return (0, Vec::new());
            };
            let mut hoots_count = 0usize;
            let mut events = Vec::new();
            for pb in props.iter().skip(i + 1) {
                let Some(pb) = pb else { continue };
                if !hoots_pass(&pa.line2, &pb.line2) {
                    continue;
                }
                hoots_count += 1;
                events.extend(propagate_pair(pa, pb, now_unix_ms));
            }
            (hoots_count, events)
        })
        .collect();

    let pairs_after_hoots: usize = per_anchor.iter().map(|(c, _)| c).sum();
    let events: Vec<ConjunctionEventOut> = per_anchor.into_iter().flat_map(|(_, e)| e).collect();

    let elapsed_ms = started.elapsed().unwrap_or_default().as_millis() as u64;

    // Persist to the real schema (blocking call already off the async
    // runtime worker thread here, so a small nested block_on is fine —
    // same reasoning as cluster.rs/visitors.rs).
    let events_for_db = events.clone();
    tokio::task::block_in_place(|| {
        tokio::runtime::Handle::current().block_on(async {
            let hostname = std::env::var("HOSTNAME").unwrap_or_else(|_| "local-dev".to_string());
            let screening_id: Result<i64, sqlx::Error> = sqlx::query_scalar(
                "INSERT INTO conjunction_screenings (group_name, status, completed_at, total_pairs, pairs_after_hoots, events_found, elapsed_ms, calculated_by)
                 VALUES ($1, 'complete', NOW(), $2, $3, $4, $5, $6) RETURNING id",
            )
            .bind("stations+gps-ops+geo")
            .bind(total_pairs as i64)
            .bind(pairs_after_hoots as i64)
            .bind(events_for_db.len() as i32)
            .bind(elapsed_ms as i64)
            .bind(&hostname)
            .fetch_one(&pool)
            .await;

            if let Ok(id) = screening_id {
                for e in &events_for_db {
                    let _ = sqlx::query(
                        "INSERT INTO conjunction_events (screening_id, sat_a, sat_b, tca_unix_ms, miss_distance_km, rel_velocity_km_s)
                         VALUES ($1, $2, $3, $4, $5, $6)",
                    )
                    .bind(id)
                    .bind(&e.sat_a)
                    .bind(&e.sat_b)
                    .bind(e.tca_unix_ms)
                    .bind(e.miss_distance_km)
                    .bind(e.rel_velocity_km_s)
                    .execute(&pool)
                    .await;
                }
            }
        })
    });

    Screening::Complete {
        total_pairs,
        pairs_after_hoots,
        events_found: events.len(),
        elapsed_ms,
        events,
    }
}

/// Kick off a screening pass in the background, unless one is already
/// running. Called from the "conjunction" machine's `start` reducer.
pub fn start(state: &ConjunctionAppState) {
    let state = state.clone();
    tokio::spawn(async move { run(&state).await });
}

/// Run one screening pass in this process (unless one already is), then
/// re-read the newest result so this replica shows it straight away.
async fn run(state: &ConjunctionAppState) {
    {
        let mut s = state.screening.lock().await;
        if matches!(*s, Screening::Running) {
            return;
        }
        *s = Screening::Running;
    }
    let result = screen(&state.pool).await;
    *state.screening.lock().await = result;
    *state.last.write().await = latest_from_db(&state.pool).await;
}

/// Gather every group's TLEs and screen them. A missing group fails the
/// pass rather than saving a partial result over the last complete one.
async fn screen(pool: &PgPool) -> Screening {
    let mut tles = Vec::new();
    for group in TLE_GROUPS {
        let Some(group_tles) = tle_group(pool, group).await else {
            return Screening::Failed {
                error: "TLE fetch failed".to_string(),
            };
        };
        tles.extend(group_tles);
    }
    let pool = pool.clone();
    tokio::task::spawn_blocking(move || run_screening_blocking(pool, tles))
        .await
        .unwrap_or_else(|e| Screening::Failed {
            error: e.to_string(),
        })
}

/// Every minute: re-read the newest screening (so a run on any replica
/// shows everywhere), and if it is over a day old, screen again; one
/// replica wins the claim row, the others skip.
pub fn spawn_auto_screening(state: ConjunctionAppState) {
    tokio::spawn(async move {
        let mut ticker = tokio::time::interval(AUTO_CHECK_EVERY);
        loop {
            ticker.tick().await;
            *state.last.write().await = latest_from_db(&state.pool).await;
            let age: Option<f64> = sqlx::query_scalar(
                "SELECT EXTRACT(EPOCH FROM NOW() - MAX(completed_at))::float8 FROM conjunction_screenings WHERE status = 'complete'",
            )
            .fetch_one(&state.pool)
            .await
            .ok()
            .flatten();
            if !needs_auto_screen(age) {
                continue;
            }
            // A claim left by a failed run, or a pod that died mid-run, stops
            // blocking after 2h.
            let _ = sqlx::query(
                "DELETE FROM conjunction_screenings WHERE group_name = $1 AND status = 'running' AND started_at < NOW() - INTERVAL '2 hours'",
            )
            .bind(AUTO_CLAIM_GROUP)
            .execute(&state.pool)
            .await;
            let hostname = std::env::var("HOSTNAME").unwrap_or_else(|_| "local-dev".to_string());
            let claim: Option<i64> = sqlx::query_scalar(
                "INSERT INTO conjunction_screenings (group_name, status, calculated_by) VALUES ($1, 'running', $2) ON CONFLICT DO NOTHING RETURNING id",
            )
            .bind(AUTO_CLAIM_GROUP)
            .bind(&hostname)
            .fetch_optional(&state.pool)
            .await
            .ok()
            .flatten();
            let Some(claim) = claim else { continue };
            run(&state).await;
            // Keep the claim after a failure, so no replica asks CelesTrak
            // again every minute.
            if matches!(*state.screening.lock().await, Screening::Failed { .. }) {
                continue;
            }
            let _ = sqlx::query("DELETE FROM conjunction_screenings WHERE id = $1")
                .bind(claim)
                .execute(&state.pool)
                .await;
        }
    });
}

/// Whether the newest completed screening (`age_secs` old, None if there is
/// none) is stale enough to screen again.
fn needs_auto_screen(age_secs: Option<f64>) -> bool {
    age_secs.is_none_or(|a| a > AUTO_SCREEN_AFTER.as_secs_f64())
}

/// Current screening as JSON (`{"status": …}`): a pass running or failed in
/// this process, otherwise the newest completed one from Postgres.
pub async fn current(state: &ConjunctionAppState) -> Value {
    let current = state.screening.lock().await.clone();
    if matches!(current, Screening::Running | Screening::Failed { .. }) {
        return serde_json::to_value(current)
            .unwrap_or_else(|_| serde_json::json!({ "status": "idle" }));
    }
    let last = state.last.read().await.clone();
    if last["status"] == "complete" {
        return last;
    }
    serde_json::to_value(current).unwrap_or_else(|_| serde_json::json!({ "status": "idle" }))
}

/// Display model for the conjunction card (whole context — the machine's
/// reducers replace it, so `busy` is present only while running, which is
/// what `fx-bind-attr="disabled=ctx:busy"` keys off).
pub fn screening_view(v: &Value) -> Value {
    let status = v["status"].as_str().unwrap_or("idle");
    let stats = match status {
        "complete" => format!(
            "{} events found across {} pairs (of {} total) in {}ms",
            v["events_found"], v["pairs_after_hoots"], v["total_pairs"], v["elapsed_ms"],
        ),
        "failed" => v["error"].as_str().unwrap_or("failed").to_string(),
        _ => String::new(),
    };
    // One table row per event, closest first, capped: the whole context is
    // re-sent every 2s while someone watches.
    let mut sorted: Vec<&Value> = v["events"]
        .as_array()
        .map(|a| a.iter().filter(|e| !co_moving(e)).collect())
        .unwrap_or_default();
    sorted.sort_by(|a, b| {
        let miss = |e: &Value| e["miss_distance_km"].as_f64().unwrap_or(f64::MAX);
        miss(a).total_cmp(&miss(b))
    });
    let events: Vec<Value> = sorted.into_iter().take(MAX_ROWS).map(event_row).collect();
    let mut view = serde_json::json!({ "status": status, "stats": stats, "events": events });
    if status == "running" {
        view["busy"] = Value::String(String::new());
    }
    view
}

/// A stored event from before CO_MOVING_KM_S was applied at screening time.
fn co_moving(e: &Value) -> bool {
    e["rel_velocity_km_s"]
        .as_f64()
        .is_some_and(|v| v < f64::from(CO_MOVING_KM_S))
}

/// Most events shown in the table.
const MAX_ROWS: usize = 50;

/// A table row: preformatted cells plus a risk level for styling
/// (`high` under 1 km, `elevated` under 5 km, else `low`).
fn event_row(e: &Value) -> Value {
    let miss = e["miss_distance_km"].as_f64().unwrap_or(0.0);
    let tca = e["tca_unix_ms"]
        .as_f64()
        .and_then(|ms| chrono::DateTime::from_timestamp_millis(ms as i64))
        .map(|t| t.format("%b %d %H:%M:%S UTC").to_string())
        .unwrap_or_else(|| "—".to_string());
    let vel = e["rel_velocity_km_s"]
        .as_f64()
        .map(|v| format!("{v:.2}"))
        .unwrap_or_else(|| "—".to_string());
    let risk = if miss < 1.0 {
        "high"
    } else if miss < 5.0 {
        "elevated"
    } else {
        "low"
    };
    serde_json::json!({
        "tca": tca,
        "sat_a": e["sat_a"].as_str().unwrap_or(""),
        "sat_b": e["sat_b"].as_str().unwrap_or(""),
        "miss": format!("{miss:.2}"),
        "vel": vel,
        "risk": risk,
    })
}

/// Real, previously-completed screenings from the DB (for initial page load
/// before anyone clicks "Screen").
pub async fn latest_from_db(pool: &PgPool) -> Value {
    let row = sqlx::query(
        "SELECT id, total_pairs, pairs_after_hoots, events_found, elapsed_ms FROM conjunction_screenings
         WHERE status = 'complete' ORDER BY id DESC LIMIT 1",
    )
    .fetch_optional(pool)
    .await
    .ok()
    .flatten();

    match row {
        Some(r) => {
            use sqlx::Row;
            let id: i64 = r.try_get("id").unwrap_or(0);
            let events = sqlx::query("SELECT sat_a, sat_b, tca_unix_ms, miss_distance_km, rel_velocity_km_s FROM conjunction_events WHERE screening_id = $1 AND rel_velocity_km_s >= $2 ORDER BY miss_distance_km LIMIT 50")
                .bind(id)
                .bind(CO_MOVING_KM_S)
                .fetch_all(pool)
                .await
                .unwrap_or_default();
            let events: Vec<Value> = events
                .iter()
                .map(|e| {
                    serde_json::json!({
                        "sat_a": e.try_get::<String,_>("sat_a").unwrap_or_default(),
                        "sat_b": e.try_get::<String,_>("sat_b").unwrap_or_default(),
                        "miss_distance_km": e.try_get::<f32,_>("miss_distance_km").unwrap_or(0.0),
                        "tca_unix_ms": e.try_get::<f64,_>("tca_unix_ms").ok(),
                        "rel_velocity_km_s": e.try_get::<f32,_>("rel_velocity_km_s").ok(),
                    })
                })
                .collect();
            serde_json::json!({
                "status": "complete",
                "total_pairs": r.try_get::<i64,_>("total_pairs").unwrap_or(0),
                "pairs_after_hoots": r.try_get::<i64,_>("pairs_after_hoots").unwrap_or(0),
                "events_found": r.try_get::<i32,_>("events_found").unwrap_or(0),
                "elapsed_ms": r.try_get::<i64,_>("elapsed_ms").unwrap_or(0),
                "events": events,
            })
        }
        None => serde_json::json!({ "status": "idle" }),
    }
}

#[cfg(test)]
mod view_tests {
    use super::*;

    #[test]
    fn events_become_sorted_table_rows() {
        let v = serde_json::json!({
            "status": "complete", "events_found": 3, "pairs_after_hoots": 9,
            "total_pairs": 99, "elapsed_ms": 5,
            "events": [
                {"sat_a": "A", "sat_b": "B", "miss_distance_km": 7.5, "tca_unix_ms": 1_798_675_200_000.0, "rel_velocity_km_s": 11.234},
                {"sat_a": "C", "sat_b": "D", "miss_distance_km": 0.42},
                {"sat_a": "E", "sat_b": "F", "miss_distance_km": 3.0},
            ],
        });
        let rows = screening_view(&v)["events"].as_array().unwrap().clone();
        let col = |k: &str| {
            rows.iter()
                .map(|r| r[k].as_str().unwrap().to_string())
                .collect::<Vec<_>>()
        };
        assert_eq!(col("sat_a"), ["C", "E", "A"]);
        assert_eq!(col("risk"), ["high", "elevated", "low"]);
        assert_eq!(col("miss"), ["0.42", "3.00", "7.50"]);
        assert_eq!(rows[2]["tca"], "Dec 31 00:00:00 UTC");
        assert_eq!(rows[2]["vel"], "11.23");
        assert_eq!(rows[0]["tca"], "—");
    }

    #[test]
    fn co_moving_pairs_are_dropped() {
        let v = serde_json::json!({"status": "complete", "events": [
            {"sat_a": "ISS (ZARYA)", "sat_b": "POISK", "miss_distance_km": 0.0, "rel_velocity_km_s": 0.0},
            {"sat_a": "A", "sat_b": "B", "miss_distance_km": 4.0, "rel_velocity_km_s": 9.1},
        ]});
        let rows = screening_view(&v)["events"].as_array().unwrap().clone();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0]["sat_a"], "A");
    }

    #[test]
    fn auto_screen_when_stale_or_never() {
        assert!(needs_auto_screen(None));
        assert!(needs_auto_screen(Some(25.0 * 3600.0)));
        assert!(!needs_auto_screen(Some(3600.0)));
    }

    #[test]
    fn refusal_notice_is_not_tle_data() {
        let notice = "GP data has not updated since your last successful\n\
                      download of GROUP=stations.\n\
                      Data is updated once every 2 hours.\n";
        assert!(parse_tles(notice).is_empty());
        let tles = parse_tles("ISS (ZARYA)     \r\n1 25544U\r\n2 25544 \r\n");
        assert_eq!(tles.len(), 1);
        assert_eq!(tles[0].0, "ISS (ZARYA)");
    }

    #[test]
    fn cached_tles_are_reused_while_fresh() {
        assert!(needs_download(None));
        assert!(!needs_download(Some(chrono::TimeDelta::minutes(5))));
        assert!(needs_download(Some(chrono::TimeDelta::hours(3))));
    }

    #[test]
    fn rows_are_capped() {
        let events: Vec<Value> = (0..80)
            .map(|i| serde_json::json!({"sat_a": "A", "sat_b": "B", "miss_distance_km": f64::from(i) / 10.0}))
            .collect();
        let v = serde_json::json!({"status": "running", "events": events});
        assert_eq!(
            screening_view(&v)["events"].as_array().unwrap().len(),
            MAX_ROWS
        );
    }
}
