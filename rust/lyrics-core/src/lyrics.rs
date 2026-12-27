use std::collections::VecDeque;
use std::io::Read;
use std::sync::atomic::{AtomicBool, AtomicI32, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::thread;
use std::time::Duration;

use encoding_rs::WINDOWS_874;
use regex::Regex;
use serde::{Deserialize, Serialize};
use unicode_normalization::UnicodeNormalization;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct LyricWord {
    pub id: u64,
    pub text: String,
    pub start_time: f64,
    pub end_time: f64,
    pub index: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct LyricLine {
    pub id: u64,
    pub time: f64,
    pub end_time: f64,
    pub text: String,
    pub words: Vec<LyricWord>,
    pub is_background_vocal: bool,
}

static NEXT_ID: AtomicU64 = AtomicU64::new(1);

fn next_uid() -> u64 {
    NEXT_ID.fetch_add(1, Ordering::Relaxed)
}

fn is_bg_vocal(text: &str) -> bool {
    let t = text.trim();
    (t.starts_with('(') && t.ends_with(')')) || (t.starts_with('[') && t.ends_with(']'))
}

// MARK: - Phonetic Syllable Weighting (100% Parity + Thai/CJK Aware)

pub fn count_syllables(word: &str) -> usize {
    let cleaned: String = word
        .to_lowercase()
        .trim_matches(|c: char| !c.is_alphanumeric())
        .to_string();
    if cleaned.is_empty() {
        return 1;
    }

    // Non-ASCII heuristic (Thai/CJK/Korean): estimate syllables from base (non-combining) characters
    if !cleaned.is_ascii() {
        let base_chars = cleaned
            .chars()
            .filter(|c| !unicode_normalization::char::is_combining_mark(*c))
            .count();
        return (base_chars / 2).max(1);
    }

    if cleaned.len() <= 3 {
        return 1;
    }

    let is_vowel = |c: char| matches!(c, 'a' | 'e' | 'i' | 'o' | 'u' | 'y');
    let mut count = 0usize;
    let mut prev_was_vowel = false;
    let bytes = cleaned.as_bytes();

    for &b in bytes {
        let v = is_vowel(b as char);
        if v && !prev_was_vowel {
            count += 1;
        }
        prev_was_vowel = v;
    }

    if cleaned.ends_with('e')
        && !cleaned.ends_with("le")
        && !cleaned.ends_with("ee")
        && !cleaned.ends_with("ye")
        && count > 1
    {
        count -= 1;
    }
    if cleaned.ends_with("ed") && !cleaned.ends_with("ted") && !cleaned.ends_with("ded") && count > 1
    {
        count -= 1;
    }

    count.max(1)
}

fn word_weight(word: &str, is_last_in_line: bool) -> f64 {
    let syls = count_syllables(word) as f64;
    let mut weight = syls;
    let lower = word.to_lowercase();
    let trimmed = lower.trim_matches(|c: char| !c.is_alphanumeric());

    let fast_words = [
        "a", "an", "the", "to", "of", "in", "on", "at", "by", "for", "and", "or", "but", "is",
        "am", "are", "was", "it", "i", "im", "i'm", "u", "ur", "my", "me", "we", "he", "she", "ya",
        "da", "de", "la",
    ];
    if fast_words.contains(&trimmed) {
        weight *= 0.55;
    }

    if word.ends_with(',') || word.ends_with(';') || word.ends_with(':') {
        weight += 0.85;
    } else if word.ends_with('.') || word.ends_with('!') || word.ends_with('?') {
        weight += 1.25;
    } else if word.ends_with("...") || word.ends_with('\u{2014}') || word.ends_with('-') {
        weight += 1.4;
    }

    if is_last_in_line {
        weight += 0.6;
    }

    let char_count = trimmed.chars().count();
    if char_count > 6 {
        weight += ((char_count - 6) as f64) * 0.12;
    }
    weight.max(0.35)
}

pub fn compute_word_timings(lines: Vec<LyricLine>, total_duration: f64) -> Vec<LyricLine> {
    if lines.is_empty() {
        return lines;
    }
    let is_unsynced = lines
        .last()
        .is_some_and(|l| l.time == 0.0 && l.end_time == 0.0);
    if is_unsynced {
        return lines;
    }

    let mut out = Vec::with_capacity(lines.len());
    for i in 0..lines.len() {
        let line = &lines[i];
        if !line.words.is_empty() {
            let computed_end = if line.end_time > line.time {
                line.end_time
            } else if i + 1 < lines.len() {
                lines[i + 1].time
            } else {
                line.time + 5.0
            };
            let mut copy = line.clone();
            copy.end_time = computed_end;
            out.push(copy);
            continue;
        }

        let tokens: Vec<&str> = line.text.split_whitespace().collect();
        if tokens.is_empty() {
            out.push(line.clone());
            continue;
        }

        let start_time = line.time;
        let next_start = if i + 1 < lines.len() {
            lines[i + 1].time
        } else if total_duration > start_time {
            total_duration
        } else {
            start_time + 5.0
        };

        let raw_gap = (next_start - start_time).max(0.4);
        let total_syllables: usize = tokens.iter().map(|t| count_syllables(t)).sum();
        let est_singing = (total_syllables as f64) * 0.28 + 0.35;

        let vocal_duration = if raw_gap <= 1.8 {
            let breath = (raw_gap * 0.12).min(0.20);
            (raw_gap - breath).max(0.25)
        } else if raw_gap <= 6.0 {
            let breath = (raw_gap * 0.20).clamp(0.35, 1.2);
            let target = est_singing.max(raw_gap - breath);
            target.min(raw_gap - 0.2)
        } else {
            (est_singing * 1.25).max(4.5).min(raw_gap - 1.5)
        };

        let end_time = start_time + vocal_duration;
        let last_idx = tokens.len() - 1;
        let weights: Vec<f64> = tokens
            .iter()
            .enumerate()
            .map(|(idx, tok)| word_weight(tok, idx == last_idx))
            .collect();
        let total_weight: f64 = weights.iter().sum::<f64>().max(0.001);

        // Enforce monotonic non-inverted timestamps even for rapid multi-word lines
        let min_word = (vocal_duration / (tokens.len() as f64)).min(0.08);
        let raw_durs: Vec<f64> = weights
            .iter()
            .map(|&w| (vocal_duration * (w / total_weight)).max(min_word))
            .collect();
        let dur_sum: f64 = raw_durs.iter().sum::<f64>().max(0.001);
        let scale = vocal_duration / dur_sum;

        let mut words = Vec::with_capacity(tokens.len());
        let mut cur_start = start_time;
        for (idx, tok) in tokens.iter().enumerate() {
            let w_end = if idx == last_idx {
                end_time
            } else {
                (cur_start + raw_durs[idx] * scale).min(end_time)
            };
            words.push(LyricWord {
                id: next_uid(),
                text: (*tok).to_string(),
                start_time: cur_start,
                end_time: w_end.max(cur_start),
                index: idx,
            });
            cur_start = w_end;
        }

        out.push(LyricLine {
            id: line.id,
            time: start_time,
            end_time,
            text: line.text.clone(),
            words,
            is_background_vocal: line.is_background_vocal,
        });
    }
    out
}

// MARK: - Decoding (UTF-8 + Windows-874 Thai + Latin1)

pub fn decode_bytes(bytes: &[u8]) -> String {
    let slice = if bytes.starts_with(&[0xEF, 0xBB, 0xBF]) {
        &bytes[3..]
    } else {
        bytes
    };
    if let Ok(s) = std::str::from_utf8(slice) {
        return s.replace('\u{FEFF}', "");
    }
    let (decoded, _, had_errors) = WINDOWS_874.decode(slice);
    if !had_errors {
        return decoded.into_owned();
    }
    slice.iter().map(|&b| b as char).collect()
}

fn decode_xml_entities(s: &str) -> String {
    if !s.contains('&') {
        return s.to_string();
    }
    s.replace("&amp;", "&")
        .replace("&apos;", "'")
        .replace("&#39;", "'")
        .replace("&quot;", "\"")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
}

// MARK: - Parsers (LRC, eLRC, TTML, Plain)

fn offset_regex() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"(?i)\[offset:\s*([+-]?\d+)\]").unwrap())
}

fn leading_tag_regex() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"^\s*\[(\d+):(\d+(?:\.\d+)?)\]").unwrap())
}

fn html_tag_regex() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"<[^>]+>").unwrap())
}

/// Matched-delimiter inline eLRC timestamp finder: `<mm:ss.xx>`, `(mm:ss.xx)`, or `[mm:ss.xx]`
fn inline_elrc_tag_regex() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(r"<(\d+):(\d+(?:\.\d+)?)>|\((\d+):(\d+(?:\.\d+)?)\)|\[(\d+):(\d+(?:\.\d+)?)\]")
            .unwrap()
    })
}

fn ttml_p_tag_regex() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r#"(?s)<p\b([^>]*)>(.*?)</p>"#).unwrap())
}

fn ttml_span_tag_regex() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r#"(?s)<span\b([^>]*)>([^<]*)</span>"#).unwrap())
}

fn extract_xml_attr<'a>(attrs: &'a str, key: &str) -> Option<&'a str> {
    let bytes = attrs.as_bytes();
    let klen = key.len();
    let mut idx = 0usize;
    while idx + klen + 2 <= bytes.len() {
        if let Some(rel) = attrs[idx..].find(key) {
            let pos = idx + rel;
            let boundary_ok = pos == 0 || bytes[pos - 1].is_ascii_whitespace();
            let after_key = pos + klen;
            if boundary_ok && after_key + 1 < bytes.len() && bytes[after_key] == b'=' {
                let quote = bytes[after_key + 1];
                if quote == b'"' || quote == b'\'' {
                    let rest = &attrs[after_key + 2..];
                    if let Some(end) = rest.find(quote as char) {
                        return Some(&rest[..end]);
                    }
                }
            }
            idx = pos + 1;
        } else {
            break;
        }
    }
    None
}

