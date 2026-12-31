//! Wire format of `GET /api/satellites?v=2`, shared by the server (encode) and
//! the globe widget (decode, which includes this file by path), so the two
//! can't drift apart. Std only: it ships to every visitor.
//!
//! All little-endian. A 16-byte header (magic and version, `f64` simulation
//! time in unix ms, `u32` satellite count), then 7 bytes per satellite: x, y, z
//! as `i16` (see [`quantize`]) and one flags byte (band, Astranis).

const MAGIC: [u8; 4] = *b"SAT\x02";
const HEADER_LEN: usize = 16;
const SAT_LEN: usize = 7;
const ASTRANIS_BIT: u8 = 0x80;

/// Largest coordinate the format holds, in Earth radii; beyond it is clamped.
pub const MAX_COORD: f32 = 64.0;

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Sat {
    /// Earth radii.
    pub pos: [f32; 3],
    /// Orbit band, the index of its filter button (0..=5).
    pub band: u8,
    pub astranis: bool,
}

#[derive(Debug, PartialEq)]
pub struct Snapshot {
    pub time_ms: f64,
    pub sats: Vec<Sat>,
}

/// Square-root companding: `i16` steps are finest near the Earth, where the
/// camera can zoom in (about 3 km in low orbit, 8 km at GEO; linear steps over
/// the same range would be 12 km everywhere).
fn quantize(v: f32) -> i16 {
    // `clamp`, unlike `min`, keeps NaN, which the cast then turns into 0.
    let q = (v.abs() / MAX_COORD).clamp(0.0, 1.0).sqrt() * f32::from(i16::MAX);
    q.copysign(v).round() as i16
}

fn dequantize(q: i16) -> f32 {
    let n = f32::from(q) / f32::from(i16::MAX);
    n * n.abs() * MAX_COORD
}

pub fn encode(time_ms: f64, sats: &[Sat]) -> Vec<u8> {
    let mut out = Vec::with_capacity(HEADER_LEN + sats.len() * SAT_LEN);
    out.extend(MAGIC);
    out.extend(time_ms.to_le_bytes());
    out.extend((sats.len() as u32).to_le_bytes());
    for s in sats {
        for v in s.pos {
            out.extend(quantize(v).to_le_bytes());
        }
        out.push(s.band | if s.astranis { ASTRANIS_BIT } else { 0 });
    }
    out
}

/// `None` for anything that isn't a complete version 2 snapshot.
pub fn decode(bytes: &[u8]) -> Option<Snapshot> {
    let rest = bytes.strip_prefix(&MAGIC)?;
    let (time, rest) = rest.split_first_chunk::<8>()?;
    let (count, body) = rest.split_first_chunk::<4>()?;
    let (records, tail) = body.as_chunks::<SAT_LEN>();
    if !tail.is_empty() || records.len() != u32::from_le_bytes(*count) as usize {
        return None;
    }
    let sats = records
        .iter()
        .map(|&[x0, x1, y0, y1, z0, z1, flags]| {
            let band = flags & !ASTRANIS_BIT;
            (band <= 5).then(|| Sat {
                pos: [[x0, x1], [y0, y1], [z0, z1]].map(|c| dequantize(i16::from_le_bytes(c))),
                band,
                astranis: flags & ASTRANIS_BIT != 0,
            })
        })
        .collect::<Option<Vec<_>>>()?;
    Some(Snapshot {
        time_ms: f64::from_le_bytes(*time),
        sats,
    })
}
