//! Real 3D satellite tracking — ports the real site's
//! `satellite_calculations.rs` (real `sgp4` propagation, real ECI→render
//! coordinate swap) and the data half of `satellite_tracker.rs` (real
//! CelesTrak "active" TLE group — ~16k objects, same group the real site
//! fetches — real 288-step/5-minute rolling-24h time grid, real per-
//! satellite altitude/inclination classification, real Astranis pinning).
//!
//! One necessary architectural adaptation: the real site runs `sgp4`
//! *inside the browser* (compiled to WASM), re-propagating every satellite
//! on every `requestAnimationFrame`. This module instead runs the same
//! `sgp4` crate and math *once per server tick* (shared across every
//! connected client, not per-tab), caches the resulting position snapshot,
//! and serves it from `GET /api/satellites?v=2` in the compact binary format
//! of `satellite_wire.rs`, encoded once per tick. The browser side — the Rust
//! WebGL widget in `widgets/satellites` (lazy-loaded via Foster's
//! `fx-widget`) — polls it and interpolates between the two most recent
//! snapshots for smooth motion instead of recomputing SGP4 every frame.

use crate::satellite_wire::{self, Sat};
use axum::body::Bytes;
use axum::extract::{RawQuery, State};
use axum::http::{header, StatusCode};
use axum::response::{IntoResponse, Response};
use chrono::{DateTime, Utc};
use rayon::prelude::*;
use serde_json::Value;
use sgp4::{Constants, Elements};
use sqlx::PgPool;
use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::sync::RwLock;

const EARTH_RADIUS_KM: f64 = 6371.0;
const J2000_UNIX_MS: f64 = 946_728_000_000.0;
const STEP_MINUTES: f64 = 5.0;
const STEPS: usize = 288;
const STEP_MS: f64 = STEP_MINUTES * 60_000.0;
const TLE_TTL: Duration = Duration::from_secs(6 * 3600);
const TICK: Duration = Duration::from_millis(1000);
/// Playback for a request without `i` (a tab from before the widget chose
/// its own index): 4 five-minute steps a second = 20 sim-minutes a second.
const DEFAULT_STEPS: u32 = 4;

/// The grid index every replica shows at `now_ms`: a pure function of the
/// wall clock, so polls that land on different replicas (the endpoint is
/// no-store, round-robined across 3 pods) see the same moment instead of
/// each pod's own phase, which made the globe jump back and forth.
fn shared_index(now_ms: f64, steps: u32) -> usize {
    let ticks = (now_ms / TICK.as_millis() as f64).floor().max(0.0) as u64;
    (ticks.wrapping_mul(u64::from(steps.max(1))) % STEPS as u64) as usize
}

// Astranis satellites (same NORAD IDs and rationale as the real
// satellite_renderer.rs/satellite_tracker.rs) are flagged here; the widget
// highlights them and lets them bypass the orbit-band filters.
const ASTRANIS_IDS: [u32; 5] = [56371, 62454, 62455, 62456, 62457];

/// Orbit band, the index of the widget's filter button: LEO below 600 km, LEO
/// below 2000 km, MEO below 20 Mm, MEO below 35 Mm, GEO, and HEO.
fn band(altitude_km: f64, inclination_deg: f64) -> u8 {
    if altitude_km > 35000.0 && altitude_km < 37000.0 && inclination_deg.abs() < 5.0 {
        4
    } else if altitude_km < 600.0 {
        0
    } else if altitude_km < 2000.0 {
        1
    } else if altitude_km < 20000.0 {
        2
    } else if altitude_km < 35000.0 {
        3
    } else {
        5
    }
}

struct RealSat {
    norad_id: u32,
    constants: Constants,
    epoch_j2000_years: f64,
    inclination_deg: f64,
}

// sgp4::Constants holds no interior mutability or non-Send state; safe to
// share across the rayon pool the same way conjunction.rs's SatProp does.
unsafe impl Send for RealSat {}
unsafe impl Sync for RealSat {}