fn parse_elrc_line(content: &str, line_start: f64) -> Option<(String, Vec<LyricWord>)> {
    let re = inline_elrc_tag_regex();
    let mut tags: Vec<(usize, usize, f64)> = Vec::new();
    for cap in re.captures_iter(content) {
        let Some(full) = cap.get(0) else { continue };
        let (min_s, sec_s) = if let (Some(m), Some(s)) = (cap.get(1), cap.get(2)) {
            (m.as_str(), s.as_str())
        } else if let (Some(m), Some(s)) = (cap.get(3), cap.get(4)) {
            (m.as_str(), s.as_str())
        } else if let (Some(m), Some(s)) = (cap.get(5), cap.get(6)) {
            (m.as_str(), s.as_str())
        } else {
            continue;
        };
        let (Ok(min), Ok(sec)) = (min_s.parse::<f64>(), sec_s.parse::<f64>()) else {
            continue;
        };
        if min.is_finite() && sec.is_finite() {
            tags.push((full.start(), full.end(), min * 60.0 + sec));
        }
    }
    if tags.is_empty() {
        return None;
    }

    let mut words: Vec<LyricWord> = Vec::new();
    let mut full_text = String::new();

    // Preserve any leading text before the first inline timestamp
    if tags[0].0 > 0 {
        let prefix = &content[..tags[0].0];
        let trimmed = prefix.trim();
        if !trimmed.is_empty() {
            let end_t = tags[0].2.max(line_start + 0.1);
            words.push(LyricWord {
                id: next_uid(),
                text: trimmed.to_string(),
                start_time: line_start,
                end_time: end_t,
                index: 0,
            });
            full_text.push_str(prefix);
        }
    }

    for i in 0..tags.len() {
        let (_, tag_end, word_start) = tags[i];
        let next_start_byte = if i + 1 < tags.len() {
            tags[i + 1].0
        } else {
            content.len()
        };
        let raw_token = &content[tag_end..next_start_byte];
        let trimmed = raw_token.trim();
        if trimmed.is_empty() {
            full_text.push_str(raw_token);
            continue;
        }
        let next_word_start = if i + 1 < tags.len() {
            tags[i + 1].2
        } else {
            word_start + 0.8
        };

        let is_latin_syllable = words
            .last()
            .and_then(|w| w.text.chars().last())
            .is_some_and(|c| c.is_ascii_alphabetic())
            && trimmed
                .chars()
                .next()
                .is_some_and(|c| c.is_ascii_alphabetic());
        let is_continuation =
            is_latin_syllable && !raw_token.starts_with(' ') && !full_text.ends_with(' ');
        if is_continuation {
            if let Some(last) = words.last_mut() {
                last.text.push_str(trimmed);
                last.end_time = last.end_time.max((word_start + 0.1).max(next_word_start));
            }
        } else {
            let idx = words.len();
            words.push(LyricWord {
                id: next_uid(),
                text: trimmed.to_string(),
                start_time: word_start,
                end_time: (word_start + 0.1).max(next_word_start),
                index: idx,
            });
        }
        full_text.push_str(raw_token);
    }

    if words.is_empty() {
        None
    } else {
        Some((full_text.trim().to_string(), words))
    }
}

fn parse_timestamp(s: &str) -> Option<f64> {
    let t = s.trim();
    let val = if let Some(ms_str) = t.strip_suffix("ms") {
        ms_str.parse::<f64>().ok().map(|v| v / 1000.0)
    } else if let Some(sec_str) = t.strip_suffix('s') {
        sec_str.parse::<f64>().ok()
    } else {
        let parts: Vec<&str> = t.split(':').collect();
        match parts.len() {
            3 => {
                let h = parts[0].parse::<f64>().ok()?;
                let m = parts[1].parse::<f64>().ok()?;
                let s = parts[2].parse::<f64>().ok()?;
                Some(h * 3600.0 + m * 60.0 + s)
            }
            2 => {
                let m = parts[0].parse::<f64>().ok()?;
                let s = parts[1].parse::<f64>().ok()?;
                Some(m * 60.0 + s)
            }
            _ => t.parse::<f64>().ok(),
        }
    }?;
    if val.is_finite() && val >= 0.0 {
        Some(val)
    } else {
        None
    }
}

pub fn parse_ttml(ttml: &str) -> Vec<LyricLine> {
    let mut lines = Vec::new();
    for cap in ttml_p_tag_regex().captures_iter(ttml) {
        let attrs = &cap[1];
        let Some(begin_s) = extract_xml_attr(attrs, "begin") else {
            continue;
        };
        let Some(end_s) = extract_xml_attr(attrs, "end") else {
            continue;
        };
        let (Some(start_time), Some(end_time)) = (parse_timestamp(begin_s), parse_timestamp(end_s))
        else {
            continue;
        };
        let inner = &cap[2];

        let mut words = Vec::new();
        let mut full_text = String::new();
        for sm in ttml_span_tag_regex().captures_iter(inner) {
            let s_attrs = &sm[1];
            let (Some(bs), Some(es)) = (
                extract_xml_attr(s_attrs, "begin"),
                extract_xml_attr(s_attrs, "end"),
            ) else {
                continue;
            };
            if let (Some(ws), Some(we)) = (parse_timestamp(bs), parse_timestamp(es)) {
                let decoded = decode_xml_entities(&sm[2]);
                let wt = decoded.trim();
                if !wt.is_empty() {
                    if !full_text.is_empty() {
                        full_text.push(' ');
                    }
                    full_text.push_str(wt);
                    let idx = words.len();
                    words.push(LyricWord {
                        id: next_uid(),
                        text: wt.to_string(),
                        start_time: ws,
                        end_time: we.max(ws),
                        index: idx,
                    });
                }
            }
        }
        if !words.is_empty() {
            let bg = is_bg_vocal(&full_text);
            lines.push(LyricLine {
                id: next_uid(),
                time: start_time,
                end_time: end_time.max(start_time),
                text: full_text,
                words,
                is_background_vocal: bg,
            });
            continue;
        }

        let stripped = html_tag_regex().replace_all(inner, "");
        let clean = decode_xml_entities(stripped.trim());
        if !clean.is_empty() {
            let bg = is_bg_vocal(&clean);
            lines.push(LyricLine {
                id: next_uid(),
                time: start_time,
                end_time: end_time.max(start_time),
                text: clean,
                words: Vec::new(),
                is_background_vocal: bg,
            });
        }
    }

    lines.sort_by(|a, b| a.time.total_cmp(&b.time));
    compute_word_timings(lines, 0.0)
}

pub fn parse_lrc(lrc: &str) -> Vec<LyricLine> {
    let clean_lrc = lrc.replace('\u{FEFF}', "");
    if clean_lrc.contains("<tt") || clean_lrc.contains("<p ") {
        let ttml = parse_ttml(&clean_lrc);
        if !ttml.is_empty() {
            return ttml;
        }
    }

    // LRC spec: [offset:+500] shifts lyrics EARLIER by 500ms; [offset:-500] delays by 500ms
    let time_offset: f64 = offset_regex()
        .captures(&clean_lrc)
        .and_then(|c| c[1].parse::<f64>().ok())
        .map(|ms| -ms / 1000.0)
        .unwrap_or(0.0);

    let mut result = Vec::new();
    let lead_re = leading_tag_regex();
    for raw_line in clean_lrc.lines() {
        let trimmed = raw_line.trim();
        if trimmed.is_empty() {
            continue;
        }
        if trimmed.starts_with('[')
            && !trimmed.as_bytes().get(1).is_some_and(|b| b.is_ascii_digit())
        {
            continue;
        }

        // Parse ONLY consecutive leading [mm:ss.xx] line tags so inline [mm:ss.xx] eLRC word tags stay intact
        let mut raw_line_times: Vec<f64> = Vec::new();
        let mut rest = trimmed;
        while let Some(cap) = lead_re.captures(rest) {
            let Some(m0) = cap.get(0) else { break };
            if let (Ok(min), Ok(sec)) = (cap[1].parse::<f64>(), cap[2].parse::<f64>()) {
                if min.is_finite() && sec.is_finite() {
                    raw_line_times.push((min * 60.0 + sec).max(0.0));
                }
            }
            rest = &rest[m0.end()..];
        }
        if raw_line_times.is_empty() {
            continue;
        }

        let line_content = rest.trim();
        let first_raw_time = raw_line_times[0];
        let elrc_data = parse_elrc_line(line_content, first_raw_time);
        let clean_text = elrc_data
            .as_ref()
            .map(|(t, _)| t.clone())
            .unwrap_or_else(|| html_tag_regex().replace_all(line_content, "").trim().to_string());
        let bg = is_bg_vocal(&clean_text);

        for &raw_t in &raw_line_times {
            let line_time = (raw_t + time_offset).max(0.0);
            let shift = raw_t - first_raw_time;
            if let Some((_, ref base_words)) = elrc_data {
                if !base_words.is_empty() {
                    let adjusted: Vec<LyricWord> = base_words
                        .iter()
                        .map(|w| LyricWord {
                            id: next_uid(),
                            text: w.text.clone(),
                            start_time: (w.start_time + time_offset + shift).max(0.0),
                            end_time: (w.end_time + time_offset + shift).max(0.0),
                            index: w.index,
                        })
                        .collect();
                    let line_end = adjusted
                        .last()
                        .map(|w| w.end_time)
                        .unwrap_or(line_time + 3.0);
                    result.push(LyricLine {
                        id: next_uid(),
                        time: line_time,
                        end_time: line_end.max(line_time),
                        text: clean_text.clone(),
                        words: adjusted,
                        is_background_vocal: bg,
                    });
                    continue;
                }
            }
            result.push(LyricLine {
                id: next_uid(),
                time: line_time,
                end_time: 0.0,
                text: clean_text.clone(),
                words: Vec::new(),
                is_background_vocal: bg,
            });
        }
    }

    result.sort_by(|a, b| a.time.total_cmp(&b.time));
    compute_word_timings(result, 0.0)
}

pub fn parse_plain(text: &str) -> Vec<LyricLine> {
    let mut body = text.to_string();
    if body.starts_with("Paroles de la chanson") {
        for sep in ["\r\n\n", "\n\n"] {
            if let Some(pos) = body.find(sep) {
                body = body[pos + sep.len()..].to_string();
                break;
            }
        }
    }
    body.lines()
        .map(|l| l.trim())
        .filter(|l| !l.is_empty())
        .map(|l| LyricLine {
            id: next_uid(),
            time: 0.0,
            end_time: 0.0,
            text: l.to_string(),
            words: Vec::new(),
            is_background_vocal: is_bg_vocal(l),
        })
        .collect()
}

// MARK: - Fuzzy Track Matching (Preserves Thai Vowels/Tones & Japanese Dakuten!)

fn is_latin_combining_diacritic(c: char) -> bool {
    matches!(c, '\u{0300}'..='\u{036F}')
}

