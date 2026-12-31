//! Wire format of `GET /api/satellites?v=2`, shared by the server (which
//! encodes) and `widgets/satellites` (which includes this file by path and
//! decodes). No dependencies, so it ships nothing extra to visitors.
//!
//! Little-endian: magic `SAT` + version byte, `time_ms: f64`, `count: u32`,
//! then `count` positions of three `i16`, then `count` meta bytes (orbit band
//! in the low bits, [`ASTRANIS_FLAG`] on top). The two columns are kept apart
//! because the band bytes compress far better on their own.

/// What the widget requests. On format changes bump the version byte, this and
/// [`QUERY`] together. The path stays the same: a 404 from a replica that
/// doesn't know a new one counts toward abuse blocking.
pub const URL: &str = "/api/satellites?v=2";
/// The query parameter the server requires, as in [`URL`].
pub const QUERY: &str = "v=2";
const MAGIC: [u8; 4] = *b"SAT\x01";
const HEADER_LEN: usize = 16;
const POSITION_LEN: usize = 6;

pub const ASTRANIS_FLAG: u8 = 0x80;
pub const BAND_MASK: u8 = 0x07;

/// Largest coordinate that survives encoding, in Earth radii. The camera
/// stops at 50 and clips at 100, so anything further is never on screen.
pub const MAX_COORD: f32 = 128.0;

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Sat {
    /// Render coordinates in Earth radii.
    pub pos: [f32; 3],
    pub meta: u8,
}

#[derive(Debug, PartialEq)]
pub struct Snapshot {
    pub time_ms: f64,
    pub sats: Vec<Sat>,
}

/// Square-root companding: the step is about 5 km just above the surface
/// (roughly a pixel at closest zoom) and 11 km at GEO, where a linear `i16`
/// covering the same range would step 25 km everywhere. Out-of-range values
/// clamp to [`MAX_COORD`]; NaN becomes 0.
fn quantize(v: f32) -> i16 {
    // `clamp` keeps NaN (`min` would turn it into the maximum); `as` zeroes it.
    let unit = (v.abs() / MAX_COORD).clamp(0.0, 1.0).sqrt();
    (unit * f32::from(i16::MAX)).round().copysign(v) as i16
}

fn dequantize(q: i16) -> f32 {
    let unit = f32::from(q) / f32::from(i16::MAX);
    unit * unit.abs() * MAX_COORD
}

pub fn encode(time_ms: f64, sats: &[Sat]) -> Vec<u8> {
    let mut out = Vec::with_capacity(HEADER_LEN + sats.len() * (POSITION_LEN + 1));
    out.extend(MAGIC);
    out.extend(time_ms.to_le_bytes());
    out.extend((sats.len() as u32).to_le_bytes());
    for sat in sats {
        for v in sat.pos {
            out.extend(quantize(v).to_le_bytes());
        }
    }
    out.extend(sats.iter().map(|s| s.meta));
    out
}

/// `None` for anything that isn't a complete snapshot of this version (an
/// error page, another format, a truncated body).
pub fn decode(bytes: &[u8]) -> Option<Snapshot> {
    let rest = bytes.strip_prefix(&MAGIC)?;
    let (time, rest) = rest.split_first_chunk::<8>()?;
    let (count, rest) = rest.split_first_chunk::<4>()?;
    let count = u32::from_le_bytes(*count) as usize;
    if rest.len() != count.checked_mul(POSITION_LEN + 1)? {
        return None;
    }
    let (positions, meta) = rest.split_at(count * POSITION_LEN);
    let sats = positions
        .as_chunks::<POSITION_LEN>()
        .0
        .iter()
        .zip(meta)
        .map(|(p, &meta)| Sat {
            pos: [0, 2, 4].map(|i| dequantize(i16::from_le_bytes([p[i], p[i + 1]]))),
            meta,
        })
        .collect();
    Some(Snapshot {
        time_ms: f64::from_le_bytes(*time),
        sats,
    })
}