impl RealSat {
    fn from_tle(line1: &str, line2: &str) -> Option<Self> {
        let elements = Elements::from_tle(None, line1.as_bytes(), line2.as_bytes()).ok()?;
        let constants = Constants::from_elements(&elements).ok()?;
        let norad_id = line1
            .get(2..7)
            .and_then(|s| s.trim().parse().ok())
            .unwrap_or(0);
        Some(Self {
            norad_id,
            constants,
            epoch_j2000_years: elements.epoch(),
            inclination_deg: elements.inclination,
        })
    }

    /// Real position at an absolute unix-ms timestamp, in the render's
    /// coordinate convention (x,z equatorial / y polar, Earth-radius units)
    /// — identical swap and scale to the real `satellite_calculations.rs`.
    fn position_at(&self, time_ms: f64) -> Option<Sat> {
        let minutes_j2000 = (time_ms - J2000_UNIX_MS) / 60_000.0;
        let epoch_minutes = self.epoch_j2000_years * 365.25 * 24.0 * 60.0;
        let tsince = minutes_j2000 - epoch_minutes;
        let prediction = self
            .constants
            .propagate(sgp4::MinutesSinceEpoch(tsince))
            .ok()?;
        let scale = 1.0 / EARTH_RADIUS_KM;
        let p = prediction.position;
        let distance_from_center = (p[0] * p[0] + p[1] * p[1] + p[2] * p[2]).sqrt();
        let altitude_km = distance_from_center - EARTH_RADIUS_KM;
        Some(Sat {
            pos: [p[0] * scale, p[2] * scale, -(p[1] * scale)].map(|v| v as f32),
            band: band(altitude_km, self.inclination_deg),
            astranis: ASTRANIS_IDS.contains(&self.norad_id),
        })
    }
}

fn fetch_active_group_blocking() -> Vec<(String, String)> {
    // CelesTrak throttles repeat downloads of an unchanged group from the
    // same IP (serves a 403 + plain-text notice instead of TLE data) —
    // handy for local dev iteration without waiting out the throttle
    // window each time. Unset in production; the real fetch below is used
    // there, same as every other group fetch in this migration.
    let body = if let Ok(path) = std::env::var("SATELLITES_TLE_FIXTURE") {
        std::fs::read_to_string(path).unwrap_or_default()
    } else {
        let url = "https://celestrak.org/NORAD/elements/gp.php?GROUP=active&FORMAT=tle";
        reqwest::blocking::Client::builder()
            .user_agent("Mozilla/5.0 (compatible; jaydanhoward-foster-migration)")
            .timeout(std::time::Duration::from_secs(60))
            .build()
            .and_then(|c| c.get(url).send())
            .and_then(|r| r.text())
            .unwrap_or_default()
    };
    body.lines()
        .collect::<Vec<_>>()
        .chunks(3)
        .filter(|c| {
            c.len() == 3
                && c[1].trim_start().starts_with("1 ")
                && c[2].trim_start().starts_with("2 ")
        })
        .map(|c| (c[1].to_string(), c[2].to_string()))
        .collect()
}

const TLE_CACHE_GROUP: &str = "active";

struct Cache {
    /// When these TLEs were actually fetched from CelesTrak — a real wall
    /// clock time (not process-local), so a cache loaded from Postgres on
    /// a fresh pod correctly inherits its true age instead of restarting
    /// the TLE_TTL countdown from "now" every restart.
    fetched_at: DateTime<Utc>,
    sats: Vec<RealSat>,
    /// 288-point/5-minute grid covering the trailing 24h as of the last TLE
    /// refresh (see `time_grid`).
    time_points: Vec<f64>,
}

fn build_cache_from_tles(tles: Vec<(String, String)>, fetched_at: DateTime<Utc>) -> Cache {
    let sats: Vec<RealSat> = tles
        .par_iter()
        .filter_map(|(l1, l2)| RealSat::from_tle(l1, l2))
        .collect();

    Cache {
        fetched_at,
        sats,
        time_points: time_grid(fetched_at),
    }
}