pub fn simplify_for_match(s: &str) -> String {
    // Strip ONLY Latin combining accents (e.g. é -> e) while keeping Thai vowels/tones & Japanese dakuten intact!
    let stripped: String = s
        .nfd()
        .filter(|c| !is_latin_combining_diacritic(*c))
        .nfc()
        .collect();
    let replaced = stripped
        .to_lowercase()
        .replace(['-', '(', ')', '.', '[', ']', '_', '•', '|'], " ")
        .replace(['\'', '"', '’', '‘'], "");
    replaced.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn clean_streaming_title(track: &str) -> String {
    let mut clean = track.trim().to_string();
    for marker in [
        " (Official Music Video)",
        " (Official Video)",
        " (Official Audio)",
        " (Official Lyric Video)",
        " [Official Video]",
        " [Official Audio]",
        " [Lyrics]",
        " (Lyrics)",
        " - Topic",
    ] {
        if let Some(pos) = clean.to_lowercase().find(&marker.to_lowercase()) {
            if pos > 0 && clean.is_char_boundary(pos) {
                clean.truncate(pos);
            }
        }
    }
    if let Some(idx) = clean.find(" - ") {
        if idx > 0 {
            clean.truncate(idx);
        }
    }
    if let Some(idx) = clean.find(" (") {
        if idx > 0 {
            clean.truncate(idx);
        }
    }
    let trimmed = clean.trim();
    if trimmed.is_empty() {
        track.trim().to_string()
    } else {
        trimmed.to_string()
    }
}

fn clean_streaming_artist(artist: &str) -> String {
    let trimmed = artist.trim();
    if let Some(stripped) = trimmed.strip_suffix(" - Topic") {
        return stripped.trim().to_string();
    }
    if let Some(stripped) = trimmed.strip_suffix("VEVO") {
        if !stripped.trim().is_empty() {
            return stripped.trim().to_string();
        }
    }
    trimmed.to_string()
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(i32)]
pub enum LyricsStatus {
    Idle = 0,
    Loading = 1,
    Synced = 2,
    Unsynced = 3,
    Instrumental = 4,
    NotFound = 5,
    SkippedNonMusic = 6,
}

fn contains_ascii_word(haystack: &str, needle: &str) -> bool {
    let bytes = haystack.as_bytes();
    let nlen = needle.len();
    let mut start = 0usize;
    while let Some(rel) = haystack[start..].find(needle) {
        let pos = start + rel;
        let left_ok = pos == 0 || !bytes[pos - 1].is_ascii_alphanumeric();
        let right_ok = pos + nlen >= bytes.len() || !bytes[pos + nlen].is_ascii_alphanumeric();
        if left_ok && right_ok {
            return true;
        }
        start = pos + 1;
    }
    false
}

fn is_likely_non_music_youtube(track: &str, artist: &str, duration: f64) -> bool {
    let lower_t = track.to_lowercase();
    let lower_a = artist.to_lowercase();

    // Positive music signals override heuristics
    let has_music_signal = lower_a.ends_with("- topic")
        || lower_a.ends_with("vevo")
        || lower_t.contains("official music video")
        || lower_t.contains("official audio")
        || lower_t.contains("official mv")
        || lower_t.contains("lyric")
        || lower_t.contains("visualizer")
        || lower_t.contains(" feat.")
        || lower_t.contains(" ft.")
        || lower_t.contains("(mv)")
        || lower_t.contains("[mv]")
        || contains_ascii_word(&lower_t, "ost");
    if has_music_signal {
        return false;
    }

    // Long non-music video (> 15 minutes) without explicit music tags
    if duration > 900.0 {
        return true;
    }

    // Strict ASCII word-boundary block words (avoids false positives like "Preview" or "How to Save a Life")
    const STRICT_ASCII_BLOCK: &[&str] = &[
        "review",
        "unboxing",
        "walkthrough",
        "tutorial",
        "podcast",
        "vlog",
        "gameplay",
        "let's play",
        "interview",
        "documentary",
        "test drive",
        "hands-on",
        "benchmark",
        "tier list",
        "livestream",
    ];
    if STRICT_ASCII_BLOCK
        .iter()
        .any(|kw| contains_ascii_word(&lower_t, kw))
    {
        return true;
    }

    // Unambiguous Thai non-music keywords
    const THAI_BLOCK: &[&str] = &["รีวิว", "แกะกล่อง", "สัมภาษณ์", "ทดลองขับ"];
    if THAI_BLOCK.iter().any(|kw| lower_t.contains(kw)) {
        return true;
    }

    // Ambiguous phrases ("how to", "highlights", "สอน", "วิธี", "ข่าว") only gate when long (>6m) or unknown artist
    if duration > 360.0 || artist.trim().is_empty() {
        if contains_ascii_word(&lower_t, "how to")
            || contains_ascii_word(&lower_t, "highlights")
            || lower_t.contains("วิธี")
            || lower_t.contains("สอน")
            || lower_t.contains("ข่าว")
        {
            return true;
        }
    }

    // Ultra-long YouTube clickbait title without music signal
    if track.chars().count() > 110 {
        return true;
    }
    false
}

fn extract_version_tag(raw: &str) -> Option<&'static str> {
    let lower = raw.to_lowercase();
    for tag in [
        "instrumental",
        "acoustic",
        "unplugged",
        "remix",
        "slowed",
        "sped up",
        "live",
        "cover",
        "karaoke",
    ] {
        if contains_ascii_word(&lower, tag) {
            return Some(tag);
        }
    }
    None
}

fn token_contained(haystack: &str, needle: &str) -> bool {
    if haystack == needle {
        return true;
    }
    let min_len = haystack.chars().count().min(needle.chars().count());
    let max_len = haystack.chars().count().max(needle.chars().count()).max(1);
    if min_len < 3 {
        return false;
    }
    let ratio = (min_len as f64) / (max_len as f64);
    let (big, small) = if haystack.len() >= needle.len() {
        (haystack, needle)
    } else {
        (needle, haystack)
    };
    if !big.contains(small) {
        return false;
    }
    // Require either substantial length overlap (>= 45%) or clean space-delimited word boundary
    if ratio >= 0.45 {
        return true;
    }
    big.split_whitespace().any(|w| w == small)
        || big.starts_with(&format!("{small} "))
        || big.ends_with(&format!(" {small}"))
        || big.contains(&format!(" {small} "))
}

fn match_score(
    track_name: Option<&str>,
    artist_name: Option<&str>,
    expected_track: &str,
    expected_artist: &str,
) -> u8 {
    let Some(t) = track_name else { return 0 };
    let st = simplify_for_match(t);
    let s_exp_t = simplify_for_match(expected_track);
    if st.is_empty() || s_exp_t.is_empty() {
        return 0;
    }

    let track_exact = st == s_exp_t;
    let track_sub = !track_exact && token_contained(&st, &s_exp_t);
    if !track_exact && !track_sub {
        return 0;
    }

    let s_exp_a = simplify_for_match(expected_artist);
    if s_exp_a.is_empty() {
        // When artist is missing, require exact normalized title match to prevent false positives!
        return if track_exact { 2 } else { 0 };
    }
    let Some(a) = artist_name else { return 0 };
    let sa = simplify_for_match(a);
    if sa.is_empty() {
        return 0;
    }

    let artist_exact = sa == s_exp_a;
    let artist_sub = !artist_exact && token_contained(&sa, &s_exp_a);
    if !artist_exact && !artist_sub {
        return 0;
    }

    match (track_exact, artist_exact) {
        (true, true) => 4,
        (true, false) | (false, true) => 3,
        (false, false) => 2,
    }
}

fn composite_candidate_score(
    res: &LrcResult,
    expected_track: &str,
    expected_artist: &str,
    expected_duration: f64,
    expected_version: Option<&str>,
) -> i32 {
    let lex = match_score(
        res.track_name.as_deref(),
        res.artist_name.as_deref(),
        expected_track,
        expected_artist,
    );
    if lex == 0 {
        return 0;
    }
    let mut score: i32 = (lex as i32) * 100;

    if expected_duration > 0.0 {
        if let Some(cand_dur) = res.duration.filter(|d| d.is_finite() && *d > 0.0) {
            let diff = (cand_dur - expected_duration).abs();
            if diff <= 2.0 {
                score += 250;
            } else if diff <= 5.0 {
                score += 150;
            } else if diff <= 12.0 {
                score += 40;
            } else if diff <= 30.0 {
                score -= 30;
            } else if diff > 45.0 {
                score -= 220;
            }
        }
    }

    let cand_ver = res.track_name.as_deref().and_then(extract_version_tag);
    match (expected_version, cand_ver) {
        (Some(ev), Some(cv)) if ev == cv => score += 120,
        (None, Some(_)) | (Some(_), None) | (Some(_), Some(_)) => score -= 160,
        (None, None) => {}
    }

    if res.synced_lyrics.as_deref().is_some_and(|s| !s.is_empty()) {
        score += 100;
    }
    if score < 150 {
        0
    } else {
        score
    }
}

pub fn is_matching_track(
    track_name: Option<&str>,
    artist_name: Option<&str>,
    expected_track: &str,
    expected_artist: &str,
) -> bool {
    match_score(track_name, artist_name, expected_track, expected_artist) > 0
}

// MARK: - Zero-Copy Arc LRU Cache & Bounded Concurrent Multi-Source Fetcher

#[derive(Clone)]
struct CachedLyricsEntry {
    status: LyricsStatus,
    lines: Arc<Vec<LyricLine>>,
}

struct LruLyricsCache {
    cap: usize,
    entries: VecDeque<(String, CachedLyricsEntry)>,
}

impl LruLyricsCache {
    fn new(cap: usize) -> Self {
        Self {
            cap,
            entries: VecDeque::with_capacity(cap),
        }
    }

    fn get(&mut self, key: &str) -> Option<CachedLyricsEntry> {
        if let Some(pos) = self.entries.iter().position(|(k, _)| k == key) {
            if let Some(item) = self.entries.remove(pos) {
                let val = item.1.clone();
                self.entries.push_front(item);
                return Some(val);
            }
        }
        None
    }

    fn insert(&mut self, key: String, val: CachedLyricsEntry) {
        if let Some(pos) = self.entries.iter().position(|(k, _)| k == &key) {
            self.entries.remove(pos);
        }
        if self.entries.len() >= self.cap {
            self.entries.pop_back();
        }
        self.entries.push_front((key, val));
    }
}

#[derive(Debug, Clone)]
pub struct LyricsEndpoints {
    pub lrclib_search: String,
    pub lrclib_get: String,
    pub lyrics_ovh: String,
}

impl Default for LyricsEndpoints {
    fn default() -> Self {
        Self {
            lrclib_search: "https://lrclib.net/api/search".to_string(),
            lrclib_get: "https://lrclib.net/api/get".to_string(),
            lyrics_ovh: "https://api.lyrics.ovh/v1".to_string(),
        }
    }
}

#[derive(Deserialize)]
struct LrcResult {
    #[serde(rename = "trackName")]
    track_name: Option<String>,
    #[serde(rename = "artistName")]
    artist_name: Option<String>,
    #[serde(rename = "albumName")]
    #[allow(dead_code)]
    album_name: Option<String>,
    duration: Option<f64>,
    instrumental: Option<bool>,
    #[serde(rename = "syncedLyrics")]
    synced_lyrics: Option<String>,
    #[serde(rename = "plainLyrics")]
    plain_lyrics: Option<String>,
}

#[derive(Deserialize)]
struct OvhResult {
    lyrics: Option<String>,
}

enum LrcFetchResult {
    Lines(Vec<LyricLine>, bool), // (lines, is_synced)
    Instrumental,
    Empty,
}

fn fetch_url_text(url: &str) -> Option<String> {
    let ua = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36";
    let resp = crate::shared_https_agent()
        .get(url)
        .timeout(Duration::from_secs(12))
        .set("User-Agent", ua)
        .call()
        .ok()?;
    if resp.status() != 200 {
        return None;
    }
    let mut bytes = Vec::new();
    resp.into_reader()
        .take(4 * 1024 * 1024)
        .read_to_end(&mut bytes)
        .ok()?;
    Some(decode_bytes(&bytes))
}

