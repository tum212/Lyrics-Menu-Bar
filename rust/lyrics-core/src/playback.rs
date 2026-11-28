use crate::lyrics::LyricLine;

#[derive(Debug, Clone, PartialEq)]
pub struct PlaybackTrack {
    pub id: String,
    pub name: String,
    pub artist: String,
    pub album: String,
    pub artwork_url: String,
    pub duration: f64,
    pub source_id: String,
}

#[derive(Debug, Clone, Copy, Default)]
pub struct PlaybackDelta {
    pub track_changed: bool,
    pub artwork_url_changed: bool,
    pub play_state_changed: bool,
    pub source_changed: bool,
}

#[derive(Debug, Clone)]
pub struct MenuBarLyricResolved {
    pub text: String,
    pub line_id: u64,
    pub progress: f64,
    pub is_intro: bool,
    pub is_unsynced: bool,
    pub is_interlude: bool,
    pub peeked_ahead: bool,
    pub active_word_index: i32,
    pub active_word_progress: f64,
    pub active_word_after_end: bool,
    pub active_word_before_start: bool,
    pub line_changed: bool,
    pub transition_progress: f64,
    pub animated_orb_alpha: f64,
    pub art_scale: f64,
    pub art_opacity: f64,
    pub needs_active_frames: bool,
    pub is_sparkling_candidate: bool,
    pub sparkle_cycle_time: f64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(i32)]
pub enum ClockMode {
    Exact = 0,
    Approximate = 1,
}

impl ClockMode {
    pub fn from_i32(v: i32) -> Self {
        if v == 1 {
            Self::Approximate
        } else {
            Self::Exact
        }
    }
}

pub struct PlaybackEngine {
    pub current_track: Option<PlaybackTrack>,
    pub is_playing: bool,
    pub playback_position: f64,
    pub playback_rate: f64,
    pub capabilities: u32,
    pub clock_mode: ClockMode,
    pub lyrics_offset: f64,
    pub seek_hold_until_mono: f64,
    pub seek_hold_target: f64,
    pub last_update_mono: f64,
    pub last_monotonic_time: f64,
    pub monotonic_track_id: String,
    pub active_source_id: String,
    pub consecutive_stopped_polls: i32,

    // Menu bar animation physics state
    pub last_rendered_text: String,
    pub transition_progress: f64,
    pub animated_orb_alpha: f64,
    pub art_scale: f64,
    pub art_opacity: f64,
    pub track_changed_unix: f64,
    pub last_sparkle_track_id: String,
}

fn is_combining_char(c: char) -> bool {
    unicode_normalization::char::is_combining_mark(c)
}

/// Truncate cleanly at ~max_chars base glyphs without slicing inside Thai/Unicode combining clusters.
fn truncate_safe(s: &str, max_chars: usize) -> String {
    let total_base = s.chars().filter(|&ch| !is_combining_char(ch)).count();
    if total_base <= max_chars {
        return s.to_string();
    }
    let keep = max_chars.saturating_sub(3);
    let mut out = String::with_capacity(s.len().min(max_chars * 4));
    let mut base_count = 0usize;
    let mut truncated = false;
    for ch in s.chars() {
        let combining = is_combining_char(ch);
        if !combining && base_count >= keep {
            truncated = true;
            break;
        }
        out.push(ch);
        if !combining {
            base_count += 1;
        }
    }
    if truncated {
        out.push_str("...");
    }
    out
}