/// The 24h of 5-minute steps ending at `fetched_at`, ordered by UTC time of
/// day: index `i` is always `i * 5` minutes past midnight, on whichever day
/// falls in that window. A replica holding another TLE fetch (mid-refresh, or
/// after two of them refetched) therefore shows the same moment for the same
/// index, and a refresh doesn't move the globe to a different time of day.
/// Only the indices between the two fetch times differ, by a day.
fn time_grid(fetched_at: DateTime<Utc>) -> Vec<f64> {
    let step_ms = STEP_MS as i64;
    let first = fetched_at.timestamp_millis().div_euclid(step_ms) - (STEPS as i64 - 1);
    (0..STEPS as i64)
        .map(|i| ((first + (i - first).rem_euclid(STEPS as i64)) * step_ms) as f64)
        .collect()
}

/// Try to atomically claim the right to do the live CelesTrak refetch for
/// this minute bucket. Returns true if this replica won the race — same
/// INSERT ON CONFLICT DO NOTHING pattern as spike_claims.
async fn try_claim_tle_refresh(pool: &PgPool) -> bool {
    let result = sqlx::query(
        "INSERT INTO tle_refresh_claims (bucket) \
         VALUES (date_trunc('minute', NOW())) \
         ON CONFLICT DO NOTHING",
    )
    .execute(pool)
    .await;

    matches!(result, Ok(r) if r.rows_affected() == 1)
}

async fn load_tle_cache(
    pool: &PgPool,
    group: &str,
) -> Option<(Vec<(String, String)>, DateTime<Utc>)> {
    let row: (Value, DateTime<Utc>) =
        sqlx::query_as("SELECT satellites, fetched_at FROM tle_cache WHERE group_name = $1")
            .bind(group)
            .fetch_optional(pool)
            .await
            .ok()
            .flatten()?;
    let tles: Vec<(String, String)> = serde_json::from_value(row.0).ok()?;
    Some((tles, row.1))
}

async fn save_tle_cache(
    pool: &PgPool,
    group: &str,
    tles: &[(String, String)],
    fetched_at: DateTime<Utc>,
) {
    let json = serde_json::to_value(tles).unwrap_or(Value::Null);
    let _ = sqlx::query(
        "INSERT INTO tle_cache (group_name, satellites, fetched_at) VALUES ($1, $2, $3)
         ON CONFLICT (group_name) DO UPDATE SET satellites = EXCLUDED.satellites, fetched_at = EXCLUDED.fetched_at",
    )
    .bind(group)
    .bind(json)
    .bind(fetched_at)
    .execute(pool)
    .await;
}

/// Live CelesTrak fetch + persist to Postgres (best-effort — the in-memory
/// cache still works fine without a pool for local dev), so the *next*
/// process restart can skip the ~44s CelesTrak round trip entirely by
/// reading this back via `load_tle_cache` instead.
async fn refresh_and_cache(pool: &Option<PgPool>) -> Cache {
    let tles = tokio::task::spawn_blocking(fetch_active_group_blocking)
        .await
        .unwrap();
    let fetched_at = Utc::now();
    if let Some(pool) = pool {
        save_tle_cache(pool, TLE_CACHE_GROUP, &tles, fetched_at).await;
    }
    tokio::task::spawn_blocking(move || build_cache_from_tles(tles, fetched_at))
        .await
        .unwrap()
}

/// The current TLE set and the snapshots encoded from it so far. Playback
/// (run/pause/speed) lives in each visitor's widget, which asks for a grid
/// index (`?i=`); replicas share no playback state, so it doesn't matter
/// which one answers.
pub struct SatellitesRuntime {
    cache: RwLock<Option<Arc<Cache>>>,
    /// Encoded snapshot per grid index, for the cache above (cleared when it
    /// changes). At most STEPS entries of ~110 KB.
    bodies: Mutex<HashMap<usize, Bytes>>,
}