fn lrclib_search(
    endpoint: &str,
    query: &str,
    expected_track: &str,
    expected_artist: &str,
    expected_duration: f64,
    expected_version: Option<&str>,
) -> LrcFetchResult {
    let encoded = urlencoding::encode(query);
    let url = format!("{endpoint}?q={encoded}");
    let Some(text) = fetch_url_text(&url) else {
        return LrcFetchResult::Empty;
    };
    let Ok(results) = serde_json::from_str::<Vec<LrcResult>>(&text) else {
        return LrcFetchResult::Empty;
    };
    let mut scored: Vec<(i32, LrcResult)> = results
        .into_iter()
        .filter_map(|r| {
            let sc = composite_candidate_score(
                &r,
                expected_track,
                expected_artist,
                expected_duration,
                expected_version,
            );
            if sc > 0 {
                Some((sc, r))
            } else {
                None
            }
        })
        .collect();
    scored.sort_by(|a, b| b.0.cmp(&a.0));

    if let Some(lines) = scored.iter().find_map(|(_, r)| {
        let synced = r.synced_lyrics.as_deref().filter(|s| !s.is_empty())?;
        let parsed = parse_lrc(synced);
        if parsed.is_empty() { None } else { Some(parsed) }
    }) {
        return LrcFetchResult::Lines(lines, true);
    }
    if let Some(lines) = scored.iter().find_map(|(_, r)| {
        let plain = r.plain_lyrics.as_deref().filter(|s| !s.is_empty())?;
        let parsed = parse_plain(plain);
        if parsed.is_empty() { None } else { Some(parsed) }
    }) {
        return LrcFetchResult::Lines(lines, false);
    }
    if scored
        .first()
        .is_some_and(|(_, r)| r.instrumental == Some(true))
    {
        return LrcFetchResult::Instrumental;
    }
    LrcFetchResult::Empty
}

fn lrclib_get(
    endpoint: &str,
    track: &str,
    artist: &str,
    album: &str,
    duration: f64,
) -> LrcFetchResult {
    let mut url = format!(
        "{endpoint}?track_name={}&artist_name={}&album_name={}",
        urlencoding::encode(track),
        urlencoding::encode(artist),
        urlencoding::encode(album),
    );
    if duration.is_finite() && duration > 10.0 {
        url.push_str(&format!("&duration={}", duration.round() as i64));
    }
    let Some(text) = fetch_url_text(&url) else {
        return LrcFetchResult::Empty;
    };
    let Ok(res) = serde_json::from_str::<LrcResult>(&text) else {
        return LrcFetchResult::Empty;
    };
    if !is_matching_track(
        res.track_name.as_deref(),
        res.artist_name.as_deref(),
        track,
        artist,
    ) {
        return LrcFetchResult::Empty;
    }
    if let Some(synced) = res.synced_lyrics.as_deref().filter(|s| !s.is_empty()) {
        let lines = parse_lrc(synced);
        if !lines.is_empty() {
            return LrcFetchResult::Lines(lines, true);
        }
    }
    if let Some(plain) = res.plain_lyrics.as_deref().filter(|s| !s.is_empty()) {
        let lines = parse_plain(plain);
        if !lines.is_empty() {
            return LrcFetchResult::Lines(lines, false);
        }
    }
    if res.instrumental == Some(true) {
        return LrcFetchResult::Instrumental;
    }
    LrcFetchResult::Empty
}

fn ovh_fetch(endpoint: &str, track: &str, artist: &str) -> Vec<LyricLine> {
    if artist.is_empty() {
        return Vec::new();
    }
    let url = format!(
        "{endpoint}/{}/{}",
        urlencoding::encode(artist),
        urlencoding::encode(track),
    );
    let Some(text) = fetch_url_text(&url) else {
        return Vec::new();
    };
    let Ok(res) = serde_json::from_str::<OvhResult>(&text) else {
        return Vec::new();
    };
    res.lyrics
        .as_deref()
        .filter(|s| !s.is_empty())
        .map(parse_plain)
        .unwrap_or_default()
}

pub type LyricsReadyCallback = extern "C" fn(ctx: usize, request_id: u64);

struct LoadingGuard {
    engine: Arc<LyricsEngine>,
    my_id: u64,
}

impl Drop for LoadingGuard {
    fn drop(&mut self) {
        self.engine.active_fetches.fetch_sub(1, Ordering::AcqRel);
        let _commit = self.engine.commit_lock.lock().unwrap_or_else(|e| e.into_inner());
        if self.engine.request_id.load(Ordering::Acquire) == self.my_id {
            self.engine.is_loading.store(false, Ordering::Release);
        }
    }
}

pub struct LyricsEngine {
    pub current_lines: Mutex<Arc<Vec<LyricLine>>>,
    pub is_loading: AtomicBool,
    status: AtomicI32,
    request_id: AtomicU64,
    active_fetches: AtomicUsize,
    commit_lock: Mutex<()>,
    last_query: Mutex<String>,
    cache: Mutex<LruLyricsCache>,
    pub endpoints: Mutex<LyricsEndpoints>,
}

impl LyricsEngine {
    pub fn new() -> Self {
        Self {
            current_lines: Mutex::new(Arc::new(Vec::new())),
            is_loading: AtomicBool::new(false),
            status: AtomicI32::new(LyricsStatus::Idle as i32),
            request_id: AtomicU64::new(0),
            active_fetches: AtomicUsize::new(0),
            commit_lock: Mutex::new(()),
            last_query: Mutex::new(String::new()),
            cache: Mutex::new(LruLyricsCache::new(100)),
            endpoints: Mutex::new(LyricsEndpoints::default()),
        }
    }

    pub fn get_status(&self) -> LyricsStatus {
        match self.status.load(Ordering::Acquire) {
            1 => LyricsStatus::Loading,
            2 => LyricsStatus::Synced,
            3 => LyricsStatus::Unsynced,
            4 => LyricsStatus::Instrumental,
            5 => LyricsStatus::NotFound,
            6 => LyricsStatus::SkippedNonMusic,
            _ => LyricsStatus::Idle,
        }
    }

    fn set_status(&self, s: LyricsStatus) {
        self.status.store(s as i32, Ordering::Release);
    }

    pub fn clear(&self) {
        let _commit = self.commit_lock.lock().unwrap_or_else(|e| e.into_inner());
        self.request_id.fetch_add(1, Ordering::AcqRel);
        self.is_loading.store(false, Ordering::Release);
        self.set_status(LyricsStatus::Idle);
        self.last_query
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clear();
        *self.current_lines.lock().unwrap_or_else(|e| e.into_inner()) = Arc::new(Vec::new());
    }

    pub fn set_endpoints(&self, lrclib_search: &str, lrclib_get: &str, lyrics_ovh: &str) {
        let mut ep = self.endpoints.lock().unwrap_or_else(|e| e.into_inner());
        if !lrclib_search.is_empty() {
            ep.lrclib_search = lrclib_search.to_string();
        }
        if !lrclib_get.is_empty() {
            ep.lrclib_get = lrclib_get.to_string();
        }
        if !lyrics_ovh.is_empty() {
            ep.lyrics_ovh = lyrics_ovh.to_string();
        }
    }

    pub fn snapshot(&self) -> Arc<Vec<LyricLine>> {
        self.current_lines
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
    }

