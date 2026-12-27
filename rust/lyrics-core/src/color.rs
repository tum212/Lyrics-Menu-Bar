use std::io::Read;

use serde::Deserialize;

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct RgbaColor {
    pub r: f32,
    pub g: f32,
    pub b: f32,
    pub a: f32,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct WaveformTheme {
    pub top: RgbaColor,
    pub bottom: RgbaColor,
    pub glow: RgbaColor,
    pub accent: RgbaColor,
}

impl Default for WaveformTheme {
    fn default() -> Self {
        Self {
            top: RgbaColor {
                r: 1.0,
                g: 0.88,
                b: 0.1,
                a: 1.0,
            },
            bottom: RgbaColor {
                r: 1.0,
                g: 0.50,
                b: 0.0,
                a: 1.0,
            },
            glow: RgbaColor {
                r: 1.0,
                g: 0.75,
                b: 0.1,
                a: 0.65,
            },
            accent: RgbaColor {
                r: 1.0,
                g: 0.95,
                b: 0.3,
                a: 1.0,
            },
        }
    }
}

fn rgb_to_hsb(r: f32, g: f32, b: f32) -> (f32, f32, f32) {
    let max = r.max(g).max(b);
    let min = r.min(g).min(b);
    let delta = max - min;
    let v = max;
    let s = if max > 0.0 { delta / max } else { 0.0 };
    let mut h = if delta <= 0.00001 {
        0.0
    } else if (max - r).abs() < 0.00001 {
        ((g - b) / delta) % 6.0
    } else if (max - g).abs() < 0.00001 {
        ((b - r) / delta) + 2.0
    } else {
        ((r - g) / delta) + 4.0
    };
    h /= 6.0;
    if h < 0.0 {
        h += 1.0;
    }
    (h, s, v)
}

fn hsb_to_rgb(h: f32, s: f32, v: f32) -> (f32, f32, f32) {
    if s <= 0.00001 {
        return (v, v, v);
    }
    let h6 = (h.rem_euclid(1.0)) * 6.0;
    let sector = (h6.floor() as i32).rem_euclid(6);
    let f = h6 - h6.floor();
    let p = v * (1.0 - s);
    let q = v * (1.0 - s * f);
    let t = v * (1.0 - s * (1.0 - f));
    match sector {
        0 => (v, t, p),
        1 => (q, v, p),
        2 => (p, v, t),
        3 => (p, q, v),
        4 => (t, p, v),
        _ => (v, p, q),
    }
}

/// 12-hue-bucket HSB scoring matching v1.3.1 ColorExtractor.extractWaveformTheme(from:).
pub fn extract_waveform_theme_rgba(rgba: &[u8], width: usize, height: usize) -> WaveformTheme {
    let expected = width.saturating_mul(height).saturating_mul(4);
    if width == 0 || height == 0 || rgba.len() < expected {
        return WaveformTheme::default();
    }

    let mut bucket_scores = [0.0_f64; 12];
    let mut bucket_r = [0.0_f64; 12];
    let mut bucket_g = [0.0_f64; 12];
    let mut bucket_b = [0.0_f64; 12];

    for px in rgba[..expected].chunks_exact(4) {
        let a = (px[3] as f32) / 255.0;
        if a < 0.05 {
            continue;
        }
        let inv_a = if a < 0.999 { 1.0 / a } else { 1.0 };
        let r = ((px[0] as f32) / 255.0 * inv_a).clamp(0.0, 1.0);
        let g = ((px[1] as f32) / 255.0 * inv_a).clamp(0.0, 1.0);
        let b = ((px[2] as f32) / 255.0 * inv_a).clamp(0.0, 1.0);
        let (h, s, v) = rgb_to_hsb(r, g, b);

        // Discard near-black, washed-out grays, and near-white
        if v < 0.12 || (s < 0.15 && v > 0.88) || s < 0.14 {
            continue;
        }

        let bucket = ((h * 12.0) as usize) % 12;
        let weight = (s * (1.0 - (v - 0.52).abs() * 0.4)) as f64;
        bucket_scores[bucket] += weight;
        bucket_r[bucket] += (r as f64) * weight;
        bucket_g[bucket] += (g as f64) * weight;
        bucket_b[bucket] += (b as f64) * weight;
    }

    let mut best_idx: Option<usize> = None;
    let mut best_score = 0.3_f64;
    for (idx, &score) in bucket_scores.iter().enumerate() {
        if score > best_score {
            best_score = score;
            best_idx = Some(idx);
        }
    }

    let Some(p_idx) = best_idx else {
        // Monochrome theme for B&W covers
        return WaveformTheme {
            top: RgbaColor {
                r: 1.0,
                g: 1.0,
                b: 1.0,
                a: 1.0,
            },
            bottom: RgbaColor {
                r: 0.70,
                g: 0.70,
                b: 0.70,
                a: 1.0,
            },
            glow: RgbaColor {
                r: 1.0,
                g: 1.0,
                b: 1.0,
                a: 0.65,
            },
            accent: RgbaColor {
                r: 0.95,
                g: 0.95,
                b: 0.95,
                a: 1.0,
            },
        };
    };

    let denom = bucket_scores[p_idx].max(1e-6);
    let avg_r = (bucket_r[p_idx] / denom) as f32;
    let avg_g = (bucket_g[p_idx] / denom) as f32;
    let avg_b = (bucket_b[p_idx] / denom) as f32;

    let (h, s, v) = rgb_to_hsb(avg_r, avg_g, avg_b);
    let vibrant_sat = (s * 1.25).clamp(0.55, 0.95);
    let top_b = (v * 1.7 + 0.22).clamp(0.68, 0.94);
    let bottom_b = (v * 1.35 + 0.08).clamp(0.42, 0.72);

    let (tr, tg, tb) = hsb_to_rgb(h, vibrant_sat * 0.88, top_b);
    let (br, bg, bb) = hsb_to_rgb(h, vibrant_sat, bottom_b);
    let (ar, ag, ab) = hsb_to_rgb(h, (vibrant_sat * 0.70).max(0.45), (top_b + 0.12).min(1.0));

    let top = RgbaColor {
        r: tr,
        g: tg,
        b: tb,
        a: 1.0,
    };
    let bottom = RgbaColor {
        r: br,
        g: bg,
        b: bb,
        a: 1.0,
    };
    let accent = RgbaColor {
        r: ar,
        g: ag,
        b: ab,
        a: 1.0,
    };
    let glow = RgbaColor {
        r: tr,
        g: tg,
        b: tb,
        a: 0.40,
    };
    WaveformTheme {
        top,
        bottom,
        glow,
        accent,
    }
}

pub fn sanitize_artwork_url(url_str: &str) -> Option<String> {
    let trimmed = url_str.trim();
    if trimmed.is_empty() {
        return None;
    }
    if let Some(hash) = trimmed.strip_prefix("spotify:image:") {
        if !hash.is_empty() {
            return Some(format!("https://i.scdn.co/image/{hash}"));
        }
    }
    let lower = trimmed.to_ascii_lowercase();
    if lower.starts_with("http://") || lower.starts_with("https://") {
        return Some(trimmed.to_string());
    }
    None
}

pub fn download_url_bytes(url: &str, timeout_secs: u64, user_agent: &str) -> Option<Vec<u8>> {
    const MAX_BYTES: usize = 16 * 1024 * 1024;
    let secs = timeout_secs.clamp(1, 30);
    let resp = crate::shared_https_agent()
        .get(url)
        .timeout(std::time::Duration::from_secs(secs))
        .set("User-Agent", user_agent)
        .set("Accept-Encoding", "identity")
        .call()
        .ok()?;
    if resp.status() != 200 {
        return None;
    }
    let mut bytes = Vec::new();
    resp.into_reader()
        .take((MAX_BYTES + 1) as u64)
        .read_to_end(&mut bytes)
        .ok()?;
    if bytes.is_empty() || bytes.len() > MAX_BYTES {
        None
    } else {
        Some(bytes)
    }
}

#[derive(Deserialize)]
struct ITunesSearchResponse {
    results: Vec<ITunesTrackResult>,
}

#[derive(Debug, Clone, Deserialize)]
struct ITunesTrackResult {
    #[serde(rename = "trackName")]
    track_name: Option<String>,
    #[serde(rename = "artistName")]
    artist_name: Option<String>,
    #[serde(rename = "collectionName")]
    collection_name: Option<String>,
    #[serde(rename = "trackTimeMillis")]
    track_time_millis: Option<u64>,
    #[serde(rename = "artworkUrl100")]
    artwork_url100: Option<String>,
}

fn clean_track_for_itunes(track: &str) -> String {
    let lower = track.to_lowercase();
    let mut cut = track.len();
    for needle in [
        "(feat",
        "(ft.",
        "[feat",
        "[ft.",
        "- remaster",
        "(remaster",
        "(official",
        "[official",
        "(explicit",
        "(clean",
        "- single",
    ] {
        if let Some(idx) = lower.find(needle) {
            if idx > 0 && idx < cut {
                cut = idx;
            }
        }
    }
    while cut > 0 && !track.is_char_boundary(cut) {
        cut -= 1;
    }
    let trimmed = track[..cut].trim();
    if trimmed.is_empty() {
        track.trim().to_string()
    } else {
        trimmed.to_string()
    }
}

fn clean_album_base(album: &str) -> String {
    let lower = album.to_lowercase();
    let mut cut = album.len();
    for needle in [
        "(deluxe",
        "[deluxe",
        "deluxe edition",
        "deluxe:",
        "- single",
        "- ep",
        "(explicit",
        "(clean",
        "(remaster",
        "(expanded",
        "(complete",
        "(bonus",
        "(special",
        "(anniversary",
        "(apple music",
    ] {
        if let Some(idx) = lower.find(needle) {
            if idx > 0 && idx < cut {
                cut = idx;
            }
        }
    }
    while cut > 0 && !album.is_char_boundary(cut) {
        cut -= 1;
    }
    let trimmed = album[..cut]
        .trim()
        .trim_end_matches(|c: char| matches!(c, '-' | ':' | '(' | '[' | ' '));
    if trimmed.is_empty() {
        album.trim().to_string()
    } else {
        trimmed.to_string()
    }
}

fn normalize_tokens(s: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut cur = String::new();
    for ch in s.to_lowercase().chars() {
        if ch.is_alphanumeric() {
            cur.push(ch);
        } else if !cur.is_empty() {
            out.push(std::mem::take(&mut cur));
        }
    }
    if !cur.is_empty() {
        out.push(cur);
    }
    out
}

fn split_artist_segments(artist: &str) -> Vec<String> {
    let normalized = artist
        .replace(" feat. ", "|")
        .replace(" Feat. ", "|")
        .replace(" FEAT. ", "|")
        .replace(" ft. ", "|")
        .replace(" Ft. ", "|")
        .replace(" featuring ", "|")
        .replace(" with ", "|")
        .replace(" & ", "|")
        .replace(" × ", "|")
        .replace(" x ", "|")
        .replace(',', "|")
        .replace(';', "|")
        .replace('/', "|");
    let mut segs: Vec<String> = normalized
        .split('|')
        .map(crate::lyrics::simplify_for_match)
        .filter(|s| !s.is_empty())
        .collect();
    let full = crate::lyrics::simplify_for_match(artist);
    if !full.is_empty() && !segs.contains(&full) {
        segs.insert(0, full);
    }
    segs
}

fn primary_artist_display(artist: &str) -> String {
    let trimmed = artist.trim();
    for sep in [" feat.", " Feat.", " ft.", " Ft.", " & ", ",", " × ", " / "] {
        if let Some(idx) = trimmed.find(sep) {
            let head = trimmed[..idx].trim();
            if !head.is_empty() {
                return head.to_string();
            }
        }
    }
    trimmed.to_string()
}

fn tokens_prefix_or_exact(shorter: &[String], longer: &[String]) -> bool {
    if shorter.is_empty() || shorter.len() > longer.len() {
        return false;
    }
    longer.windows(shorter.len()).any(|w| w == shorter)
}

fn is_valid_image_bytes(bytes: &[u8]) -> bool {
    if bytes.len() < 64 {
        return false;
    }
    // JPEG, PNG, GIF, WebP, or ISO BMFF (HEIC/AVIF)
    let is_jpeg = bytes.starts_with(&[0xFF, 0xD8, 0xFF]);
    let is_png = bytes.starts_with(&[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]);
    let is_gif = bytes.starts_with(b"GIF87a") || bytes.starts_with(b"GIF89a");
    let is_webp = bytes.len() >= 12 && &bytes[0..4] == b"RIFF" && &bytes[8..12] == b"WEBP";
    let is_heif = bytes.len() >= 12 && &bytes[4..8] == b"ftyp";
    is_jpeg || is_png || is_gif || is_webp || is_heif
}

fn score_itunes_candidate(
    item: &ITunesTrackResult,
    target_track_raw: &str,
    target_artist_raw: &str,
    target_album_raw: &str,
    duration_secs: f64,
) -> Option<i32> {
    let item_track_raw = item.track_name.as_deref()?.trim();
    if item_track_raw.is_empty() || item.artwork_url100.as_deref().unwrap_or("").is_empty() {
        return None;
    }

    let target_full_sim = crate::lyrics::simplify_for_match(target_track_raw);
    let target_clean_raw = clean_track_for_itunes(target_track_raw);
    let target_clean_sim = crate::lyrics::simplify_for_match(&target_clean_raw);
    if target_clean_sim.is_empty() {
        return None;
    }

    let item_full_sim = crate::lyrics::simplify_for_match(item_track_raw);
    let item_clean_raw = clean_track_for_itunes(item_track_raw);
    let item_clean_sim = crate::lyrics::simplify_for_match(&item_clean_raw);
    if item_clean_sim.is_empty() {
        return None;
    }

    let target_tokens = normalize_tokens(&target_clean_raw);
    let item_tokens = normalize_tokens(&item_clean_raw);

    // 1. Strict Track Name Score (word-boundary aware so "Over" NEVER matches "Cover" or "Lover")
    let mut score: i32 = if item_full_sim == target_full_sim {
        130
    } else if item_clean_sim == target_clean_sim {
        115
    } else if !target_tokens.is_empty() && tokens_prefix_or_exact(&target_tokens, &item_tokens) {
        let extra = item_tokens.len().saturating_sub(target_tokens.len()) as i32;
        (80 - extra * 12).max(25)
    } else if !item_tokens.is_empty() && tokens_prefix_or_exact(&item_tokens, &target_tokens) {
        let extra = target_tokens.len().saturating_sub(item_tokens.len()) as i32;
        (72 - extra * 12).max(20)
    } else {
        // Non-Latin scripts without spaces (e.g. Thai/CJK) can still match via exact cleaned prefix
        let is_non_latin = target_clean_sim.chars().any(|c| !c.is_ascii());
        if is_non_latin
            && target_clean_sim.chars().count() >= 4
            && (item_clean_sim.starts_with(&target_clean_sim)
                || target_clean_sim.starts_with(&item_clean_sim))
        {
            75
        } else {
            return None;
        }
    };

    // 2. Strict Artist Score (rejects tribute/cover bands like "Vitamin String Quartet" or "Bird Thongchai")
    let target_artist_full = crate::lyrics::simplify_for_match(target_artist_raw);
    if !target_artist_full.is_empty() {
        let item_artist_raw = item.artist_name.as_deref()?.trim();
        let item_artist_full = crate::lyrics::simplify_for_match(item_artist_raw);
        if item_artist_full.is_empty() {
            return None;
        }
        let target_segs = split_artist_segments(target_artist_raw);
        let item_segs = split_artist_segments(item_artist_raw);
        let target_primary = target_segs.last().cloned().unwrap_or_default();
        let item_primary = item_segs.last().cloned().unwrap_or_default();

        if item_artist_full == target_artist_full {
            score += 130;
        } else if !target_segs.is_empty() && item_segs.iter().any(|s| target_segs.contains(s)) {
            if !target_primary.is_empty() && item_primary == target_primary {
                score += 105;
            } else {
                score += 80;
            }
        } else {
            let target_artist_tokens = normalize_tokens(target_artist_raw);
            let item_artist_tokens = normalize_tokens(item_artist_raw);
            if target_artist_tokens.len() >= 2
                && (tokens_prefix_or_exact(&target_artist_tokens, &item_artist_tokens)
                    || tokens_prefix_or_exact(&item_artist_tokens, &target_artist_tokens))
            {
                score += 70;
            } else {
                return None;
            }
        }
    }

    // 3. Album / Collection Name Score (distinguishes "Ctrl (Deluxe)", "SOS Deluxe: LANA", "Candydrip" vs Single)
    let target_album_full = crate::lyrics::simplify_for_match(target_album_raw);
    let item_album_raw = item.collection_name.as_deref().unwrap_or("").trim();
    if !target_album_full.is_empty() && !item_album_raw.is_empty() {
        let item_album_full = crate::lyrics::simplify_for_match(item_album_raw);
        let target_album_base = crate::lyrics::simplify_for_match(&clean_album_base(target_album_raw));
        let item_album_base = crate::lyrics::simplify_for_match(&clean_album_base(item_album_raw));

        if item_album_full == target_album_full {
            score += 110;
        } else if !target_album_base.is_empty() && item_album_base == target_album_base {
            score += 60;
        } else if !target_album_base.is_empty()
            && target_album_base.chars().count() >= 4
            && (item_album_base.contains(&target_album_base)
                || target_album_base.contains(&item_album_base))
        {
            score += 35;
        } else {
            score -= 15;
        }
    }

    // 4. Duration Proximity Score (prefers studio version over 9-minute live arena or sped-up edit)
    if duration_secs.is_finite() && duration_secs > 10.0 {
        if let Some(ms) = item.track_time_millis {
            let cand_secs = (ms as f64) / 1000.0;
            let diff = (cand_secs - duration_secs).abs();
            if diff <= 2.5 {
                score += 30;
            } else if diff <= 6.0 {
                score += 15;
            } else if diff > 35.0 {
                score -= 40;
            } else if diff > 15.0 {
                score -= 15;
            }
        }
    }

    // 5. Anti-Cover / Anti-Karaoke / Anti-Remix Guard (only penalize if user's track/album didn't ask for it!)
    let target_context = format!(
        "{} {}",
        target_track_raw.to_lowercase(),
        target_album_raw.to_lowercase()
    );
    let cand_context = format!(
        "{} {} {}",
        item_track_raw.to_lowercase(),
        item_album_raw.to_lowercase(),
        item.artist_name.as_deref().unwrap_or("").to_lowercase()
    );

    const HARD_DERIVATIVES: &[&str] = &[
        "karaoke",
        "tribute",
        "lullaby",
        "string quartet",
        "made famous",
        "originally performed",
        "piano cover",
        "piano arrangement",
        "8-bit",
        "music box",
        "ringtone",
    ];
    for kw in HARD_DERIVATIVES {
        if cand_context.contains(kw) && !target_context.contains(kw) {
            score -= 140;
        }
    }

    const SOFT_DERIVATIVES: &[&str] = &[
        "remix",
        "jersey club",
        "sped up",
        "slowed",
        "reverb",
        "acoustic",
        "instrumental",
        "live at",
        "live from",
        "apple music live",
        "(live",
        "cover",
    ];
    for kw in SOFT_DERIVATIVES {
        if cand_context.contains(kw) && !target_context.contains(kw) {
            score -= 65;
        }
    }

    // Require strong net confidence so unrelated covers are never returned
    let min_threshold = if target_artist_full.is_empty() { 95 } else { 150 };
    if score >= min_threshold {
        Some(score)
    } else {
        None
    }
}

fn select_best_itunes_candidate<'a>(
    candidates: &'a [ITunesTrackResult],
    track: &str,
    artist: &str,
    album: &str,
    duration_secs: f64,
) -> Option<(&'a ITunesTrackResult, i32)> {
    let mut best: Option<(&'a ITunesTrackResult, i32)> = None;
    for item in candidates {
        if let Some(score) = score_itunes_candidate(item, track, artist, album, duration_secs) {
            if best.is_none_or(|(_, best_score)| score > best_score) {
                best = Some((item, score));
            }
        }
    }
    best
}

fn query_itunes_search(term: &str, limit: usize) -> Vec<ITunesTrackResult> {
    let encoded = urlencoding::encode(term);
    let url = format!("https://itunes.apple.com/search?term={encoded}&entity=song&limit={limit}");
    let Some(json_bytes) = download_url_bytes(&url, 6, "LyricsMenuBar/3.0") else {
        return Vec::new();
    };
    serde_json::from_slice::<ITunesSearchResponse>(&json_bytes)
        .map(|r| r.results)
        .unwrap_or_default()
}

pub fn fetch_itunes_artwork_bytes(
    track: &str,
    artist: &str,
    album: &str,
    duration_secs: f64,
) -> Option<Vec<u8>> {
    let cleaned = clean_track_for_itunes(track);
    let target_track = crate::lyrics::simplify_for_match(&cleaned);
    if target_track.is_empty() {
        return None;
    }

    let artist_trimmed = artist.trim();
    let album_trimmed = album.trim();

    let primary_term = if artist_trimmed.is_empty() {
        cleaned.clone()
    } else {
        format!("{artist_trimmed} {cleaned}")
    };
    let mut candidates = query_itunes_search(&primary_term, 20);

    // If an album is known and we don't yet have an exact album match, do one targeted album-boosted lookup
    let has_exact_album_hit = !album_trimmed.is_empty()
        && select_best_itunes_candidate(&candidates, track, artist_trimmed, album_trimmed, duration_secs)
            .is_some_and(|(cand, _)| {
                let ca = crate::lyrics::simplify_for_match(cand.collection_name.as_deref().unwrap_or(""));
                ca == crate::lyrics::simplify_for_match(album_trimmed)
            });

    if !album_trimmed.is_empty() && !has_exact_album_hit {
        let base_alb = clean_album_base(album_trimmed);
        let alb_term = if artist_trimmed.is_empty() {
            format!("{cleaned} {base_alb}")
        } else {
            format!("{artist_trimmed} {cleaned} {base_alb}")
        };
        let extra = query_itunes_search(&alb_term, 10);
        candidates.extend(extra);
    }

    // Fallback for multi-artist strings ("Artist A, Artist B" or "Artist A & Artist B") when full string returned nothing
    if select_best_itunes_candidate(&candidates, track, artist_trimmed, album_trimmed, duration_secs).is_none()
        && !artist_trimmed.is_empty()
    {
        let primary_art = primary_artist_display(artist_trimmed);
        if primary_art != artist_trimmed {
            let fallback_term = format!("{primary_art} {cleaned}");
            candidates.extend(query_itunes_search(&fallback_term, 15));
        }
    }

    // Try scored candidates in descending score order in case a CDN thumbnail URL 404s
    let mut ranked: Vec<(&ITunesTrackResult, i32)> = candidates
        .iter()
        .filter_map(|item| {
            score_itunes_candidate(item, track, artist_trimmed, album_trimmed, duration_secs)
                .map(|s| (item, s))
        })
        .collect();
    ranked.sort_by(|a, b| b.1.cmp(&a.1));

    let mut tried_urls: Vec<String> = Vec::new();
    for (item, _) in ranked.into_iter().take(4) {
        let Some(art100) = item.artwork_url100.as_deref() else {
            continue;
        };
        if tried_urls.iter().any(|u| u == art100) {
            continue;
        }
        tried_urls.push(art100.to_string());

        let high_res = art100.replace("100x100bb", "600x600bb");
        if let Some(bytes) = download_url_bytes(&high_res, 8, "LyricsMenuBar/3.0") {
            if is_valid_image_bytes(&bytes) {
                return Some(bytes);
            }
        }
        if high_res != art100 {
            if let Some(bytes) = download_url_bytes(art100, 8, "LyricsMenuBar/3.0") {
                if is_valid_image_bytes(&bytes) {
                    return Some(bytes);
                }
            }
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_vibrant_blue_cover_extraction() {
        // 4x4 saturated blue cover
        let mut rgba = Vec::with_capacity(4 * 4 * 4);
        for _ in 0..16 {
            rgba.extend_from_slice(&[20, 90, 230, 255]);
        }
        let theme = extract_waveform_theme_rgba(&rgba, 4, 4);
        assert!(theme.top.b > theme.top.r, "Expected blue dominant: {:?}", theme.top);
        assert!((theme.glow.a - 0.40).abs() < 0.01);
    }

    #[test]
    fn test_grayscale_cover_fallback_monochrome() {
        let mut rgba = Vec::with_capacity(4 * 4 * 4);
        for _ in 0..16 {
            rgba.extend_from_slice(&[128, 128, 128, 255]);
        }
        let theme = extract_waveform_theme_rgba(&rgba, 4, 4);
        assert!((theme.top.r - 1.0).abs() < 0.01 && (theme.top.b - 1.0).abs() < 0.01);
    }

    #[test]
    fn test_sanitize_artwork_url() {
        assert_eq!(
            sanitize_artwork_url("spotify:image:ab67616d0000b273123"),
            Some("https://i.scdn.co/image/ab67616d0000b273123".to_string())
        );
        assert_eq!(sanitize_artwork_url("file:///tmp/x.png"), None);
        assert_eq!(
            sanitize_artwork_url("https://i.scdn.co/image/xyz"),
            Some("https://i.scdn.co/image/xyz".to_string())
        );
    }

    fn mk_cand(track: &str, artist: &str, album: &str, dur_ms: u64, art: &str) -> ITunesTrackResult {
        ITunesTrackResult {
            track_name: Some(track.to_string()),
            artist_name: Some(artist.to_string()),
            collection_name: Some(album.to_string()),
            track_time_millis: Some(dur_ms),
            artwork_url100: Some(art.to_string()),
        }
    }

    #[test]
    fn test_itunes_scoring_sza_broken_clocks_rejects_tributes_and_remixes() {
        let cands = vec![
            mk_cand("Broken Clocks (JERSEY CLUB)", "YOUNGSIMT2R", "Broken Clocks (Jersey Club) - Single", 157728, "art_jersey"),
            mk_cand("Broken Clocks", "Vitamin String Quartet", "VSQ Performs SZA", 191387, "art_vsq"),
            mk_cand("Broken Clocks", "Minecraft & Amos Roddy", "Minecraft Soundtrack", 213750, "art_mc"),
            mk_cand("Broken Clocks", "SZA", "Ctrl", 231261, "art_sza_ctrl"),
        ];
        let best = select_best_itunes_candidate(&cands, "Broken Clocks", "SZA", "Ctrl (Deluxe)", 231.0);
        assert_eq!(best.and_then(|(c, _)| c.artwork_url100.as_deref()), Some("art_sza_ctrl"));
    }

    #[test]
    fn test_itunes_scoring_prefers_exact_album_and_duration() {
        let cands = vec![
            mk_cand("Over", "Lucky Daye", "Over - Single", 205276, "art_single"),
            mk_cand("Over", "Lucky Daye", "Candydrip", 207421, "art_candydrip"),
        ];
        let best = select_best_itunes_candidate(&cands, "Over", "Lucky Daye", "Candydrip", 207.0);
        assert_eq!(best.and_then(|(c, _)| c.artwork_url100.as_deref()), Some("art_candydrip"));

        let sza_cands = vec![
            mk_cand("Kill Bill", "SZA", "SOS", 153947, "art_sos"),
            mk_cand("Kill Bill (Acoustic)", "SZA", "Kill Bill (Acoustic) - Single", 168609, "art_acoustic"),
            mk_cand("Kill Bill", "SZA", "SOS Deluxe: LANA", 153947, "art_lana"),
        ];
        let best_lana = select_best_itunes_candidate(&sza_cands, "Kill Bill", "SZA", "SOS Deluxe: LANA", 154.0);
        assert_eq!(best_lana.and_then(|(c, _)| c.artwork_url100.as_deref()), Some("art_lana"));
    }

    #[test]
    fn test_itunes_scoring_thai_and_short_title_boundaries() {
        let thai_cands = vec![
            mk_cand("ฝนตกไหม (Live At Impact Arena 2023)", "Three Man Down", "Live At Impact Arena 2023", 572375, "art_live"),
            mk_cand("ฝนตกไหม", "Bird Thongchai", "BIRD 22", 236173, "art_bird"),
            mk_cand("ฝนตกไหม", "Three Man Down", "This City Won't Be Lonely Anymore", 261250, "art_studio"),
        ];
        let best_thai = select_best_itunes_candidate(&thai_cands, "ฝนตกไหม", "Three Man Down", "", 261.0);
        assert_eq!(best_thai.and_then(|(c, _)| c.artwork_url100.as_deref()), Some("art_studio"));

        // Short title "Over" must NEVER match "Cover" or "Lover"
        let short_cands = vec![
            mk_cand("Lover", "Lucky Daye", "Candydrip", 200000, "art_lover"),
            mk_cand("Cover", "Lucky Daye", "Candydrip", 200000, "art_cover"),
        ];
        assert!(select_best_itunes_candidate(&short_cands, "Over", "Lucky Daye", "Candydrip", 200.0).is_none());
    }
}