impl SatellitesRuntime {
    pub fn new() -> Self {
        Self {
            cache: RwLock::new(None),
            bodies: Mutex::new(HashMap::new()),
        }
    }

    async fn publish(&self, cache: Cache) {
        *self.cache.write().await = Some(Arc::new(cache));
        self.bodies
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clear();
    }

    /// The encoded snapshot at grid index `index` (wrapped into the grid),
    /// propagated on first request and kept until the TLE set changes.
    async fn snapshot(&self, index: usize) -> Bytes {
        let Some(cache) = self.cache.read().await.clone() else {
            return satellite_wire::encode(0.0, &[]).into();
        };
        if cache.time_points.is_empty() {
            return satellite_wire::encode(0.0, &[]).into();
        }
        let index = index % cache.time_points.len();
        if let Some(body) = self
            .bodies
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(&index)
        {
            return body.clone();
        }
        let for_encode = cache.clone();
        let body: Bytes = tokio::task::spawn_blocking(move || encode_at(&for_encode, index))
            .await
            .unwrap_or_else(|_| satellite_wire::encode(0.0, &[]))
            .into();
        // Keep it only if the TLE set didn't change meanwhile.
        if matches!(&*self.cache.read().await, Some(c) if Arc::ptr_eq(c, &cache)) {
            self.bodies
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .insert(index, body.clone());
        }
        body
    }
}

impl Default for SatellitesRuntime {
    fn default() -> Self {
        Self::new()
    }
}

fn encode_at(cache: &Cache, index: usize) -> Vec<u8> {
    let time_ms = cache.time_points[index];
    let positions: Vec<Sat> = cache
        .sats
        .par_iter()
        .filter_map(|s| s.position_at(time_ms))
        .collect();
    satellite_wire::encode(time_ms, &positions)
}

/// Spawns the background loop that keeps the TLE set fresh: the last-known
/// set from Postgres at startup, then a CelesTrak refetch every TLE_TTL
/// (one replica refetches, the others re-read Postgres).
pub fn spawn_background_loop(runtime: Arc<SatellitesRuntime>, pool: Option<PgPool>) {
    tokio::spawn(async move {
        // A fresh pod otherwise answers every /api/satellites request with
        // an empty snapshot for as long as the live CelesTrak fetch takes
        // (~44s observed in production). Loading the last-known-good TLE set
        // from Postgres first means a restart only pays that cost if nothing
        // is cached yet or the cache has aged past TLE_TTL.
        let cache = match &pool {
            Some(p) => match load_tle_cache(p, TLE_CACHE_GROUP).await {
                Some((tles, fetched_at)) => {
                    tokio::task::spawn_blocking(move || build_cache_from_tles(tles, fetched_at))
                        .await
                        .unwrap()
                }
                None => refresh_and_cache(&pool).await,
            },
            None => refresh_and_cache(&pool).await,
        };
        let mut fetched_at = cache.fetched_at;
        runtime.publish(cache).await;
        let mut ticker = tokio::time::interval(TICK);

        loop {
            ticker.tick().await;
            let stale = Utc::now()
                .signed_duration_since(fetched_at)
                .to_std()
                .unwrap_or(TLE_TTL)
                > TLE_TTL;
            if !stale {
                continue;
            }
            // 3 replicas share one Postgres-backed TLE cache: only the one
            // that wins the claim pays the ~44s CelesTrak fetch; the others
            // wait for it to land in Postgres and re-read it.
            let next = match &pool {
                Some(p) if try_claim_tle_refresh(p).await => Some(refresh_and_cache(&pool).await),
                Some(p) => {
                    tokio::time::sleep(Duration::from_secs(5)).await;
                    match load_tle_cache(p, TLE_CACHE_GROUP).await {
                        Some((tles, at)) => Some(
                            tokio::task::spawn_blocking(move || build_cache_from_tles(tles, at))
                                .await
                                .unwrap(),
                        ),
                        None => None,
                    }
                }
                None => Some(refresh_and_cache(&pool).await),
            };
            if let Some(cache) = next {
                if cache.fetched_at != fetched_at {
                    fetched_at = cache.fetched_at;
                    runtime.publish(cache).await;
                }
            }
        }
    });
}