    /// Returns true on synchronous cache hit or immediate classification (caller can read state right away).
    #[allow(clippy::too_many_arguments)]
    pub fn fetch_lyrics(
        self: &Arc<Self>,
        track_name: &str,
        artist_name: &str,
        album_name: &str,
        duration: f64,
        is_strict_music_source: bool,
        ctx: usize,
        callback: Option<LyricsReadyCallback>,
    ) -> bool {
        if track_name.trim().is_empty() {
            self.clear();
            return false;
        }
        let cleaned_artist = clean_streaming_artist(artist_name);
        let safe_dur = if duration.is_finite() && duration > 0.0 {
            duration
        } else {
            0.0
        };
        let dur_bucket = if safe_dur > 0.0 {
            (safe_dur / 5.0).round() as i64
        } else {
            0
        };
        let query_key = format!(
            "{}\0{}\0{}\0{}\0{}",
            track_name.trim().to_lowercase(),
            cleaned_artist.to_lowercase(),
            album_name.trim().to_lowercase(),
            dur_bucket,
            if is_strict_music_source { "1" } else { "0" }
        );

        let my_id: u64;
        {
            let _commit = self.commit_lock.lock().unwrap_or_else(|e| e.into_inner());
            {
                let mut last_q = self.last_query.lock().unwrap_or_else(|e| e.into_inner());
                if *last_q == query_key {
                    return false;
                }
                *last_q = query_key.clone();
            }

            my_id = self.request_id.fetch_add(1, Ordering::AcqRel) + 1;

            // Non-music YouTube gating: zero network calls for reviews/podcasts/tutorials
            if !is_strict_music_source
                && is_likely_non_music_youtube(track_name, artist_name, safe_dur)
            {
                *self.current_lines.lock().unwrap_or_else(|e| e.into_inner()) = Arc::new(Vec::new());
                self.is_loading.store(false, Ordering::Release);
                self.set_status(LyricsStatus::SkippedNonMusic);
                return true;
            }

            // Explicit instrumental track title marker (do NOT skip karaoke tracks!)
            if let Some("instrumental") = extract_version_tag(track_name) {
                *self.current_lines.lock().unwrap_or_else(|e| e.into_inner()) = Arc::new(Vec::new());
                self.is_loading.store(false, Ordering::Release);
                self.set_status(LyricsStatus::Instrumental);
                return true;
            }

            {
                let mut cache = self.cache.lock().unwrap_or_else(|e| e.into_inner());
                if let Some(hit) = cache.get(&query_key) {
                    *self.current_lines.lock().unwrap_or_else(|e| e.into_inner()) = hit.lines;
                    self.set_status(hit.status);
                    self.is_loading.store(false, Ordering::Release);
                    return true;
                }
            }

            *self.current_lines.lock().unwrap_or_else(|e| e.into_inner()) = Arc::new(Vec::new());
            self.set_status(LyricsStatus::Loading);
            self.is_loading.store(true, Ordering::Release);
        }

        // Cap concurrent fetch coordinators to prevent unbounded thread bombs during rapid skipping
        if self.active_fetches.fetch_add(1, Ordering::AcqRel) >= 6 {
            self.active_fetches.fetch_sub(1, Ordering::AcqRel);
            self.is_loading.store(false, Ordering::Release);
            self.set_status(LyricsStatus::NotFound);
            self.last_query
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .clear();
            if let Some(cb) = callback {
                cb(ctx, my_id);
            }
            return false;
        }

        let expected_version = extract_version_tag(track_name);
        let clean_track = clean_streaming_title(track_name);
        let orig_track = track_name.trim().to_string();
        let artist = cleaned_artist;
        let album = album_name.trim().to_string();
        let ep = self
            .endpoints
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone();
        let engine = self.clone();

        let spawn_res = thread::Builder::new().name("lyrics-fetch".into()).spawn(move || {
            let _guard = LoadingGuard {
                engine: engine.clone(),
                my_id,
            };

            let dup_titles = clean_track.eq_ignore_ascii_case(&orig_track);

            // Phase 1: Race deduplicated duration-aware LRCLib queries
            let (tx, rx) = std::sync::mpsc::channel::<(usize, LrcFetchResult)>();
            let mut expected_p1 = 0usize;

            if !artist.is_empty() {
                expected_p1 += 1;
                let tx0 = tx.clone();
                let ep_get = ep.lrclib_get.clone();
                let ct = clean_track.clone();
                let ar = artist.clone();
                let al = album.clone();
                if thread::Builder::new().spawn(move || {
                    let _ = tx0.send((0, lrclib_get(&ep_get, &ct, &ar, &al, safe_dur)));
                })
                .is_err()
                {
                    expected_p1 -= 1;
                }
            }

            {
                expected_p1 += 1;
                let tx1 = tx.clone();
                let ep_s = ep.lrclib_search.clone();
                let ct = clean_track.clone();
                let ar = artist.clone();
                if thread::Builder::new().spawn(move || {
                    let q = if ar.is_empty() {
                        ct.clone()
                    } else {
                        format!("{ct} {ar}")
                    };
                    let _ = tx1.send((
                        1,
                        lrclib_search(&ep_s, &q, &ct, &ar, safe_dur, expected_version),
                    ));
                })
                .is_err()
                {
                    expected_p1 -= 1;
                }
            }

            if !dup_titles {
                expected_p1 += 1;
                let tx2 = tx.clone();
                let ep_s = ep.lrclib_search.clone();
                let ot = orig_track.clone();
                let ar = artist.clone();
                if thread::Builder::new().spawn(move || {
                    let q = if ar.is_empty() {
                        ot.clone()
                    } else {
                        format!("{ot} {ar}")
                    };
                    let _ = tx2.send((
                        2,
                        lrclib_search(&ep_s, &q, &ot, &ar, safe_dur, expected_version),
                    ));
                })
                .is_err()
                {
                    expected_p1 -= 1;
                }
            }
            drop(tx);

            let mut synced_slots: [Option<Vec<LyricLine>>; 3] = [None, None, None];
            let mut plain_slots: [Option<Vec<LyricLine>>; 3] = [None, None, None];
            let mut saw_instrumental = false;
            let mut received = 0usize;

            while received < expected_p1 {
                if engine.request_id.load(Ordering::Acquire) != my_id {
                    return;
                }
                match rx.recv_timeout(Duration::from_millis(120)) {
                    Ok((idx, res)) => {
                        received += 1;
                        match res {
                            LrcFetchResult::Lines(lines, true) => {
                                if idx < 3 {
                                    synced_slots[idx] = Some(lines);
                                }
                                // Prefer exact lrclib_get (idx 0) immediately; otherwise allow brief finish
                                if idx == 0 {
                                    break;
                                }
                            }
                            LrcFetchResult::Lines(lines, false) => {
                                if idx < 3 {
                                    plain_slots[idx] = Some(lines);
                                }
                            }
                            LrcFetchResult::Instrumental => {
                                saw_instrumental = true;
                            }
                            LrcFetchResult::Empty => {}
                        }
                    }
                    Err(std::sync::mpsc::RecvTimeoutError::Timeout) => continue,
                    Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => break,
                }
            }

            if engine.request_id.load(Ordering::Acquire) != my_id {
                return;
            }

            // Pick best Phase 1 winner: prefer idx 0 (lrclib_get synced) -> idx 1/2 synced -> plain -> instrumental
            let p1_winner: Option<(LyricsStatus, Vec<LyricLine>)> = synced_slots
                .into_iter()
                .flatten()
                .next()
                .map(|l| (LyricsStatus::Synced, l))
                .or_else(|| {
                    plain_slots
                        .into_iter()
                        .flatten()
                        .next()
                        .map(|l| (LyricsStatus::Unsynced, l))
                });

            if let Some((st, lines)) = p1_winner {
                let arc_lines = Arc::new(lines);
                let committed = {
                    let _commit = engine.commit_lock.lock().unwrap_or_else(|e| e.into_inner());
                    engine
                        .cache
                        .lock()
                        .unwrap_or_else(|e| e.into_inner())
                        .insert(
                            query_key,
                            CachedLyricsEntry {
                                status: st,
                                lines: arc_lines.clone(),
                            },
                        );
                    if engine.request_id.load(Ordering::Acquire) == my_id {
                        *engine
                            .current_lines
                            .lock()
                            .unwrap_or_else(|e| e.into_inner()) = arc_lines;
                        engine.set_status(st);
                        engine.is_loading.store(false, Ordering::Release);
                        true
                    } else {
                        false
                    }
                };
                if committed {
                    if let Some(cb) = callback {
                        cb(ctx, my_id);
                    }
                }
                return;
            }

            if saw_instrumental {
                let empty = Arc::new(Vec::new());
                let committed = {
                    let _commit = engine.commit_lock.lock().unwrap_or_else(|e| e.into_inner());
                    engine
                        .cache
                        .lock()
                        .unwrap_or_else(|e| e.into_inner())
                        .insert(
                            query_key,
                            CachedLyricsEntry {
                                status: LyricsStatus::Instrumental,
                                lines: empty.clone(),
                            },
                        );
                    if engine.request_id.load(Ordering::Acquire) == my_id {
                        *engine
                            .current_lines
                            .lock()
                            .unwrap_or_else(|e| e.into_inner()) = empty;
                        engine.set_status(LyricsStatus::Instrumental);
                        engine.is_loading.store(false, Ordering::Release);
                        true
                    } else {
                        false
                    }
                };
                if committed {
                    if let Some(cb) = callback {
                        cb(ctx, my_id);
                    }
                }
                return;
            }

            // Phase 2: Deduplicated OVH fallback
            let mut final_ovh = Vec::new();
            if !artist.is_empty() {
                let (otx, orx) = std::sync::mpsc::channel::<Vec<LyricLine>>();
                let mut expected_p2 = 0usize;
                {
                    expected_p2 += 1;
                    let tx0 = otx.clone();
                    let ep_o = ep.lyrics_ovh.clone();
                    let ct = clean_track;
                    let ar = artist.clone();
                    if thread::Builder::new().spawn(move || {
                        let _ = tx0.send(ovh_fetch(&ep_o, &ct, &ar));
                    })
                    .is_err()
                    {
                        expected_p2 -= 1;
                    }
                }
                if !dup_titles {
                    expected_p2 += 1;
                    let tx1 = otx.clone();
                    let ep_o = ep.lyrics_ovh;
                    let ot = orig_track;
                    let ar = artist;
                    if thread::Builder::new().spawn(move || {
                        let _ = tx1.send(ovh_fetch(&ep_o, &ot, &ar));
                    })
                    .is_err()
                    {
                        expected_p2 -= 1;
                    }
                }
                drop(otx);

                let mut got2 = 0usize;
                while got2 < expected_p2 {
                    if engine.request_id.load(Ordering::Acquire) != my_id {
                        return;
                    }
                    match orx.recv_timeout(Duration::from_millis(120)) {
                        Ok(res) => {
                            got2 += 1;
                            if !res.is_empty() {
                                final_ovh = res;
                                break;
                            }
                        }
                        Err(std::sync::mpsc::RecvTimeoutError::Timeout) => continue,
                        Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => break,
                    }
                }
            }

            let committed = {
                let _commit = engine.commit_lock.lock().unwrap_or_else(|e| e.into_inner());
                if engine.request_id.load(Ordering::Acquire) != my_id {
                    false
                } else {
                    if !final_ovh.is_empty() {
                        let arc_lines = Arc::new(final_ovh);
                        engine
                            .cache
                            .lock()
                            .unwrap_or_else(|e| e.into_inner())
                            .insert(
                                query_key,
                                CachedLyricsEntry {
                                    status: LyricsStatus::Unsynced,
                                    lines: arc_lines.clone(),
                                },
                            );
                        *engine
                            .current_lines
                            .lock()
                            .unwrap_or_else(|e| e.into_inner()) = arc_lines;
                        engine.set_status(LyricsStatus::Unsynced);
                    } else {
                        let mut lq = engine.last_query.lock().unwrap_or_else(|e| e.into_inner());
                        if *lq == query_key {
                            lq.clear();
                        }
                        *engine
                            .current_lines
                            .lock()
                            .unwrap_or_else(|e| e.into_inner()) = Arc::new(Vec::new());
                        engine.set_status(LyricsStatus::NotFound);
                    }
                    engine.is_loading.store(false, Ordering::Release);
                    true
                }
            };
            if committed {
                if let Some(cb) = callback {
                    cb(ctx, my_id);
                }
            }
        });

        if spawn_res.is_err() {
            self.active_fetches.fetch_sub(1, Ordering::AcqRel);
            self.is_loading.store(false, Ordering::Release);
            self.set_status(LyricsStatus::NotFound);
            self.last_query
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .clear();
            if let Some(cb) = callback {
                cb(ctx, my_id);
            }
        }

        false
    }

    /// Injects a single live on-screen YouTube CC caption segment (instant fallback when timedtext HTTP is blocked).
    pub fn set_live_caption(&self, text: &str, current_time: f64) {
        let cleaned = normalize_caption_text(text);
        if cleaned.is_empty() {
            return;
        }
        let safe_t = if current_time.is_finite() && current_time >= 0.0 {
            current_time
        } else {
            0.0
        };
        let _commit = self.commit_lock.lock().unwrap_or_else(|e| e.into_inner());
        let mut lines_guard = self.current_lines.lock().unwrap_or_else(|e| e.into_inner());
        // Never overwrite a full multi-line timedtext transcript with a single DOM snippet
        if lines_guard.len() > 2 && self.get_status() == LyricsStatus::Synced {
            return;
        }
        if lines_guard.first().is_some_and(|l| l.text == cleaned) {
            return;
        }
        let line = LyricLine {
            id: next_uid(),
            time: (safe_t - 0.15).max(0.0),
            end_time: safe_t + 6.0,
            text: cleaned,
            words: Vec::new(),
            is_background_vocal: false,
        };
        let computed = compute_word_timings(vec![line], safe_t + 6.0);
        *lines_guard = Arc::new(computed);
        self.set_status(LyricsStatus::Synced);
        self.is_loading.store(false, Ordering::Release);
    }