impl PlaybackEngine {
    pub fn new() -> Self {
        Self {
            current_track: None,
            is_playing: false,
            playback_position: 0.0,
            playback_rate: 1.0,
            capabilities: 0,
            clock_mode: ClockMode::Exact,
            lyrics_offset: 0.0,
            seek_hold_until_mono: 0.0,
            seek_hold_target: 0.0,
            last_update_mono: 0.0,
            last_monotonic_time: 0.0,
            monotonic_track_id: String::new(),
            active_source_id: String::new(),
            consecutive_stopped_polls: 0,
            last_rendered_text: String::new(),
            transition_progress: 1.0,
            animated_orb_alpha: 0.0,
            art_scale: 1.0,
            art_opacity: 1.0,
            track_changed_unix: 0.0,
            last_sparkle_track_id: String::new(),
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub fn update_playback_state(
        &mut self,
        track: PlaybackTrack,
        position: f64,
        is_playing: bool,
        source_id: String,
        playback_rate: f64,
        capabilities: u32,
        clock_mode: ClockMode,
        now_mono: f64,
        now_unix: f64,
    ) -> PlaybackDelta {
        if track.name.trim().is_empty() {
            return PlaybackDelta::default();
        }
        self.consecutive_stopped_polls = 0;

        let now_mono = if now_mono.is_finite() { now_mono } else { self.last_update_mono };
        let now_unix = if now_unix.is_finite() { now_unix } else { self.track_changed_unix };
        let safe_pos = if position.is_finite() {
            position.max(0.0)
        } else {
            0.0
        };
        let safe_rate = if playback_rate.is_finite() && playback_rate > 0.0 {
            playback_rate.clamp(0.25, 4.0)
        } else {
            1.0
        };

        let track_changed = match &self.current_track {
            None => true,
            Some(cur) => {
                let distinct_yt_vid = cur.id.starts_with("yt:")
                    && track.id.starts_with("yt:")
                    && cur.id != track.id;
                distinct_yt_vid
                    || cur.name.to_lowercase() != track.name.to_lowercase()
                    || cur.artist.to_lowercase() != track.artist.to_lowercase()
                    || cur.source_id != source_id
            }
        };

        // Preserve previous artwork_url & non-zero duration BEFORE computing deltas
        let mut merged = track;
        if !merged.duration.is_finite() || merged.duration < 0.0 {
            merged.duration = 0.0;
        }
        merged.source_id = source_id.clone();
        if !track_changed {
            if let Some(cur) = &self.current_track {
                if merged.artwork_url.is_empty() {
                    merged.artwork_url = cur.artwork_url.clone();
                }
                if merged.duration <= 0.0 && cur.duration > 0.0 {
                    merged.duration = cur.duration;
                }
            }
        }
        let album_changed = match &self.current_track {
            Some(cur) => {
                !cur.album.trim().is_empty()
                    && !merged.album.trim().is_empty()
                    && cur.album.trim().to_lowercase() != merged.album.trim().to_lowercase()
            }
            None => false,
        };
        let artwork_url_changed = match &self.current_track {
            None => !merged.artwork_url.is_empty(),
            Some(cur) => {
                album_changed
                    || (!merged.artwork_url.is_empty() && cur.artwork_url != merged.artwork_url)
            }
        };

        let play_state_changed = self.is_playing != is_playing;
        let source_changed = !source_id.is_empty() && self.active_source_id != source_id;
        let mode_upgraded = self.clock_mode == ClockMode::Approximate && clock_mode == ClockMode::Exact;

        self.capabilities = capabilities;
        self.clock_mode = clock_mode;

        if track_changed {
            self.lyrics_offset = 0.0;
            self.seek_hold_until_mono = 0.0;
            self.playback_rate = safe_rate;
            self.playback_position = safe_pos;
            self.last_update_mono = now_mono;
            self.last_monotonic_time = safe_pos;
            self.monotonic_track_id = merged.id.clone();
            self.track_changed_unix = now_unix;
            self.last_sparkle_track_id = merged.id.clone();
        } else if clock_mode == ClockMode::Approximate {
            // In Approximate mode, NEVER overwrite local clock with 0.0 on repeated polls;
            // snapshot current interpolated position on play/pause transitions.
            let snap = self.current_time(now_mono);
            self.playback_position = snap;
            self.last_update_mono = now_mono;
            self.last_monotonic_time = snap;
            self.playback_rate = safe_rate;
        } else {
            // Exact clock mode with 1.5s Seek-Hold Grace Window (rate-aware projected target)
            let expected = if self.is_playing {
                self.playback_position
                    + (now_mono - self.last_update_mono).max(0.0) * self.playback_rate
            } else {
                self.playback_position
            };
            let in_seek_hold = now_mono < self.seek_hold_until_mono;
            let seek_tol = 1.5 * safe_rate.max(1.0);
            let seek_confirmed = (safe_pos - expected).abs() <= seek_tol
                || (safe_pos - self.seek_hold_target).abs() <= seek_tol;

            if in_seek_hold && !seek_confirmed && !play_state_changed {
                // Ignore stale pre-seek poll while waiting for player to settle (do not mutate playback_rate retroactively)
            } else {
                if in_seek_hold {
                    self.seek_hold_until_mono = 0.0;
                }
                let delta = safe_pos - expected;
                let back_tol = 0.25 * safe_rate.max(1.0);
                let fwd_tol = 1.2 * safe_rate.max(1.0);

                self.playback_rate = safe_rate;
                if play_state_changed || mode_upgraded || delta < -back_tol || delta > fwd_tol {
                    self.playback_position = safe_pos;
                    self.last_update_mono = now_mono;
                    self.last_monotonic_time = safe_pos;
                    self.monotonic_track_id = merged.id.clone();
                } else {
                    self.playback_position = safe_pos;
                    self.last_update_mono = now_mono;
                    if delta.abs() > 0.35 * safe_rate.max(1.0) {
                        self.last_monotonic_time = safe_pos;
                    }
                }
            }
        }

        if source_changed {
            self.active_source_id = source_id;
        }
        if play_state_changed {
            self.is_playing = is_playing;
            if !is_playing {
                self.transition_progress = 1.0;
            }
        }

        self.current_track = Some(merged);

        PlaybackDelta {
            track_changed,
            artwork_url_changed,
            play_state_changed,
            source_changed,
        }
    }

    pub fn mark_stopped(&mut self, source_id: &str, threshold: i32, is_not_running: bool) -> bool {
        if self.current_track.is_none() {
            return false;
        }
        let source_matches = source_id.is_empty() || self.active_source_id == source_id;
        if !source_matches && !is_not_running {
            return false;
        }
        self.consecutive_stopped_polls = self.consecutive_stopped_polls.saturating_add(1);
        if is_not_running || self.consecutive_stopped_polls > threshold {
            self.current_track = None;
            self.is_playing = false;
            self.playback_position = 0.0;
            self.playback_rate = 1.0;
            self.capabilities = 0;
            self.clock_mode = ClockMode::Exact;
            self.lyrics_offset = 0.0;
            self.seek_hold_until_mono = 0.0;
            self.last_monotonic_time = 0.0;
            self.monotonic_track_id.clear();
            self.last_rendered_text.clear();
            self.transition_progress = 1.0;
            self.animated_orb_alpha = 0.0;
            self.consecutive_stopped_polls = 0;
            return true;
        }
        false
    }

    /// True player playback position (used by timeline scrubber, elapsed/remaining, and previousTrack >3s rule).
    pub fn current_time(&mut self, now_mono: f64) -> f64 {
        let Some(ref track) = self.current_track else {
            self.last_monotonic_time = 0.0;
            return 0.0;
        };
        let raw = if self.is_playing {
            self.playback_position
                + (now_mono - self.last_update_mono).max(0.0) * self.playback_rate
        } else {
            self.playback_position
        };
        let clamped = if raw.is_finite() { raw.max(0.0) } else { 0.0 };
        let back_tol = 0.25 * self.playback_rate.max(1.0);
        let fwd_tol = 1.2 * self.playback_rate.max(1.0);

        if self.monotonic_track_id != track.id
            || !self.is_playing
            || clamped < (self.last_monotonic_time - back_tol)
            || clamped > (self.last_monotonic_time + fwd_tol)
        {
            self.monotonic_track_id = track.id.clone();
            self.last_monotonic_time = clamped;
            return clamped;
        }
        if clamped > self.last_monotonic_time {
            self.last_monotonic_time = clamped;
        }
        self.last_monotonic_time
    }

    /// Offset-adjusted timeline used strictly for lyrics highlighting (separates MV intro offset from real player time).
    pub fn lyrics_time(&mut self, now_mono: f64) -> f64 {
        (self.current_time(now_mono) + self.lyrics_offset).max(0.0)
    }

    pub fn seek_local(&mut self, target_time: f64, now_mono: f64) {
        let t = if target_time.is_finite() {
            target_time.max(0.0)
        } else {
            0.0
        };
        self.playback_position = t;
        self.last_update_mono = now_mono;
        self.last_monotonic_time = t;
        self.seek_hold_target = t;
        self.seek_hold_until_mono = now_mono + 1.5;
    }

    /// Re-anchors the local clock without activating seek-hold (for Approximate/Title-only sources).
    pub fn reanchor_local(&mut self, target_time: f64, now_mono: f64) {
        let t = if target_time.is_finite() {
            target_time.max(0.0)
        } else {
            0.0
        };
        self.playback_position = t;
        self.last_update_mono = now_mono;
        self.last_monotonic_time = t;
        self.seek_hold_until_mono = 0.0;
    }

    pub fn set_lyrics_offset(&mut self, offset_secs: f64) {
        self.lyrics_offset = if offset_secs.is_finite() {
            offset_secs.clamp(-120.0, 120.0)
        } else {
            0.0
        };
    }

    pub fn resolve_hud_active_index(lines: &[LyricLine], time: f64, duration: f64) -> (i32, bool) {
        if lines.is_empty() {
            return (-1, false);
        }
        let is_unsynced = lines
            .last()
            .is_some_and(|l| l.time == 0.0 && l.end_time == 0.0);
        if is_unsynced {
            let dur = if duration > 0.0 { duration } else { 100.0 };
            let progress = (time / dur).clamp(0.0, 1.0);
            let idx = ((progress * (lines.len() as f64)) as usize).min(lines.len() - 1);
            return (idx as i32, true);
        }
        if let Some(first) = lines.first() {
            if time < first.time {
                return (-1, false);
            }
        }
        let mut active = 0i32;
        for (i, line) in lines.iter().enumerate() {
            if line.time <= time {
                active = i as i32;
            } else {
                break;
            }
        }
        (active, false)
    }

    pub fn step_menubar_frame(
        &mut self,
        lines: &[LyricLine],
        dt: f64,
        now_mono: f64,
        now_unix: f64,
        is_loading_lyrics: bool,
        is_ultra_light: bool,
    ) -> Option<MenuBarLyricResolved> {
        let safe_dt = if dt.is_finite() {
            dt.clamp(0.0, 0.25)
        } else {
            0.016
        };
        let time = self.lyrics_time(now_mono);
        let track_id_matches = self
            .current_track
            .as_ref()
            .map(|t| self.last_sparkle_track_id == t.id)?;
        if !track_id_matches {
            if let Some(ref t) = self.current_track {
                self.last_sparkle_track_id = t.id.clone();
                self.track_changed_unix = now_unix;
            }
        }

        let track = self.current_track.as_ref()?;
        let sparkle_time = (now_unix - self.track_changed_unix).max(0.0);

        let mut current_line_text: String;
        let mut is_unsynced = false;
        let mut current_index: usize = 0;
        let mut peeked_ahead = false;
        let mut is_intro = false;

        if !lines.is_empty() {
            is_unsynced = lines
                .last()
                .is_some_and(|l| l.time == 0.0 && l.end_time == 0.0);
            if is_unsynced {
                let dur = if track.duration > 0.0 {
                    track.duration
                } else {
                    100.0
                };
                let p = (time / dur).clamp(0.0, 1.0);
                current_index = ((p * (lines.len() as f64)) as usize).min(lines.len() - 1);
                current_line_text = lines[current_index].text.clone();
            } else if lines[0].time > 0.0 && time < lines[0].time {
                is_intro = true;
                if sparkle_time < 5.5 {
                    current_line_text = track.name.clone();
                } else if track.artist.is_empty() {
                    current_line_text = format!("♪ {}", track.name);
                } else {
                    current_line_text = format!("♪ {} - {}", track.name, track.artist);
                }
            } else {
                for (idx, line) in lines.iter().enumerate() {
                    if line.time <= time {
                        current_index = idx;
                    } else {
                        break;
                    }
                }
                let active_line = &lines[current_index];
                current_line_text = active_line.text.clone();
                if current_line_text.trim().is_empty() {
                    if current_index + 1 < lines.len() {
                        let next_t = lines[current_index + 1].text.trim();
                        if !next_t.is_empty() {
                            current_line_text = next_t.to_string();
                            peeked_ahead = true;
                        } else {
                            current_line_text = "♪".to_string();
                        }
                    } else {
                        current_line_text = "♪".to_string();
                    }
                }
            }
        } else if is_loading_lyrics || sparkle_time < 5.5 {
            current_line_text = track.name.clone();
        } else if track.artist.is_empty() {
            current_line_text = track.name.clone();
        } else if track.album.is_empty() {
            current_line_text = format!("{} - {}", track.name, track.artist);
        } else {
            current_line_text = format!("{} - {} • {}", track.name, track.artist, track.album);
        }

        if current_line_text.is_empty() {
            current_line_text = "♪".to_string();
        }

        let is_showing_track_title = current_line_text == track.name;
        if current_line_text.chars().count() > 75 {
            current_line_text = truncate_safe(&current_line_text, 75);
        }

        let line_id = if lines.is_empty() || is_intro {
            0
        } else if peeked_ahead && current_index + 1 < lines.len() {
            lines[current_index + 1].id
        } else {
            lines[current_index].id
        };

        let mut progress = 0.0_f64;
        let mut active_word_index: i32 = -1;
        let mut active_word_progress = 0.0_f64;
        let mut active_word_before_start = false;
        let mut active_word_after_end = false;

        if !is_intro && !lines.is_empty() && current_index < lines.len() {
            let active_line = &lines[current_index];
            if peeked_ahead {
                progress = 0.0;
            } else if is_unsynced {
                progress = 1.0;
                active_word_after_end = true;
            } else if !active_line.words.is_empty() && active_line.end_time > active_line.time {
                let vocal_start = active_line
                    .words
                    .first()
                    .map(|w| w.start_time)
                    .unwrap_or(active_line.time);
                let vocal_end = active_line
                    .words
                    .last()
                    .map(|w| w.end_time)
                    .unwrap_or(active_line.end_time);
                let vocal_dur = (vocal_end - vocal_start).max(0.01);

                if time < vocal_start {
                    progress = 0.0;
                    active_word_before_start = true;
                } else if time >= vocal_end {
                    progress = 1.0;
                    active_word_after_end = true;
                } else {
                    progress = ((time - vocal_start) / vocal_dur).clamp(0.0, 1.0);
                    for (wi, w) in active_line.words.iter().enumerate() {
                        if time >= w.start_time && time < w.end_time {
                            active_word_index = wi as i32;
                            let w_dur = (w.end_time - w.start_time).max(0.01);
                            active_word_progress = ((time - w.start_time) / w_dur).clamp(0.0, 1.0);
                            break;
                        } else if time < w.start_time {
                            active_word_index = wi as i32;
                            active_word_progress = 0.0;
                            break;
                        }
                    }
                }
            } else if current_index + 1 < lines.len() {
                let cur_start = lines[current_index].time;
                let next_start = lines[current_index + 1].time;
                let active_dur = (next_start - cur_start).max(0.1).min(8.0);
                progress = ((time - cur_start) / active_dur).clamp(0.0, 1.0);
            } else {
                progress = 1.0;
            }
        }

        let line_changed = current_line_text != self.last_rendered_text;
        if line_changed {
            self.last_rendered_text = current_line_text.clone();
            self.transition_progress = 0.0;
        }
        if self.transition_progress < 1.0 {
            self.transition_progress = (self.transition_progress + safe_dt / 0.42).min(1.0);
        }

        let target_orb = if progress > 0.0 && progress < 1.0 {
            1.0
        } else {
            0.0
        };
        let alpha_smooth = 1.0 - (-15.0 * safe_dt).exp();
        self.animated_orb_alpha += (target_orb - self.animated_orb_alpha) * alpha_smooth;
        if (target_orb - self.animated_orb_alpha).abs() < 0.004 {
            self.animated_orb_alpha = target_orb;
        }

        let target_art_scale = if self.is_playing { 1.0 } else { 0.82 };
        let target_art_opacity = if self.is_playing { 1.0 } else { 0.74 };
        let art_lerp = 1.0 - (-10.0 * safe_dt).exp();
        self.art_scale += (target_art_scale - self.art_scale) * art_lerp;
        self.art_opacity += (target_art_opacity - self.art_opacity) * art_lerp;
        if (target_art_scale - self.art_scale).abs() < 0.004 {
            self.art_scale = target_art_scale;
            self.art_opacity = target_art_opacity;
        }

        let total_sparkle_dur = 5.5_f64;
        let is_sparkling_candidate = !is_ultra_light
            && (is_loading_lyrics || (sparkle_time < total_sparkle_dur && is_showing_track_title));
        let sparkle_cycle_time = if is_loading_lyrics {
            sparkle_time % total_sparkle_dur
        } else {
            sparkle_time
        };
        let is_interlude = current_line_text.contains('✦');

        let is_paused_settling = !self.is_playing
            && ((self.art_scale - 0.82).abs() > 0.005
                || self.transition_progress < 1.0
                || (target_orb - self.animated_orb_alpha).abs() > 0.005
                || is_sparkling_candidate);
        let needs_active_frames = self.is_playing || is_paused_settling;

        Some(MenuBarLyricResolved {
            text: current_line_text,
            line_id,
            progress,
            is_intro,
            is_unsynced,
            is_interlude,
            peeked_ahead,
            active_word_index,
            active_word_progress,
            active_word_after_end,
            active_word_before_start,
            line_changed,
            transition_progress: self.transition_progress,
            animated_orb_alpha: self.animated_orb_alpha,
            art_scale: self.art_scale,
            art_opacity: self.art_opacity,
            needs_active_frames,
            is_sparkling_candidate,
            sparkle_cycle_time,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::lyrics::parse_lrc;

    #[test]
    fn test_monotonic_clock_and_seek_resync() {
        let mut pb = PlaybackEngine::new();
        let tr = PlaybackTrack {
            id: "sp:1".into(),
            name: "Song".into(),
            artist: "Artist".into(),
            album: "Album".into(),
            artwork_url: "".into(),
            duration: 180.0,
            source_id: "com.spotify.client".into(),
        };
        pb.update_playback_state(
            tr.clone(),
            10.0,
            true,
            "com.spotify.client".into(),
            1.0,
            3,
            ClockMode::Exact,
            100.0,
            1000.0,
        );
        let t1 = pb.current_time(101.0);
        assert!((t1 - 11.0).abs() < 0.01);

        // Small backward jitter <= 0.25s clamped forward
        pb.update_playback_state(
            tr.clone(),
            10.9,
            true,
            "com.spotify.client".into(),
            1.0,
            3,
            ClockMode::Exact,
            101.0,
            1001.0,
        );
        assert!(pb.current_time(101.0) >= 11.0);

        // Real backward seek > 0.25s resyncs cleanly
        pb.update_playback_state(
            tr,
            4.0,
            true,
            "com.spotify.client".into(),
            1.0,
            3,
            ClockMode::Exact,
            102.0,
            1002.0,
        );
        assert!((pb.current_time(102.0) - 4.0).abs() < 0.01);
    }

    #[test]
    fn test_pause_settle_to_082() {
        let mut pb = PlaybackEngine::new();
        let tr = PlaybackTrack {
            id: "sp:2".into(),
            name: "Song".into(),
            artist: "Artist".into(),
            album: "".into(),
            artwork_url: "https://example.com/a.jpg".into(),
            duration: 180.0,
            source_id: "com.tidal.desktop".into(),
        };
        let d1 = pb.update_playback_state(
            tr.clone(),
            5.0,
            false,
            "com.tidal.desktop".into(),
            1.0,
            3,
            ClockMode::Exact,
            10.0,
            2000.0,
        );
        assert!(d1.artwork_url_changed);
        let mut tr_no_url = tr;
        tr_no_url.artwork_url = "".into();
        let d2 = pb.update_playback_state(
            tr_no_url,
            5.0,
            false,
            "com.tidal.desktop".into(),
            1.0,
            3,
            ClockMode::Exact,
            11.0,
            2001.0,
        );
        assert!(!d2.artwork_url_changed);

        let lines = parse_lrc("[00:01.00]Hello world\n[00:10.00]Next line");
        let mut last = None;
        for step in 0..80 {
            last = pb.step_menubar_frame(
                &lines,
                0.016,
                11.0 + (step as f64) * 0.016,
                2001.0 + (step as f64) * 0.016,
                false,
                true,
            );
        }
        let frame = last.unwrap();
        assert!((frame.art_scale - 0.82).abs() < 0.01);
        assert!(!frame.needs_active_frames);
    }

    #[test]
    fn test_multi_source_stop_isolation_and_nan_dt() {
        let mut pb = PlaybackEngine::new();
        let tr = PlaybackTrack {
            id: "ytm:1".into(),
            name: "Track".into(),
            artist: "Artist".into(),
            album: "".into(),
            artwork_url: "".into(),
            duration: 200.0,
            source_id: "com.google.Chrome".into(),
        };
        pb.update_playback_state(
            tr,
            12.0,
            true,
            "com.google.Chrome".into(),
            1.0,
            3,
            ClockMode::Exact,
            50.0,
            5000.0,
        );
        assert!(!pb.mark_stopped("com.tidal.desktop", 0, false));
        assert!(pb.current_track.is_some());
        let f = pb
            .step_menubar_frame(&[], f64::NAN, 50.1, 5000.1, false, false)
            .unwrap();
        assert!(f.art_scale.is_finite());
        assert!(pb.mark_stopped("com.google.Chrome", 2, true));
        assert!(!pb.mark_stopped("com.google.Chrome", 2, true));
    }

    #[test]
    fn test_playback_rate_seek_hold_and_lyrics_offset() {
        let mut pb = PlaybackEngine::new();
        let tr = PlaybackTrack {
            id: "yt:Quqw6lu2sOY".into(),
            name: "Over".into(),
            artist: "Lucky Daye".into(),
            album: "".into(),
            artwork_url: "".into(),
            duration: 205.0,
            source_id: "com.apple.Safari".into(),
        };
        // 1.5x speed playback
        pb.update_playback_state(
            tr.clone(),
            20.0,
            true,
            "com.apple.Safari".into(),
            1.5,
            15,
            ClockMode::Exact,
            100.0,
            1000.0,
        );
        assert!((pb.current_time(102.0) - 23.0).abs() < 0.01);

        // Optimistic seek to 85.0 activates 1.5s seek-hold grace window
        pb.seek_local(85.0, 102.0);
        // Stale in-flight poll with old 23.0 must be ignored!
        pb.update_playback_state(
            tr.clone(),
            23.0,
            true,
            "com.apple.Safari".into(),
            1.5,
            15,
            ClockMode::Exact,
            102.3,
            1002.3,
        );
        assert!(pb.current_time(102.3) >= 85.0);

        // Per-track lyrics offset separates player time from lyrics time
        pb.set_lyrics_offset(-15.0);
        let p_time = pb.current_time(102.3);
        let l_time = pb.lyrics_time(102.3);
        assert!((p_time - l_time - 15.0).abs() < 0.01);

        // Switching to a different YouTube video ID of the same song triggers track_changed and resets offset
        let mut tr_mv = tr;
        tr_mv.id = "yt:DifferentMV".into();
        let d = pb.update_playback_state(
            tr_mv,
            0.0,
            true,
            "com.apple.Safari".into(),
            1.0,
            15,
            ClockMode::Exact,
            105.0,
            1005.0,
        );
        assert!(d.track_changed);
        assert_eq!(pb.lyrics_offset, 0.0);
    }

    #[test]
    fn test_approximate_clock_never_resets_and_reanchors() {
        let mut pb = PlaybackEngine::new();
        let tr = PlaybackTrack {
            id: "yt:abc".into(),
            name: "Macarena".into(),
            artist: "Los Del Rio".into(),
            album: "".into(),
            artwork_url: "".into(),
            duration: 0.0,
            source_id: "com.apple.Safari".into(),
        };
        pb.update_playback_state(
            tr.clone(),
            0.0,
            true,
            "com.apple.Safari".into(),
            1.0,
            0,
            ClockMode::Approximate,
            10.0,
            1000.0,
        );
        // After 10 seconds, a repeated poll sending position=0.0 must NOT rewind clock!
        pb.update_playback_state(
            tr,
            0.0,
            true,
            "com.apple.Safari".into(),
            1.0,
            0,
            ClockMode::Approximate,
            20.0,
            1010.0,
        );
        assert!((pb.current_time(20.0) - 10.0).abs() < 0.05);
        // Re-anchor to active lyric line at 42.5s
        pb.reanchor_local(42.5, 20.0);
        assert!((pb.current_time(21.0) - 43.5).abs() < 0.05);
    }
}