/// `?v=2` is the format version. A request without it comes from a tab still
/// running the JSON widget, which polls every second: it gets 410, **never
/// 404** — 404s are logged as probe hits and would get that visitor blocked.
/// (For the same reason the path didn't change: a new widget reaching an old
/// replica mid-rollout gets its JSON, which just fails to decode.)
/// The grid index a query asks for: `v=2&i=N` (the widget's own playback),
/// or for plain `v=2` the shared wall-clock index. None without `v=2`.
fn requested_index(query: Option<&str>, now_ms: f64) -> Option<usize> {
    let mut v2 = false;
    let mut index = None;
    for pair in query?.split('&') {
        match pair.split_once('=') {
            Some(("v", "2")) => v2 = true,
            Some(("i", n)) => index = n.parse::<usize>().ok().map(|i| i % STEPS),
            _ => {}
        }
    }
    v2.then(|| index.unwrap_or_else(|| shared_index(now_ms, DEFAULT_STEPS)))
}

pub async fn get_positions(
    State(runtime): State<Arc<SatellitesRuntime>>,
    RawQuery(query): RawQuery,
) -> Response {
    let no_store = (header::CACHE_CONTROL, "no-store");
    let Some(index) = requested_index(query.as_deref(), Utc::now().timestamp_millis() as f64)
    else {
        return (StatusCode::GONE, [no_store]).into_response();
    };
    let body = runtime.snapshot(index).await;
    (
        [no_store, (header::CONTENT_TYPE, "application/octet-stream")],
        body,
    )
        .into_response()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::satellite_wire::{decode, Snapshot, MAX_COORD};

    fn sat(pos: [f32; 3], band: u8, astranis: bool) -> Sat {
        Sat {
            pos,
            band,
            astranis,
        }
    }

    #[test]
    fn wire_round_trip() {
        let sats = [
            sat([1.07, -0.3, 0.0], 0, false),
            sat([-6.6, 0.001, 6.6], 4, true),
            sat([30.0, -45.0, MAX_COORD], 5, false),
        ];
        let body = satellite_wire::encode(1_798_675_200_000.0, &sats);
        assert_eq!(body.len(), 16 + 7 * sats.len());
        let out = decode(&body).expect("decodes");
        assert_eq!(out.time_ms, 1_798_675_200_000.0);
        assert_eq!(out.sats.len(), sats.len());
        for (a, b) in sats.iter().zip(&out.sats) {
            assert_eq!((a.band, a.astranis), (b.band, b.astranis));
            for (x, y) in a.pos.iter().zip(b.pos) {
                // One companded step at this magnitude, at most.
                let step = 2.0 * (x.abs() * MAX_COORD).sqrt() / f32::from(i16::MAX);
                assert!((x - y).abs() <= step.max(1e-6), "{x} -> {y}");
            }
        }
    }

    #[test]
    fn wire_clamps_out_of_range() {
        let body = satellite_wire::encode(0.0, &[sat([1e9, -f32::INFINITY, f32::NAN], 5, false)]);
        let out = decode(&body).expect("decodes");
        assert_eq!(out.sats[0].pos, [MAX_COORD, -MAX_COORD, 0.0]);
    }

    #[test]
    fn wire_empty_and_malformed() {
        let empty = satellite_wire::encode(0.0, &[]);
        assert_eq!(
            decode(&empty),
            Some(Snapshot {
                time_ms: 0.0,
                sats: vec![]
            })
        );
        let one = satellite_wire::encode(0.0, &[sat([1.0; 3], 0, false)]);
        assert_eq!(decode(&one[..one.len() - 1]), None);
        assert_eq!(decode(&[empty.as_slice(), &[0]].concat()), None);
        // An old replica's JSON, as seen by the widget mid-rollout.
        assert_eq!(decode(br#"{"time_ms":0.0,"count":0,"positions":[]}"#), None);
        assert_eq!(decode(b""), None);
        let bad_band = satellite_wire::encode(0.0, &[sat([1.0; 3], 6, false)]);
        assert_eq!(decode(&bad_band), None);
    }

    #[test]
    fn shared_index_is_the_same_on_every_replica() {
        let t = 1_798_675_200_000.0;
        // Replicas tick at different points within a second: same index.
        assert_eq!(shared_index(t + 10.0, 4), shared_index(t + 990.0, 4));
        // One second later it advances by the step count, wrapping the grid.
        let a = shared_index(t, 4);
        assert_eq!(shared_index(t + 1000.0, 4), (a + 4) % STEPS);
        assert!(shared_index(t, 8) < STEPS);
        assert_eq!(shared_index(-5.0, 4), 0);
    }

    #[test]
    fn time_grid_agrees_across_tle_fetches() {
        // 2026-12-31 00:00 UTC, plus 13:47:10.
        let midnight_ms = 1_798_675_200_000_i64;
        let at = |ms| DateTime::from_timestamp_millis(ms).expect("in range");
        let fetched = midnight_ms + (13 * 3600 + 47 * 60 + 10) * 1000;
        let grid = time_grid(at(fetched));
        assert_eq!(grid.len(), STEPS);
        for (i, t) in grid.iter().enumerate() {
            let age_ms = fetched as f64 - t;
            assert!((0.0..STEPS as f64 * STEP_MS).contains(&age_ms), "{i}");
            assert_eq!(t % (STEPS as f64 * STEP_MS), i as f64 * STEP_MS);
        }
        let differing = |other: Vec<f64>| grid.iter().zip(&other).filter(|(a, b)| a != b).count();
        // Two replicas that fetched seconds apart.
        assert_eq!(differing(time_grid(at(fetched + 10_000))), 0);
        // One a refresh (6h) ahead: only the newly covered steps differ.
        assert_eq!(differing(time_grid(at(fetched + 6 * 3_600_000))), 72);
    }

    #[test]
    fn requested_index_reads_the_query() {
        let t = 1_798_675_200_000.0;
        assert_eq!(requested_index(Some("v=2&i=17"), t), Some(17));
        assert_eq!(requested_index(Some("i=17&v=2"), t), Some(17));
        assert_eq!(requested_index(Some("v=2&i=300"), t), Some(300 % STEPS));
        assert_eq!(
            requested_index(Some("v=2"), t),
            Some(shared_index(t, DEFAULT_STEPS))
        );
        assert_eq!(
            requested_index(Some("v=2&i=x"), t),
            Some(shared_index(t, DEFAULT_STEPS))
        );
        assert_eq!(requested_index(Some("i=3"), t), None);
        assert_eq!(requested_index(None, t), None);
    }

    #[test]
    fn bands() {
        assert_eq!(band(400.0, 51.6), 0);
        assert_eq!(band(1200.0, 87.0), 1);
        assert_eq!(band(19_000.0, 55.0), 2);
        assert_eq!(band(23_000.0, 56.0), 3);
        assert_eq!(band(35_786.0, 0.1), 4);
        assert_eq!(band(35_786.0, 55.0), 5);
    }

    async fn get(query: Option<&str>) -> Response {
        get_positions(
            State(Arc::new(SatellitesRuntime::new())),
            RawQuery(query.map(str::to_string)),
        )
        .await
    }

    #[tokio::test]
    async fn positions_are_never_cached() {
        let res = get(Some("v=2")).await;
        assert_eq!(res.status(), StatusCode::OK);
        assert_eq!(res.headers()[header::CACHE_CONTROL], "no-store");
    }

    /// Not dead code: old tabs poll this every second, and a 404 here would
    /// feed abuse blocking.
    #[tokio::test]
    async fn legacy_request_is_gone_not_missing() {
        let res = get(None).await;
        assert_eq!(res.status(), StatusCode::GONE);
        assert_eq!(res.headers()[header::CACHE_CONTROL], "no-store");
    }
}