    /// Fetches synced YouTube Closed Captions (CC) for any video ID (`srv3` word-level / `srv1` XML / `json3`).
    /// Uses browser-provided `caption_url` first, then resilient multi-client InnerTube (IOS -> ANDROID -> WEB_EMBEDDED).
    #[allow(clippy::too_many_arguments)]
    pub fn fetch_youtube_captions(
        self: &Arc<Self>,
        video_id: &str,
        caption_url: &str,
        preferred_lang: &str,
        fallback_to_music_lyrics: bool,
        track: &str,
        artist: &str,
        album: &str,
        duration: f64,
        ctx: usize,
        callback: Option<LyricsReadyCallback>,
    ) -> bool {
        let vid = video_id.trim().to_string();
        if vid.is_empty() {
            if fallback_to_music_lyrics {
                return self.fetch_lyrics(track, artist, album, duration, false, ctx, callback);
            }
            self.clear();
            return true;
        }

        let plang = preferred_lang.trim().to_lowercase();
        let curl = caption_url.trim().to_string();
        let query_key = format!("ytcc|{}|{}|{}", vid, plang, if curl.is_empty() { "auto" } else { "url" });

        {
            let lq = self.last_query.lock().unwrap_or_else(|e| e.into_inner());
            let has_lines = !self.current_lines.lock().unwrap_or_else(|e| e.into_inner()).is_empty();
            if *lq == query_key && (has_lines || self.is_loading.load(Ordering::Acquire)) {
                return true;
            }
        }

        let cached_opt = {
            let mut cache = self.cache.lock().unwrap_or_else(|e| e.into_inner());
            cache.get(&query_key)
        };
        if let Some(entry) = cached_opt {
            let _commit = self.commit_lock.lock().unwrap_or_else(|e| e.into_inner());
            let _ = self.request_id.fetch_add(1, Ordering::AcqRel);
            *self.last_query.lock().unwrap_or_else(|e| e.into_inner()) = query_key;
            *self.current_lines.lock().unwrap_or_else(|e| e.into_inner()) = entry.lines;
            self.set_status(entry.status);
            self.is_loading.store(false, Ordering::Release);
            return true;
        }

        let my_id = self.request_id.fetch_add(1, Ordering::AcqRel) + 1;
        {
            let _commit = self.commit_lock.lock().unwrap_or_else(|e| e.into_inner());
            *self.last_query.lock().unwrap_or_else(|e| e.into_inner()) = query_key.clone();
            *self.current_lines.lock().unwrap_or_else(|e| e.into_inner()) = Arc::new(Vec::new());
            self.set_status(LyricsStatus::Loading);
            self.is_loading.store(true, Ordering::Release);
        }

        if self.active_fetches.load(Ordering::Acquire) >= 6 {
            self.is_loading.store(false, Ordering::Release);
            self.set_status(LyricsStatus::NotFound);
            self.last_query.lock().unwrap_or_else(|e| e.into_inner()).clear();
            return true;
        }
        self.active_fetches.fetch_add(1, Ordering::AcqRel);

        let engine = Arc::clone(self);
        let t_owned = track.to_string();
        let a_owned = artist.to_string();
        let al_owned = album.to_string();

        let spawn_res = thread::Builder::new()
            .name("lyrics-yt-captions".into())
            .spawn(move || {
                let _guard = LoadingGuard {
                    engine: Arc::clone(&engine),
                    my_id,
                };

                let lines = fetch_youtube_captions_waterfall(&vid, &curl, &plang, duration);

                if !lines.is_empty() {
                    let arc_lines = Arc::new(lines);
                    let committed = {
                        let _commit = engine.commit_lock.lock().unwrap_or_else(|e| e.into_inner());
                        engine
                            .cache
                            .lock()
                            .unwrap_or_else(|e| e.into_inner())
                            .insert(
                                query_key,
                                CachedLyricsEntry {
                                    status: LyricsStatus::Synced,
                                    lines: arc_lines.clone(),
                                },
                            );
                        if engine.request_id.load(Ordering::Acquire) == my_id {
                            *engine
                                .current_lines
                                .lock()
                                .unwrap_or_else(|e| e.into_inner()) = arc_lines;
                            engine.set_status(LyricsStatus::Synced);
                            engine.is_loading.store(false, Ordering::Release);
                            true
                        } else {
                            false
                        }
                    };
                    if committed {
                        if let Some(cb) = callback {
                            cb(ctx, my_id);
                        }
                    }
                    return;
                }

                // If captions were unavailable on a music video, transparently fall back to music lyrics!
                if fallback_to_music_lyrics && engine.request_id.load(Ordering::Acquire) == my_id {
                    let mut lq = engine.last_query.lock().unwrap_or_else(|e| e.into_inner());
                    if *lq == query_key {
                        lq.clear();
                    }
                    drop(lq);
                    let hit = engine.fetch_lyrics(
                        &t_owned,
                        &a_owned,
                        &al_owned,
                        duration,
                        false,
                        ctx,
                        callback,
                    );
                    if hit {
                        if let Some(cb) = callback {
                            cb(ctx, my_id);
                        }
                    }
                    return;
                }

                let committed = {
                    let _commit = engine.commit_lock.lock().unwrap_or_else(|e| e.into_inner());
                    if engine.request_id.load(Ordering::Acquire) == my_id {
                        let mut lq = engine.last_query.lock().unwrap_or_else(|e| e.into_inner());
                        if *lq == query_key {
                            lq.clear();
                        }
                        *engine
                            .current_lines
                            .lock()
                            .unwrap_or_else(|e| e.into_inner()) = Arc::new(Vec::new());
                        engine.set_status(LyricsStatus::NotFound);
                        engine.is_loading.store(false, Ordering::Release);
                        true
                    } else {
                        false
                    }
                };
                if committed {
                    if let Some(cb) = callback {
                        cb(ctx, my_id);
                    }
                }
            });

        if spawn_res.is_err() {
            self.active_fetches.fetch_sub(1, Ordering::AcqRel);
            self.is_loading.store(false, Ordering::Release);
            self.set_status(LyricsStatus::NotFound);
            self.last_query.lock().unwrap_or_else(|e| e.into_inner()).clear();
            if let Some(cb) = callback {
                cb(ctx, my_id);
            }
        }

        false
    }
}

// MARK: - YouTube Closed Captions (CC) Multi-Client Fetcher & TimedText Parser (srv3 / srv1 / json3)

#[derive(Debug, Clone, Deserialize)]
struct YTInnerTubePlayerResp {
    captions: Option<YTCaptionsContainer>,
}

#[derive(Debug, Clone, Deserialize)]
struct YTCaptionsContainer {
    #[serde(rename = "playerCaptionsTracklistRenderer")]
    renderer: Option<YTCaptionsTracklist>,
}

#[derive(Debug, Clone, Deserialize)]
struct YTCaptionsTracklist {
    #[serde(rename = "captionTracks")]
    caption_tracks: Option<Vec<YTCaptionTrack>>,
}

#[derive(Debug, Clone, Deserialize)]
struct YTCaptionTrack {
    #[serde(rename = "baseUrl")]
    base_url: Option<String>,
    #[serde(rename = "languageCode")]
    language_code: Option<String>,
    kind: Option<String>,
}

#[derive(Debug, Deserialize)]
struct YTJson3Root {
    events: Option<Vec<YTJson3Event>>,
}

#[derive(Debug, Deserialize)]
struct YTJson3Event {
    #[serde(rename = "tStartMs")]
    t_start_ms: Option<i64>,
    #[serde(rename = "dDurationMs")]
    d_duration_ms: Option<i64>,
    segs: Option<Vec<YTJson3Seg>>,
}

#[derive(Debug, Deserialize)]
struct YTJson3Seg {
    utf8: Option<String>,
    #[serde(rename = "tOffsetMs")]
    t_offset_ms: Option<i64>,
}

fn decode_caption_entities(raw: &str) -> String {
    let mut s = raw.to_string();
    // YouTube XML sometimes double-encodes entities (e.g., &amp;#39;)
    for _ in 0..2 {
        if !s.contains('&') {
            break;
        }
        let next = decode_xml_entities(&s)
            .replace("&nbsp;", " ")
            .replace("&#160;", " ")
            .replace("&#34;", "\"")
            .replace("&#38;", "&")
            .replace("&#60;", "<")
            .replace("&#62;", ">")
            .replace("&#10;", " ");
        if next == s {
            break;
        }
        s = next;
    }
    s
}

fn normalize_caption_text(raw: &str) -> String {
    let no_tags = html_tag_regex().replace_all(raw, "");
    let decoded = decode_caption_entities(&no_tags);
    let mut out = String::with_capacity(decoded.len());
    let mut prev_space = true;
    for ch in decoded.chars() {
        if ch.is_whitespace() || ch == '\u{200B}' {
            if !prev_space {
                out.push(' ');
                prev_space = true;
            }
        } else {
            out.push(ch);
            prev_space = false;
        }
    }
    out.trim().to_string()
}

fn yt_srv1_text_regex() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r#"(?s)<text\b([^>]*)>(.*?)</text>"#).unwrap())
}

fn yt_srv3_s_tag_regex() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r#"(?s)<s\b([^>]*)>(.*?)</s>"#).unwrap())
}

fn finalize_caption_lines(mut lines: Vec<LyricLine>, total_duration: f64) -> Vec<LyricLine> {
    if lines.is_empty() {
        return lines;
    }
    lines.sort_by(|a, b| {
        a.time
            .partial_cmp(&b.time)
            .unwrap_or(std::cmp::Ordering::Equal)
    });

    // Deduplicate identical consecutive lines at near-identical timestamps
    let mut deduped: Vec<LyricLine> = Vec::with_capacity(lines.len());
    for line in lines {
        if let Some(prev) = deduped.last_mut() {
            if prev.text == line.text && (line.time - prev.time).abs() < 0.6 {
                prev.end_time = prev.end_time.max(line.end_time);
                continue;
            }
        }
        deduped.push(line);
    }

    // Clamp overlapping rolling-ASR end times cleanly so HUD/Menu Bar switch crisply to the active line
    let len = deduped.len();
    for i in 0..len {
        let next_start = if i + 1 < len {
            Some(deduped[i + 1].time)
        } else {
            None
        };
        let line = &mut deduped[i];
        if let Some(ns) = next_start {
            if ns > line.time + 0.05 && line.end_time > ns {
                line.end_time = ns;
            }
        }
        if line.end_time <= line.time + 0.05 {
            line.end_time = next_start
                .filter(|&ns| ns > line.time + 0.1)
                .unwrap_or(line.time + 2.5);
        }
        for w in &mut line.words {
            w.start_time = w.start_time.clamp(line.time, line.end_time);
            w.end_time = w.end_time.clamp(w.start_time, line.end_time);
        }
    }

    compute_word_timings(deduped, total_duration)
}

/// Parses YouTube TimedText in `json3`, `srv3` XML (`<p t="ms" d="ms"><s t="off">...</s></p>`),
/// or classic `srv1` XML (`<text start="s" dur="s">...</text>`).
pub fn parse_youtube_timedtext(raw: &str, total_duration: f64) -> Vec<LyricLine> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Vec::new();
    }

    // 1. JSON3 format
    if trimmed.starts_with('{') {
        if let Ok(root) = serde_json::from_str::<YTJson3Root>(trimmed) {
            if let Some(events) = root.events {
                let mut lines: Vec<LyricLine> = Vec::new();
                for ev in events {
                    let Some(start_ms) = ev.t_start_ms else {
                        continue;
                    };
                    if start_ms < 0 {
                        continue;
                    }
                    let Some(segs) = ev.segs else {
                        continue;
                    };
                    let start_sec = (start_ms as f64) / 1000.0;
                    let dur_sec = ev
                        .d_duration_ms
                        .map(|d| (d.max(200) as f64) / 1000.0)
                        .unwrap_or(2.5);
                    let end_sec = start_sec + dur_sec;

                    let mut raw_words: Vec<(String, f64)> = Vec::new();
                    let mut combined = String::new();
                    for seg in segs {
                        let Some(u) = seg.utf8 else { continue };
                        let piece = decode_caption_entities(&u).replace('\n', " ");
                        let trimmed_piece = piece.trim();
                        if trimmed_piece.is_empty() {
                            if piece.contains(' ') && !combined.ends_with(' ') && !combined.is_empty() {
                                combined.push(' ');
                            }
                            continue;
                        }
                        if !combined.is_empty()
                            && !combined.ends_with(' ')
                            && (piece.starts_with(' ')
                                || (combined.chars().last().is_some_and(|c| c.is_ascii_alphanumeric())
                                    && trimmed_piece.chars().next().is_some_and(|c| c.is_ascii_alphanumeric())))
                        {
                            combined.push(' ');
                        }
                        combined.push_str(trimmed_piece);
                        let w_start = start_sec + (seg.t_offset_ms.unwrap_or(0).max(0) as f64) / 1000.0;
                        raw_words.push((trimmed_piece.to_string(), w_start));
                    }

                    let clean_line = normalize_caption_text(&combined);
                    if clean_line.is_empty() {
                        continue;
                    }
                    let words: Vec<LyricWord> = if raw_words.len() >= 2 {
                        raw_words
                            .iter()
                            .enumerate()
                            .map(|(idx, (wtxt, wt))| {
                                let wend = if idx + 1 < raw_words.len() {
                                    raw_words[idx + 1].1.max(*wt + 0.06)
                                } else {
                                    end_sec.max(*wt + 0.15)
                                };
                                LyricWord {
                                    id: next_uid(),
                                    text: wtxt.clone(),
                                    start_time: *wt,
                                    end_time: wend.min(end_sec),
                                    index: idx,
                                }
                            })
                            .collect()
                    } else {
                        Vec::new()
                    };

                    lines.push(LyricLine {
                        id: next_uid(),
                        time: start_sec,
                        end_time: end_sec,
                        text: clean_line,
                        words,
                        is_background_vocal: false,
                    });
                }
                if !lines.is_empty() {
                    return finalize_caption_lines(lines, total_duration);
                }
            }
        }
    }

    // 2. SRV3 XML (<timedtext format="3"> with <p t="ms" d="ms"> and optional <s t="off">word</s>)
    if trimmed.contains("<p ") || trimmed.contains("<p\t") {
        let mut lines: Vec<LyricLine> = Vec::new();
        for cap in ttml_p_tag_regex().captures_iter(trimmed) {
            let attrs = cap.get(1).map(|m| m.as_str()).unwrap_or("");
            let body = cap.get(2).map(|m| m.as_str()).unwrap_or("");
            let Some(t_str) = extract_xml_attr(attrs, "t") else {
                continue;
            };
            let Ok(start_ms) = t_str.trim().parse::<f64>() else {
                continue;
            };
            if !start_ms.is_finite() || start_ms < 0.0 {
                continue;
            }
            let start_sec = start_ms / 1000.0;
            let dur_sec = extract_xml_attr(attrs, "d")
                .and_then(|d| d.trim().parse::<f64>().ok())
                .filter(|d| d.is_finite() && *d > 0.0)
                .map(|d| d / 1000.0)
                .unwrap_or(2.5);
            let end_sec = start_sec + dur_sec;

            let mut raw_words: Vec<(String, f64)> = Vec::new();
            let mut combined = String::new();
            for scap in yt_srv3_s_tag_regex().captures_iter(body) {
                let sattrs = scap.get(1).map(|m| m.as_str()).unwrap_or("");
                let sbody = scap.get(2).map(|m| m.as_str()).unwrap_or("");
                let decoded = decode_caption_entities(sbody).replace('\n', " ");
                let piece = decoded.trim();
                if piece.is_empty() {
                    if decoded.contains(' ') && !combined.ends_with(' ') && !combined.is_empty() {
                        combined.push(' ');
                    }
                    continue;
                }
                let off_ms = extract_xml_attr(sattrs, "t")
                    .and_then(|v| v.trim().parse::<f64>().ok())
                    .filter(|v| v.is_finite() && *v >= 0.0)
                    .unwrap_or(0.0);
                if !combined.is_empty()
                    && !combined.ends_with(' ')
                    && (decoded.starts_with(' ')
                        || (combined.chars().last().is_some_and(|c| c.is_ascii_alphanumeric())
                            && piece.chars().next().is_some_and(|c| c.is_ascii_alphanumeric())))
                {
                    combined.push(' ');
                }
                combined.push_str(piece);
                raw_words.push((piece.to_string(), start_sec + off_ms / 1000.0));
            }

            let line_text = if combined.trim().is_empty() {
                normalize_caption_text(body)
            } else {
                normalize_caption_text(&combined)
            };
            if line_text.is_empty() {
                continue;
            }

            let words: Vec<LyricWord> = if raw_words.len() >= 2 {
                raw_words
                    .iter()
                    .enumerate()
                    .map(|(idx, (wtxt, wt))| {
                        let wend = if idx + 1 < raw_words.len() {
                            raw_words[idx + 1].1.max(*wt + 0.05)
                        } else {
                            end_sec.max(*wt + 0.12)
                        };
                        LyricWord {
                            id: next_uid(),
                            text: wtxt.clone(),
                            start_time: *wt,
                            end_time: wend.min(end_sec),
                            index: idx,
                        }
                    })
                    .collect()
            } else {
                Vec::new()
            };

            lines.push(LyricLine {
                id: next_uid(),
                time: start_sec,
                end_time: end_sec,
                text: line_text,
                words,
                is_background_vocal: false,
            });
        }
        if !lines.is_empty() {
            return finalize_caption_lines(lines, total_duration);
        }
    }

    // 3. Classic SRV1 XML (<transcript><text start="0.24" dur="5.96">...</text></transcript>)
    let mut lines: Vec<LyricLine> = Vec::new();
    for cap in yt_srv1_text_regex().captures_iter(trimmed) {
        let attrs = cap.get(1).map(|m| m.as_str()).unwrap_or("");
        let body = cap.get(2).map(|m| m.as_str()).unwrap_or("");
        let Some(start_sec) = extract_xml_attr(attrs, "start")
            .and_then(|s| s.trim().parse::<f64>().ok())
            .filter(|v| v.is_finite() && *v >= 0.0)
        else {
            continue;
        };
        let dur_sec = extract_xml_attr(attrs, "dur")
            .and_then(|s| s.trim().parse::<f64>().ok())
            .filter(|v| v.is_finite() && *v > 0.0)
            .unwrap_or(2.5);
        let text = normalize_caption_text(body);
        if text.is_empty() {
            continue;
        }
        lines.push(LyricLine {
            id: next_uid(),
            time: start_sec,
            end_time: start_sec + dur_sec,
            text,
            words: Vec::new(),
            is_background_vocal: false,
        });
    }
    finalize_caption_lines(lines, total_duration)
}

fn select_best_yt_caption_track<'a>(
    tracks: &'a [YTCaptionTrack],
    preferred_lang: &str,
) -> Option<&'a YTCaptionTrack> {
    let pref = preferred_lang.trim().to_lowercase();
    let pref_base = pref.split('-').next().unwrap_or("");

    tracks
        .iter()
        .filter(|t| t.base_url.as_deref().is_some_and(|u| !u.is_empty()))
        .max_by_key(|t| {
            let lang = t.language_code.as_deref().unwrap_or("").to_lowercase();
            let lang_base = lang.split('-').next().unwrap_or("");
            let is_manual = t.kind.as_deref() != Some("asr");
            let mut s: i32 = if is_manual { 15 } else { 0 };
            if !pref.is_empty() {
                if lang == pref {
                    s += 120;
                } else if !pref_base.is_empty() && lang_base == pref_base {
                    s += 95;
                }
            }
            if lang == "th" || lang_base == "th" {
                s += 40;
            } else if lang == "en" || lang_base == "en" {
                s += 30;
            }
            s
        })
}

fn download_caption_url(base_url: &str, ua: &str, duration: f64) -> Vec<LyricLine> {
    let has_fmt = base_url.contains("fmt=");
    let candidates: Vec<String> = if has_fmt {
        vec![base_url.to_string()]
    } else {
        let sep = if base_url.contains('?') { '&' } else { '?' };
        vec![
            format!("{base_url}{sep}fmt=srv3"),
            base_url.to_string(),
        ]
    };

    for url in candidates {
        if let Some(bytes) = crate::color::download_url_bytes(&url, 6, ua) {
            let text = decode_bytes(&bytes);
            let parsed = parse_youtube_timedtext(&text, duration);
            if !parsed.is_empty() {
                return parsed;
            }
        }
    }
    Vec::new()
}

fn query_innertube_caption_tracks(
    video_id: &str,
    client_name: &str,
    client_version: &str,
    extra_fields: &str,
    ua: &str,
) -> Vec<YTCaptionTrack> {
    let body = format!(
        r#"{{"context":{{"client":{{"clientName":"{client_name}","clientVersion":"{client_version}","hl":"th","gl":"TH"{extra_fields}}}}},"videoId":"{video_id}"}}"#
    );
    let Ok(resp) = crate::shared_https_agent()
        .post("https://www.youtube.com/youtubei/v1/player?prettyPrint=false")
        .timeout(Duration::from_secs(7))
        .set("Content-Type", "application/json")
        .set("Accept-Encoding", "identity")
        .set("User-Agent", ua)
        .send_string(&body)
    else {
        return Vec::new();
    };
    if resp.status() != 200 {
        return Vec::new();
    }
    let mut bytes = Vec::new();
    if resp
        .into_reader()
        .take(2 * 1024 * 1024)
        .read_to_end(&mut bytes)
        .is_err()
    {
        return Vec::new();
    }
    let Ok(parsed) = serde_json::from_slice::<YTInnerTubePlayerResp>(&bytes) else {
        return Vec::new();
    };
    parsed
        .captions
        .and_then(|c| c.renderer)
        .and_then(|r| r.caption_tracks)
        .unwrap_or_default()
}

fn fetch_youtube_captions_waterfall(
    video_id: &str,
    browser_caption_url: &str,
    preferred_lang: &str,
    duration: f64,
) -> Vec<LyricLine> {
    const WEB_UA: &str = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36";

    // Tier 1: Exact browser-signed caption track URL (already carries user's chosen language / tlang!)
    if !browser_caption_url.is_empty()
        && (browser_caption_url.starts_with("https://") || browser_caption_url.starts_with("http://"))
    {
        let lines = download_caption_url(browser_caption_url, WEB_UA, duration);
        if !lines.is_empty() {
            return lines;
        }
    }

    // Tier 2: Resilient multi-client YouTube InnerTube (IOS first — avoids ANDROID LOGIN_REQUIRED!)
    let clients: &[(&str, &str, &str, &str)] = &[
        (
            "IOS",
            "20.10.4",
            r#","deviceModel":"iPhone16,2""#,
            "com.google.ios.youtube/20.10.4 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)",
        ),
        (
            "ANDROID",
            "20.10.38",
            r#","androidSdkVersion":30"#,
            "com.google.android.youtube/20.10.38 (Linux; U; Android 11)",
        ),
        ("WEB_EMBEDDED_PLAYER", "1.20250301.01.00", "", WEB_UA),
    ];

    for &(cname, cver, extra, ua) in clients {
        let tracks = query_innertube_caption_tracks(video_id, cname, cver, extra, ua);
        if let Some(best) = select_best_yt_caption_track(&tracks, preferred_lang) {
            if let Some(base_url) = best.base_url.as_deref() {
                let lines = download_caption_url(base_url, ua, duration);
                if !lines.is_empty() {
                    return lines;
                }
            }
        }
    }

    Vec::new()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_parse_lrc_offset_and_multitag() {
        // Per LRC spec: [offset:+500] shifts lyrics EARLIER by 500ms (1.0 -> 0.5, 5.0 -> 4.5)
        let lrc = "\u{FEFF}[ar:Tester]\n[offset:500]\n[00:01.00][00:05.00]Hello world\n[00:08.00](ooh)\n";
        let lines = parse_lrc(lrc);
        assert_eq!(lines.len(), 3);
        assert!((lines[0].time - 0.5).abs() < 0.01);
        assert!((lines[1].time - 4.5).abs() < 0.01);
        assert!(lines[2].is_background_vocal);
        assert_eq!(lines[0].words.len(), 2);
        assert!(lines[0].words[0].start_time < lines[0].words[0].end_time);

        // Thai eLRC word-by-word tokens without spaces MUST remain separate words
        let thai_elrc = "[00:10.00]<00:10.00>เก็บ<00:10.30>เธอ<00:10.60>เอาไว้\n";
        let tlines = parse_lrc(thai_elrc);
        assert_eq!(tlines[0].words.len(), 3);
        assert_eq!(tlines[0].words[0].text, "เก็บ");
        assert_eq!(tlines[0].words[1].text, "เธอ");
        assert_eq!(tlines[0].words[2].text, "เอาไว้");
    }

    #[test]
    fn test_parse_elrc_syllable_continuation_and_brackets() {
        let lrc = "[00:10.00]<00:10.00>beau<00:10.25>ti<00:10.50>ful <00:10.80>day\n[00:12.00]fast [00:12.20]words\n";
        let lines = parse_lrc(lrc);
        assert_eq!(lines.len(), 2);
        assert_eq!(lines[0].words.len(), 2);
        assert_eq!(lines[0].words[0].text, "beautiful");
        assert_eq!(lines[0].words[1].text, "day");
        assert!(lines[0].words[0].end_time >= 10.7);
        assert_eq!(lines[1].text, "fast words");
        assert_eq!(lines[1].words.len(), 2);
        assert!((lines[1].words[0].start_time - 12.0).abs() < 0.01);
        assert!((lines[1].words[1].start_time - 12.2).abs() < 0.01);
    }

    #[test]
    fn test_parse_ttml_reordered_attrs_and_entities() {
        let ttml = r#"<tt><body><p xml:id="p1" ttm:agent="v1" begin="1000ms" end="4.5s"><span ttm:role="x" begin="1000ms" end="2.0s">Rock &amp;</span><span begin="2.0s" end="4.5s">Roll&#39;s</span></p></body></tt>"#;
        let lines = parse_ttml(ttml);
        assert_eq!(lines.len(), 1);
        assert_eq!(lines[0].text, "Rock & Roll's");
        assert_eq!(lines[0].words.len(), 2);
        assert_eq!(lines[0].words[0].index, 0);
        assert_eq!(lines[0].words[1].index, 1);
        assert!((lines[0].time - 1.0).abs() < 0.01);
        assert!((lines[0].end_time - 4.5).abs() < 0.01);
    }

    #[test]
    fn test_plain_ovh_strip_and_thai_decode() {
        let plain = "Paroles de la chanson Test par Artist\n\nLine 1\nLine 2\n";
        let lines = parse_plain(plain);
        assert_eq!(lines.len(), 2);
        assert_eq!(lines[0].text, "Line 1");

        let decoded = decode_bytes(&[0xA1]);
        assert_eq!(decoded, "ก");
    }

    #[test]
    fn test_fuzzy_match_diacritics_and_thai_preservation() {
        assert!(is_matching_track(
            Some("Déjà Vu (Deluxe)"),
            Some("Beyoncé"),
            "Deja Vu",
            "Beyonce"
        ));
        // Multi-space collapse on punctuation
        assert_eq!(simplify_for_match("Mr. Brightside"), "mr brightside");
        // Thai vowels and tone marks MUST be preserved (never collapsed to unrelated words!)
        assert_ne!(simplify_for_match("ปา"), simplify_for_match("ป่า"));
        assert_ne!(simplify_for_match("ใกล้"), simplify_for_match("ไกล"));
    }

    #[test]
    fn test_fast_rap_word_timings_never_invert() {
        let lrc = "[00:01.00]one two three four five six seven eight nine ten eleven twelve\n[00:01.60]next\n";
        let lines = parse_lrc(lrc);
        for w in &lines[0].words {
            assert!(w.start_time <= w.end_time);
            assert!(w.end_time <= lines[0].end_time + 1e-6);
        }
    }

    #[test]
    fn test_non_music_youtube_gating_and_duration_scoring() {
        // Car review must be skipped as non-music
        assert!(is_likely_non_music_youtube(
            "รีวิว Honda Avancier - ไฮบริด SUV 3 แถว",
            "spin9",
            840.0
        ));
        // Real songs with substrings like "How to", "Preview", "Alive" must NOT be blocked/misclassified!
        assert!(!is_likely_non_music_youtube("How to Save a Life", "The Fray", 262.0));
        assert!(!is_likely_non_music_youtube("Preview", "Artist", 200.0));
        assert_eq!(extract_version_tag("Alive"), None);
        assert_eq!(extract_version_tag("Cover Me in Sunshine"), Some("cover"));
        assert_eq!(extract_version_tag("Discover"), None);
        // Topic channel overrides heuristic
        assert!(!is_likely_non_music_youtube(
            "Over",
            "Lucky Daye - Topic",
            205.0
        ));
        // 2-char substring must NOT match unrelated title when artist is empty
        assert!(!is_matching_track(
            Some("Me"),
            Some("Taylor Swift"),
            "Something About Me Review",
            ""
        ));
        // Duration-aware scorer prefers studio 200s over live 265s
        let studio = LrcResult {
            track_name: Some("Blinding Lights".into()),
            artist_name: Some("The Weeknd".into()),
            album_name: None,
            duration: Some(200.0),
            instrumental: Some(false),
            synced_lyrics: Some("[00:01.00]test".into()),
            plain_lyrics: None,
        };
        let live = LrcResult {
            track_name: Some("Blinding Lights (Live)".into()),
            artist_name: Some("The Weeknd".into()),
            album_name: None,
            duration: Some(265.0),
            instrumental: Some(false),
            synced_lyrics: Some("[00:01.00]test".into()),
            plain_lyrics: None,
        };
        let sc_studio = composite_candidate_score(&studio, "Blinding Lights", "The Weeknd", 201.0, None);
        let sc_live = composite_candidate_score(&live, "Blinding Lights", "The Weeknd", 201.0, None);
        assert!(sc_studio > sc_live);
    }

    #[test]
    fn test_parse_youtube_timedtext_srv3_thai_words_and_overlap_clamp() {
        let srv3 = r#"<?xml version="1.0" encoding="utf-8" ?><timedtext format="3"><body>
<p t="240" d="5960" w="1"><s ac="0">โทรศัพท์เนี่ย</s><s t="600" ac="0">เปลี่ยนแบตได้จริง</s><s t="1500" ac="0">เราจะต้องแลก</s></p>
<p t="2500" d="500" w="1" a="1">
</p>
<p t="3000" d="4000" w="1"><s ac="0">กับอะไรบ้าง &amp;#39;มาดูกัน&amp;#39;</s></p>
</body></timedtext>"#;
        let lines = parse_youtube_timedtext(srv3, 300.0);
        assert_eq!(lines.len(), 2);
        assert_eq!(lines[0].text, "โทรศัพท์เนี่ยเปลี่ยนแบตได้จริงเราจะต้องแลก");
        assert!((lines[0].time - 0.24).abs() < 0.01);
        // Rolling overlap (0.24 + 5.96 = 6.20s) MUST clamp to next line start (3.00s)
        assert!((lines[0].end_time - 3.0).abs() < 0.01);
        assert_eq!(lines[0].words.len(), 3);
        assert_eq!(lines[0].words[1].text, "เปลี่ยนแบตได้จริง");
        assert!((lines[0].words[1].start_time - 0.84).abs() < 0.01);
        assert_eq!(lines[1].text, "กับอะไรบ้าง 'มาดูกัน'");
    }

    #[test]
    fn test_parse_youtube_timedtext_srv1_and_json3_and_lang_select() {
        let srv1 = r#"<?xml version="1.0" encoding="utf-8" ?><transcript><text start="1.5" dur="3.0">Hello &amp;amp; welcome
everyone</text><text start="5.0" dur="2.0">Second line</text></transcript>"#;
        let l1 = parse_youtube_timedtext(srv1, 100.0);
        assert_eq!(l1.len(), 2);
        assert_eq!(l1[0].text, "Hello & welcome everyone");
        assert!((l1[0].time - 1.5).abs() < 0.01);

        let j3 = r#"{"events":[{"tStartMs":1000,"dDurationMs":2500,"segs":[{"utf8":"Hello "},{"utf8":"world","tOffsetMs":500}]},{"tStartMs":4000,"dDurationMs":1500,"segs":[{"utf8":"\n"}]}]}"#;
        let l2 = parse_youtube_timedtext(j3, 100.0);
        assert_eq!(l2.len(), 1);
        assert_eq!(l2[0].text, "Hello world");
        assert_eq!(l2[0].words.len(), 2);

        let tracks = vec![
            YTCaptionTrack { base_url: Some("u_en_asr".into()), language_code: Some("en".into()), kind: Some("asr".into()) },
            YTCaptionTrack { base_url: Some("u_th_asr".into()), language_code: Some("th".into()), kind: Some("asr".into()) },
            YTCaptionTrack { base_url: Some("u_th_man".into()), language_code: Some("th".into()), kind: None },
        ];
        assert_eq!(
            select_best_yt_caption_track(&tracks, "th").and_then(|t| t.base_url.as_deref()),
            Some("u_th_man")
        );
        assert_eq!(
            select_best_yt_caption_track(&tracks, "en").and_then(|t| t.base_url.as_deref()),
            Some("u_en_asr")
        );
    }
}
