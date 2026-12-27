import AppKit
import CLyricsCore
import Foundation
import ImageIO

// MARK: - Capability Contract, Clock Mode & Lyrics Status

public struct PlayerCapabilities: OptionSet, Equatable, Sendable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let exactClock         = PlayerCapabilities(rawValue: 1 << 0)
    public static let canSeek            = PlayerCapabilities(rawValue: 1 << 1)
    public static let canControlPlayback = PlayerCapabilities(rawValue: 1 << 2)
    public static let hasPlaybackRate    = PlayerCapabilities(rawValue: 1 << 3)
    public static let requiresBrowserJS  = PlayerCapabilities(rawValue: 1 << 4)
    public static let canLocalReanchor   = PlayerCapabilities(rawValue: 1 << 5)
    public static let isAdPlaying        = PlayerCapabilities(rawValue: 1 << 6)

    public static let fullNative: PlayerCapabilities = [.exactClock, .canSeek, .canControlPlayback]
    public static let fullBrowserJS: PlayerCapabilities = [.exactClock, .canSeek, .canControlPlayback, .hasPlaybackRate]
    public static let approxBrowserNoJS: PlayerCapabilities = [.requiresBrowserJS, .canLocalReanchor]
    public static let approxWindowOnly: PlayerCapabilities = [.canLocalReanchor]
}

public enum ClockMode: Int32, Equatable, Sendable {
    case exact = 0
    case approximate = 1
}

public enum LyricsStatusModel: Int32, Equatable, Sendable {
    case idle = 0
    case loading = 1
    case synced = 2
    case unsynced = 3
    case instrumental = 4
    case notFound = 5
    case skippedNonMusic = 6
}

// MARK: - Per-Track Lyrics Offset Calibration Store (Bounded LRU in UserDefaults)

@MainActor
public final class TrackCalibrationStore {
    public static let shared = TrackCalibrationStore()
    private static let storageKey = "track_calibrations_v1"
    private static let maxEntries = 500

    private struct Entry: Codable {
        var lyricsOffset: Double
        var updatedAt: TimeInterval
    }

    private var entries: [String: Entry] = [:]

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([String: Entry].self, from: data) {
            self.entries = decoded
        }
    }

    public static func calibrationKey(for track: TrackModel) -> String {
        if track.id.hasPrefix("yt:") {
            return track.id
        }
        let n = track.name.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let a = track.artist.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(track.sourceID)|\(n)|\(a)"
    }

    public func offset(for track: TrackModel) -> Double {
        entries[Self.calibrationKey(for: track)]?.lyricsOffset ?? 0.0
    }

    public func setOffset(_ offset: Double, for track: TrackModel) {
        let key = Self.calibrationKey(for: track)
        if abs(offset) < 0.02 {
            entries.removeValue(forKey: key)
        } else {
            entries[key] = Entry(lyricsOffset: offset, updatedAt: Date().timeIntervalSince1970)
            if entries.count > Self.maxEntries {
                let oldest = entries.sorted { $0.value.updatedAt < $1.value.updatedAt }.prefix(entries.count - Self.maxEntries)
                for (k, _) in oldest { entries.removeValue(forKey: k) }
            }
        }
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }
}

// MARK: - Domain Models

public struct TrackModel: Equatable, Sendable {
    public var id: String
    public var name: String
    public var artist: String
    public var album: String
    public var artworkURL: String?
    public var artworkData: Data?
    public var duration: Double
    /// Canonical player bundle ID (e.g. "com.spotify.client", "com.apple.Music", "com.apple.Safari")
    public var sourceID: String
    /// Human-readable source label (e.g. "Spotify", "YouTube (Safari)", "TIDAL")
    public var sourceDisplayName: String
    /// Process bundle ID to tap for CoreAudio waveform/haptics
    public var audioBundleID: String
    /// Runtime playback/seek capabilities for truthful UI & controls
    public var capabilities: PlayerCapabilities
    public var clockMode: ClockMode
    public var playbackRate: Double
    /// False for general YouTube watch pages where spoken-word non-music filtering should apply
    public var isStrictMusicSource: Bool
    /// Optional YouTube video ID & Closed Caption (CC) metadata for live video subtitle sync
    public var youtubeVideoID: String?
    public var youtubeCaptionURL: String?
    public var youtubeCaptionLang: String?
    public var youtubeCaptionsActive: Bool
    public var youtubeIsNonMusicVideo: Bool
    public var youtubeLiveCaptionText: String?

    public init(
        id: String,
        name: String,
        artist: String,
        album: String,
        artworkURL: String? = nil,
        artworkData: Data? = nil,
        duration: Double = 0,
        sourceID: String,
        sourceDisplayName: String? = nil,
        audioBundleID: String? = nil,
        capabilities: PlayerCapabilities = .fullNative,
        clockMode: ClockMode = .exact,
        playbackRate: Double = 1.0,
        isStrictMusicSource: Bool = true,
        youtubeVideoID: String? = nil,
        youtubeCaptionURL: String? = nil,
        youtubeCaptionLang: String? = nil,
        youtubeCaptionsActive: Bool = false,
        youtubeIsNonMusicVideo: Bool = false,
        youtubeLiveCaptionText: String? = nil
    ) {
        self.id = id
        self.name = name
        self.artist = artist
        self.album = album
        self.artworkURL = artworkURL
        self.artworkData = artworkData
        self.duration = duration
        self.sourceID = sourceID
        self.sourceDisplayName = sourceDisplayName ?? MusicSourceRegistry.shared.displayName(forBundleID: sourceID)
        self.audioBundleID = audioBundleID ?? sourceID
        self.capabilities = capabilities
        self.clockMode = clockMode
        self.playbackRate = playbackRate
        self.isStrictMusicSource = isStrictMusicSource
        self.youtubeVideoID = youtubeVideoID
        self.youtubeCaptionURL = youtubeCaptionURL
        self.youtubeCaptionLang = youtubeCaptionLang
        self.youtubeCaptionsActive = youtubeCaptionsActive
        self.youtubeIsNonMusicVideo = youtubeIsNonMusicVideo
        self.youtubeLiveCaptionText = youtubeLiveCaptionText
    }
}

public struct LyricWordModel: Decodable, Equatable, Sendable {
    public let id: UInt64
    public let text: String
    public let startTime: Double
    public let endTime: Double
    public let index: Int

    enum CodingKeys: String, CodingKey {
        case id, text, index
        case startTime = "start_time"
        case endTime = "end_time"
    }
}

public struct LyricLineModel: Decodable, Equatable, Sendable {
    public let id: UInt64
    public let time: Double
    public let endTime: Double
    public let text: String
    public let words: [LyricWordModel]
    public let isBackgroundVocal: Bool

    enum CodingKeys: String, CodingKey {
        case id, time, text, words
        case endTime = "end_time"
        case isBackgroundVocal = "is_background_vocal"
    }
}

public struct WaveformThemeModel: Sendable {
    public var topColor: NSColor
    public var bottomColor: NSColor
    public var glowColor: NSColor
    public var accentColor: NSColor

    public static let fallback = WaveformThemeModel(
        topColor: NSColor(calibratedRed: 1.0, green: 0.88, blue: 0.1, alpha: 1.0),
        bottomColor: NSColor(calibratedRed: 1.0, green: 0.50, blue: 0.0, alpha: 1.0),
        glowColor: NSColor(calibratedRed: 1.0, green: 0.75, blue: 0.1, alpha: 0.65),
        accentColor: NSColor(calibratedRed: 1.0, green: 0.95, blue: 0.3, alpha: 1.0)
    )
}

public enum UpdateStateModel: Equatable, Sendable {
    case idle
    case checking
    case upToDate
    case updateAvailable(version: String, releaseNotes: String, downloadUrl: String)
    case downloading(progress: Double)
    case installing
    case failed(error: String)
}

public struct MenuBarStepResult {
    public let hasTrack: Bool
    public let text: String
    public let lineId: UInt64
    public let progress: Double
    public let isIntro: Bool
    public let isUnsynced: Bool
    public let isInterlude: Bool
    public let peekedAhead: Bool
    public let activeWordIndex: Int
    public let activeWordProgress: Double
    public let activeWordBeforeStart: Bool
    public let activeWordAfterEnd: Bool
    public let lineChanged: Bool
    public let transitionProgress: Double
    public let animatedOrbAlpha: Double
    public let artScale: Double
    public let artOpacity: Double
    public let needsActiveFrames: Bool
    public let isSparklingCandidate: Bool
    public let sparkleCycleTime: Double
}

private struct RustUpdateCheckOutcome: Decodable {
    let updateAvailable: Bool
    let version: String
    let releaseNotes: String
    let downloadUrl: String
    let endpoints: RustEndpoints?
    let error: String?

    enum CodingKeys: String, CodingKey {
        case version
        case updateAvailable = "update_available"
        case releaseNotes = "release_notes"
        case downloadUrl = "download_url"
        case endpoints
        case error
    }
}

private struct RustEndpoints: Decodable {
    let lrclibSearch: String
    let lrclibGet: String
    let lyricsOvh: String

    enum CodingKeys: String, CodingKey {
        case lrclibSearch = "lrclib_search"
        case lrclibGet = "lrclib_get"
        case lyricsOvh = "lyrics_ovh"
    }
}

// MARK: - Artwork Cache & Fast Color Extraction

@MainActor
public final class ArtworkCache {
    public static let shared = ArtworkCache()
    private let cache = NSCache<NSString, NSImage>()

    private init() {
        if AppPerformance.isUltraLightMode {
            cache.countLimit = 30
            cache.totalCostLimit = 12 * 1024 * 1024
        } else {
            cache.countLimit = 100
            cache.totalCostLimit = 30 * 1024 * 1024
        }
    }

    public func image(forKey key: String) -> NSImage? {
        cache.object(forKey: key as NSString)
    }

    public func setImage(_ image: NSImage, forKey key: String) {
        let cost = max(1, Int(image.size.width * image.size.height * 4))
        cache.setObject(image, forKey: key as NSString, cost: cost)
    }

    public static func cacheKey(for track: TrackModel) -> String {
        if track.id.hasPrefix("yt:") { return track.id }
        let nameKey = track.name.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let artistKey = track.artist.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let albumKey = track.album.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(track.sourceID)|\(nameKey)|\(artistKey)|\(albumKey)"
    }

    public static func normalizeKey(name: String, artist: String, album: String) -> String {
        let nameKey = name.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let artistKey = artist.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let albumKey = album.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(nameKey)|\(artistKey)|\(albumKey)"
    }

    public func storeImage(_ image: NSImage, for track: TrackModel) {
        let primary = Self.cacheKey(for: track)
        setImage(image, forKey: primary)
        // Never pollute cross-source cache with YouTube 16:9 thumbnails or empty-artist tracks
        if !track.id.hasPrefix("yt:") && !track.name.isEmpty && !track.artist.isEmpty {
            let normalized = Self.normalizeKey(name: track.name, artist: track.artist, album: track.album)
            if normalized != primary {
                setImage(image, forKey: normalized)
            }
        }
    }

    public func findImage(for track: TrackModel) -> NSImage? {
        if let exact = image(forKey: Self.cacheKey(for: track)) {
            return exact
        }
        guard !track.id.hasPrefix("yt:"), !track.artist.isEmpty else { return nil }
        return image(forKey: Self.normalizeKey(name: track.name, artist: track.artist, album: track.album))
    }
}

public enum ColorExtractor {
    @MainActor
    public static func extractWaveformTheme(from image: NSImage) -> WaveformThemeModel {
        let w = 48
        let h = 48
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else {
            return .fallback
        }

        let res: CFfiWaveformTheme? = rgba.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: w,
                    height: h,
                    bitsPerComponent: 8,
                    bytesPerRow: w * 4,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
                  ) else {
                return nil
            }
            if let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                ctx.interpolationQuality = .low
                ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            } else {
                let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = nsCtx
                image.draw(in: NSRect(x: 0, y: 0, width: w, height: h), from: .zero, operation: .copy, fraction: 1.0)
                NSGraphicsContext.restoreGraphicsState()
            }
            return lyrics_core_extract_waveform_theme_rgba(base.assumingMemoryBound(to: UInt8.self), w, h)
        }
        guard let res else { return .fallback }

        func toNS(_ c: CFfiRgbaColor) -> NSColor {
            NSColor(calibratedRed: CGFloat(c.r), green: CGFloat(c.g), blue: CGFloat(c.b), alpha: CGFloat(c.a))
        }
        return WaveformThemeModel(
            topColor: toNS(res.top),
            bottomColor: toNS(res.bottom),
            glowColor: toNS(res.glow),
            accentColor: toNS(res.accent)
        )
    }

    public static func decodeCompactImage(from data: Data, maxDimension: CGFloat) -> NSImage? {
        guard !data.isEmpty else { return nil }
        if let src = CGImageSourceCreateWithData(data as CFData, nil) {
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: Int(maxDimension)
            ]
            if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) {
                return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }
        }
        return NSImage(data: data)
    }
}

// MARK: - Nonisolated C ABI Callbacks (Safe to invoke from Rust threads under Swift 6)

private func onRustLyricsReady(_ ctx: UInt, _ requestId: UInt64) {
    DispatchQueue.main.async {
        MainActor.assumeIsolated {
            LyricsCoreEngine.shared.syncLyricsFromRust()
        }
    }
}

private func onRustUpdateChecked(_ ctx: UInt, _ outcomePtr: UnsafeMutablePointer<CChar>?) {
    var json = "{}"
    if let p = outcomePtr {
        json = String(cString: p)
        lyrics_core_free_string(p)
    }
    DispatchQueue.main.async {
        MainActor.assumeIsolated {
            LyricsCoreEngine.shared.handleUpdateCheckJSON(json)
        }
    }
}

private func onRustDownloadProgress(_ ctx: UInt, _ progress: Double) {
    DispatchQueue.main.async {
        MainActor.assumeIsolated {
            LyricsCoreEngine.shared.handleDownloadProgress(progress, transferID: ctx)
        }
    }
}

private func onRustDownloadComplete(_ ctx: UInt, _ success: Bool, _ errPtr: UnsafeMutablePointer<CChar>?) {
    var errStr = ""
    if let e = errPtr {
        errStr = String(cString: e)
        lyrics_core_free_string(e)
    }
    DispatchQueue.main.async {
        MainActor.assumeIsolated {
            LyricsCoreEngine.shared.handleDownloadComplete(success: success, error: errStr, transferID: ctx)
        }
    }
}

// MARK: - Rust Core Facade

@MainActor
public final class LyricsCoreEngine {
    public static let shared = LyricsCoreEngine()

    public let coreHandle: OpaquePointer
    public let audioHandle: OpaquePointer
    public let hapticsHandle: OpaquePointer

    // State
    public private(set) var currentTrack: TrackModel?
    public private(set) var isPlaying: Bool = false
    public private(set) var activeSourceID: String = "com.spotify.client"
    public private(set) var activeSourceDisplayName: String = "Spotify"
    public private(set) var activeAudioBundleID: String = "com.spotify.client"
    public private(set) var activeCapabilities: PlayerCapabilities = .fullNative
    public private(set) var activeClockMode: ClockMode = .exact
    public private(set) var lyrics: [LyricLineModel] = []
    public private(set) var isLyricsLoading: Bool = false
    public private(set) var lyricsStatus: LyricsStatusModel = .idle
    public private(set) var lyricsOffset: Double = 0.0

    public private(set) var artworkImage: NSImage?
    public private(set) var artworkRevision: Int = 0
    public var isPanelVisible: Bool = false

    public private(set) var updateState: UpdateStateModel = .idle
    public private(set) var showUpdateModal: Bool = false
    public var hasUpdate: Bool {
        if case .updateAvailable = updateState { return true }
        return false
    }

    public var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "3.1.0"
    }
    public var currentBuild: Int {
        Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0") ?? 0
    }

    // Notifications for lightweight AppKit observers
    public static let trackDidChangeNotification = Notification.Name("RustCoreTrackDidChange")
    public static let lyricsDidChangeNotification = Notification.Name("RustCoreLyricsDidChange")
    public static let artworkDidChangeNotification = Notification.Name("RustCoreArtworkDidChange")
    public static let playStateDidChangeNotification = Notification.Name("RustCorePlayStateDidChange")
    public static let playbackDidSeekNotification = Notification.Name("RustCorePlaybackDidSeek")
    public static let capabilitiesDidChangeNotification = Notification.Name("RustCoreCapabilitiesDidChange")
    public static let lyricsOffsetDidChangeNotification = Notification.Name("RustCoreLyricsOffsetDidChange")
    public static let updateStateDidChangeNotification = Notification.Name("RustCoreUpdateStateDidChange")

    private var artworkGeneration: Int = 0
    private var artworkTask: Task<Void, Never>?
    private var inFlightArtworkKey: String?
    private var artworkIsAuthoritative: Bool = false
    private var attemptedYouTubeCCForVideoID: String? = nil
    private let retryIntervals: [UInt64] = [300_000_000, 800_000_000, 1_500_000_000]
    private var isManualUpdateCheck = false
    private var downloadTransferID: UInt = 0
    private var activeDmgPath: String = ""

    // Preallocated scratch buffer for 60 FPS zero-allocation bar ticking
    private var waveformFloatScratch: [Float] = Array(repeating: 2.5, count: 128)
    private var lastSubmittedBandCount: Int = -1

    private init() {
        self.coreHandle = lyrics_core_create()!
        self.audioHandle = lyrics_core_audio_create()!
        self.hapticsHandle = lyrics_core_haptics_create()!

        syncSavedEndpoints()

        let savedHapticType = Int32(UserDefaults.standard.integer(forKey: AppSettingKey.hapticActuatorType))
        lyrics_core_haptics_set_actuator_type(hapticsHandle, savedHapticType)
        let latencyOffset = UserDefaults.standard.double(forKey: "hapticLatencyOffset")
        lyrics_core_haptics_set_latency_offset(hapticsHandle, latencyOffset)

        // Auto-check updates 3 seconds after launch
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            self?.checkForUpdates(manual: false)
        }
    }

    private func syncSavedEndpoints() {
        let ud = UserDefaults.standard
        let search = ud.string(forKey: "config_lrclib_search") ?? ""
        let get = ud.string(forKey: "config_lrclib_get") ?? ""
        let ovh = ud.string(forKey: "config_lyrics_ovh") ?? ""
        search.withCString { sPtr in
            get.withCString { gPtr in
                ovh.withCString { oPtr in
                    lyrics_core_lyrics_set_endpoints(coreHandle, sPtr, gPtr, oPtr)
                }
            }
        }
    }

    /// True player playback time (for timeline scrubber, timestamps, and previousTrack >3s rule).
    public func currentTime() -> Double {
        lyrics_core_playback_current_time(coreHandle, ProcessInfo.processInfo.systemUptime)
    }

    /// Offset-adjusted timeline used for highlighting lyrics (for YouTube MV intro/outro calibration).
    public func lyricsTime() -> Double {
        lyrics_core_playback_lyrics_time(coreHandle, ProcessInfo.processInfo.systemUptime)
    }

    /// Returns real track duration if known, or synthesizes a clean fallback from the last synced lyric line.
    public func effectiveDuration() -> Double {
        if let d = currentTrack?.duration, d.isFinite, d > 1.0 {
            return d
        }
        if let last = lyrics.last {
            let candidate = max(last.endTime, last.time)
            if candidate > 1.0 { return candidate + 5.0 }
        }
        return 0.0
    }

    public func seekLocal(to time: Double) {
        let safeTime = time.isFinite ? max(0, time) : 0
        lyrics_core_playback_seek_local(coreHandle, safeTime, ProcessInfo.processInfo.systemUptime)
        NotificationCenter.default.post(name: Self.playbackDidSeekNotification, object: self)
    }

    public func reanchorLocal(to time: Double) {
        let safeTime = time.isFinite ? max(0, time) : 0
        lyrics_core_playback_reanchor_local(coreHandle, safeTime, ProcessInfo.processInfo.systemUptime)
        NotificationCenter.default.post(name: Self.playbackDidSeekNotification, object: self)
    }

    public func setLyricsOffset(_ offsetSecs: Double) {
        let clamped = offsetSecs.isFinite ? max(-120.0, min(120.0, (offsetSecs * 10.0).rounded() / 10.0)) : 0.0
        self.lyricsOffset = clamped
        lyrics_core_playback_set_lyrics_offset(coreHandle, clamped)
        if let track = currentTrack {
            TrackCalibrationStore.shared.setOffset(clamped, for: track)
        }
        NotificationCenter.default.post(name: Self.lyricsOffsetDidChangeNotification, object: self)
        NotificationCenter.default.post(name: Self.playbackDidSeekNotification, object: self)
    }

    public func adjustLyricsOffset(by deltaSecs: Double) {
        setLyricsOffset(lyricsOffset + deltaSecs)
    }

    /// 1-click "Sync Lyrics to This Line": calibrates MV intro offset on exact clocks or re-anchors approximate clocks!
    public func syncLyricsToLine(_ line: LyricLineModel) {
        guard line.time > 0 || line.endTime > 0 else { return }
        if activeClockMode == .approximate {
            if abs(lyricsOffset) >= 0.001 {
                setLyricsOffset(0.0)
            }
            reanchorLocal(to: line.time)
        } else {
            let playerNow = currentTime()
            setLyricsOffset(line.time - playerNow)
        }
    }

    public func togglePlayStateLocal() {
        guard currentTrack != nil else { return }
        isPlaying.toggle()
        lyrics_core_playback_set_playing_local(coreHandle, isPlaying, ProcessInfo.processInfo.systemUptime)
        NotificationCenter.default.post(name: Self.playStateDidChangeNotification, object: self)
    }

    public func updatePlaybackState(track: TrackModel, position: Double, isPlaying: Bool) {
        guard !track.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

        let safePos = position.isFinite ? max(0, position) : 0
        let safeDur = track.duration.isFinite ? max(0, track.duration) : 0
        let safeRate = (track.playbackRate.isFinite && track.playbackRate > 0) ? track.playbackRate : 1.0
        let nowMono = ProcessInfo.processInfo.systemUptime
        let nowUnix = Date().timeIntervalSince1970

        let delta: CFfiPlaybackDelta = track.id.withCString { idPtr in
            track.name.withCString { namePtr in
                track.artist.withCString { artPtr in
                    track.album.withCString { albPtr in
                        (track.artworkURL ?? "").withCString { urlPtr in
                            track.sourceID.withCString { srcPtr in
                                lyrics_core_playback_update(
                                    coreHandle,
                                    idPtr,
                                    namePtr,
                                    artPtr,
                                    albPtr,
                                    urlPtr,
                                    safeDur,
                                    safePos,
                                    isPlaying,
                                    srcPtr,
                                    safeRate,
                                    track.capabilities.rawValue,
                                    track.clockMode.rawValue,
                                    nowMono,
                                    nowUnix
                                )
                            }
                        }
                    }
                }
            }
        }

        let audioBundleChanged = (track.audioBundleID != activeAudioBundleID)
        if delta.source_changed || audioBundleChanged {
            self.activeSourceID = track.sourceID
            self.activeSourceDisplayName = track.sourceDisplayName
            self.activeAudioBundleID = track.audioBundleID
            NotificationCenter.default.post(
                name: Notification.Name("ActiveMusicSourceChanged"),
                object: nil,
                userInfo: [
                    "bundleID": track.audioBundleID,
                    "sourceID": track.sourceID
                ]
            )
        } else if track.sourceDisplayName != activeSourceDisplayName {
            self.activeSourceDisplayName = track.sourceDisplayName
        }

        let capsChanged = (track.capabilities != activeCapabilities || track.clockMode != activeClockMode)
        self.activeCapabilities = track.capabilities
        self.activeClockMode = track.clockMode

        let prevTrack = self.currentTrack
        var updatedTrack = track
        updatedTrack.duration = safeDur
        let hasNewEmbeddedArtwork = (updatedTrack.artworkData != nil && prevTrack?.artworkData == nil)
        if !delta.track_changed {
            if updatedTrack.artworkData == nil {
                updatedTrack.artworkData = prevTrack?.artworkData
            }
            if updatedTrack.artworkURL == nil {
                updatedTrack.artworkURL = prevTrack?.artworkURL
            }
            if updatedTrack.duration <= 0, let prevDur = prevTrack?.duration, prevDur > 0 {
                updatedTrack.duration = prevDur
            }
            if updatedTrack.youtubeCaptionURL == nil {
                updatedTrack.youtubeCaptionURL = prevTrack?.youtubeCaptionURL
            }
            if updatedTrack.youtubeCaptionLang == nil {
                updatedTrack.youtubeCaptionLang = prevTrack?.youtubeCaptionLang
            }
        }
        self.currentTrack = updatedTrack

        if delta.play_state_changed {
            self.isPlaying = isPlaying
            NotificationCenter.default.post(name: Self.playStateDidChangeNotification, object: self)
        }

        let ytCaptionsChanged = !delta.track_changed
            && updatedTrack.youtubeVideoID != nil
            && (updatedTrack.youtubeCaptionsActive != (prevTrack?.youtubeCaptionsActive ?? false)
                || updatedTrack.youtubeCaptionLang != prevTrack?.youtubeCaptionLang
                || (updatedTrack.youtubeCaptionURL != nil && updatedTrack.youtubeCaptionURL != prevTrack?.youtubeCaptionURL))

        if delta.track_changed {
            // Restore saved per-track lyrics sync offset immediately
            let savedOffset = TrackCalibrationStore.shared.offset(for: updatedTrack)
            self.lyricsOffset = savedOffset
            lyrics_core_playback_set_lyrics_offset(coreHandle, savedOffset)

            self.inFlightArtworkKey = nil
            self.artworkIsAuthoritative = false
            self.attemptedYouTubeCCForVideoID = nil
            if let cached = ArtworkCache.shared.findImage(for: updatedTrack) {
                ArtworkCache.shared.storeImage(cached, for: updatedTrack)
                self.artworkTask?.cancel()
                self.artworkGeneration += 1
                self.artworkImage = cached
                self.artworkIsAuthoritative = (updatedTrack.artworkURL != nil || updatedTrack.artworkData != nil)
                self.artworkRevision += 1
            } else {
                self.artworkImage = nil
                self.artworkRevision += 1
                self.loadArtwork(for: updatedTrack, force: true, bypassCache: false)
            }
            self.fetchLyrics(for: updatedTrack)
            NotificationCenter.default.post(name: Self.lyricsOffsetDidChangeNotification, object: self)
            NotificationCenter.default.post(name: Self.trackDidChangeNotification, object: self)
        } else {
            if delta.artwork_url_changed || hasNewEmbeddedArtwork {
                // Upgrade artwork whenever a new authoritative URL/embedded image/album arrives (even if a fallback was shown)
                let shouldBypass = (delta.artwork_url_changed || hasNewEmbeddedArtwork || !self.artworkIsAuthoritative)
                self.loadArtwork(for: updatedTrack, force: true, bypassCache: shouldBypass)
            }
            if ytCaptionsChanged {
                self.fetchLyrics(for: updatedTrack)
            }
        }

        // Instant on-screen YouTube CC DOM fallback when timedtext HTTP isn't available yet (e.g. private/members videos)
        if Self.isYouTubeCaptionsEnabled,
           let liveCC = updatedTrack.youtubeLiveCaptionText,
           !liveCC.isEmpty,
           !self.isLyricsLoading,
           self.lyrics.count <= 2 {
            let nowT = self.currentTime()
            liveCC.withCString { ccPtr in
                lyrics_core_lyrics_set_live_caption(coreHandle, ccPtr, nowT)
            }
            self.syncLyricsFromRust()
        }

        if capsChanged {
            NotificationCenter.default.post(name: Self.capabilitiesDidChangeNotification, object: self)
        }
    }

    public func handleStopped(sourceID: String, threshold: Int32, isNotRunning: Bool) {
        let cleared = sourceID.withCString { srcPtr in
            lyrics_core_playback_mark_stopped(coreHandle, srcPtr, threshold, isNotRunning)
        }
        if cleared {
            self.currentTrack = nil
            self.isPlaying = false
            self.lyrics = []
            self.isLyricsLoading = false
            self.lyricsStatus = .idle
            self.lyricsOffset = 0.0
            lyrics_core_lyrics_clear(coreHandle)
            self.artworkTask?.cancel()
            self.artworkTask = nil
            self.inFlightArtworkKey = nil
            self.artworkIsAuthoritative = false
            self.attemptedYouTubeCCForVideoID = nil
            self.artworkGeneration += 1
            self.artworkImage = nil
            self.artworkRevision += 1
            NotificationCenter.default.post(name: Self.lyricsDidChangeNotification, object: self)
            NotificationCenter.default.post(name: Self.playStateDidChangeNotification, object: self)
            NotificationCenter.default.post(name: Self.trackDidChangeNotification, object: self)
        }
    }

    public func setArtworkURLIfMissing(
        _ urlString: String,
        expectedTrackName: String,
        expectedArtist: String? = nil,
        expectedSourceID: String? = nil
    ) {
        guard !urlString.isEmpty, let cur = currentTrack, cur.name == expectedTrackName else { return }
        if let expArtist = expectedArtist, cur.artist != expArtist { return }
        if let expSrc = expectedSourceID, cur.sourceID != expSrc { return }
        if cur.artworkURL != urlString || artworkImage == nil || !artworkIsAuthoritative {
            self.currentTrack?.artworkURL = urlString
            if let updated = self.currentTrack {
                self.loadArtwork(for: updated, force: true, bypassCache: true)
            }
        }
    }

    // MARK: - Lyrics & YouTube CC Fetch via Rust

    public static var isYouTubeCaptionsEnabled: Bool {
        if UserDefaults.standard.object(forKey: AppSettingKey.youtubeCaptionsEnabled) == nil {
            return true
        }
        return UserDefaults.standard.bool(forKey: AppSettingKey.youtubeCaptionsEnabled)
    }

    public func refreshCurrentTrackLyricsOrCaptions() {
        guard let track = currentTrack else { return }
        attemptedYouTubeCCForVideoID = nil
        lyrics_core_lyrics_clear(coreHandle)
        fetchLyrics(for: track)
    }

    private func fetchYouTubeCaptionsDirectly(for track: TrackModel, videoID: String, allowMusicFallback: Bool) {
        attemptedYouTubeCCForVideoID = videoID
        let preferredLang = (track.youtubeCaptionLang?.isEmpty == false)
            ? track.youtubeCaptionLang!
            : (Locale.preferredLanguages.first?.split(separator: "-").first.map(String.init) ?? "th")
        let capURL = track.youtubeCaptionURL ?? ""

        let cacheHit = videoID.withCString { vidPtr in
            capURL.withCString { urlPtr in
                preferredLang.withCString { langPtr in
                    track.name.withCString { tPtr in
                        track.artist.withCString { aPtr in
                            track.album.withCString { alPtr in
                                lyrics_core_lyrics_fetch_youtube_captions(
                                    coreHandle,
                                    vidPtr,
                                    urlPtr,
                                    langPtr,
                                    allowMusicFallback,
                                    tPtr,
                                    aPtr,
                                    alPtr,
                                    track.duration,
                                    0,
                                    onRustLyricsReady
                                )
                            }
                        }
                    }
                }
            }
        }

        if cacheHit {
            syncLyricsFromRust()
        } else {
            self.isLyricsLoading = lyrics_core_lyrics_is_loading(coreHandle)
            self.lyricsStatus = LyricsStatusModel(rawValue: lyrics_core_lyrics_get_status(coreHandle)) ?? .loading
            if self.isLyricsLoading {
                self.lyrics = []
                NotificationCenter.default.post(name: Self.lyricsDidChangeNotification, object: self)
            }
        }
    }

    public func fetchLyrics(for track: TrackModel) {
        guard !track.name.isEmpty else {
            self.lyrics = []
            self.isLyricsLoading = false
            self.lyricsStatus = .idle
            NotificationCenter.default.post(name: Self.lyricsDidChangeNotification, object: self)
            return
        }

        // Priority 1: Non-music YouTube video OR user explicitly turned YouTube CC ON -> load YouTube CC immediately!
        // (Music videos with CC OFF try studio LRCLIB lyrics first, then auto-fallback to YouTube CC in syncLyricsFromRust.)
        if Self.isYouTubeCaptionsEnabled,
           let vid = track.youtubeVideoID, !vid.isEmpty,
           (track.youtubeIsNonMusicVideo || track.youtubeCaptionsActive) {
            fetchYouTubeCaptionsDirectly(
                for: track,
                videoID: vid,
                allowMusicFallback: !track.youtubeIsNonMusicVideo
            )
            return
        }

        let cacheHit = track.name.withCString { tPtr in
            track.artist.withCString { aPtr in
                track.album.withCString { alPtr in
                    lyrics_core_lyrics_fetch(
                        coreHandle,
                        tPtr,
                        aPtr,
                        alPtr,
                        track.duration,
                        track.isStrictMusicSource,
                        0,
                        onRustLyricsReady
                    )
                }
            }
        }

        if cacheHit {
            syncLyricsFromRust()
        } else {
            self.isLyricsLoading = lyrics_core_lyrics_is_loading(coreHandle)
            self.lyricsStatus = LyricsStatusModel(rawValue: lyrics_core_lyrics_get_status(coreHandle)) ?? .loading
            if self.isLyricsLoading {
                self.lyrics = []
                NotificationCenter.default.post(name: Self.lyricsDidChangeNotification, object: self)
            }
        }
    }

    fileprivate func syncLyricsFromRust() {
        self.isLyricsLoading = lyrics_core_lyrics_is_loading(coreHandle)
        self.lyricsStatus = LyricsStatusModel(rawValue: lyrics_core_lyrics_get_status(coreHandle)) ?? .idle
        guard let jsonPtr = lyrics_core_lyrics_get_json(coreHandle) else { return }
        defer { lyrics_core_free_string(jsonPtr) }
        let jsonStr = String(cString: jsonPtr)
        if let data = jsonStr.data(using: .utf8),
           let decoded = try? JSONDecoder().decode([LyricLineModel].self, from: data) {
            self.lyrics = decoded
        } else {
            self.lyrics = []
        }

        // Automatic YouTube CC fallback when LRCLIB had no lyrics or skipped a non-music video (also covers JS-OFF browsers!)
        if !self.isLyricsLoading,
           self.lyrics.isEmpty,
           (self.lyricsStatus == .notFound || self.lyricsStatus == .skippedNonMusic),
           Self.isYouTubeCaptionsEnabled,
           let track = self.currentTrack,
           let vid = track.youtubeVideoID, !vid.isEmpty,
           self.attemptedYouTubeCCForVideoID != vid {
            fetchYouTubeCaptionsDirectly(for: track, videoID: vid, allowMusicFallback: false)
            return
        }

        NotificationCenter.default.post(name: Self.lyricsDidChangeNotification, object: self)
    }

    // MARK: - Artwork Loading via Rust Transport + CGImageSource Compact Decode

    private func loadArtwork(for track: TrackModel, force: Bool, bypassCache: Bool = false) {
        let trackArtKey = ArtworkCache.cacheKey(for: track)

        if !bypassCache, let cached = ArtworkCache.shared.findImage(for: track) {
            if self.artworkImage !== cached {
                self.artworkImage = cached
                self.artworkRevision += 1
                NotificationCenter.default.post(name: Self.artworkDidChangeNotification, object: self)
            }
            return
        }

        if !force && inFlightArtworkKey == trackArtKey && artworkTask != nil {
            return
        }

        artworkGeneration += 1
        let myGen = artworkGeneration
        inFlightArtworkKey = trackArtKey
        artworkTask?.cancel()

        let maxDim: CGFloat = AppPerformance.isUltraLightMode ? 260 : 320
        let retryDelays = self.retryIntervals

        artworkTask = Task { [weak self] in
            guard let self = self else { return }
            defer {
                if self.artworkGeneration == myGen {
                    self.inFlightArtworkKey = nil
                }
            }

            let maxAttempts = retryDelays.count + 1
            for attempt in 0..<maxAttempts {
                if Task.isCancelled { return }

                let fetched: (data: Data, authoritative: Bool)? = await Task.detached(priority: .userInitiated) {
                    if let embedded = track.artworkData, embedded.count > 64 {
                        return (embedded, true)
                    }

                    // Helper to fetch album- & duration-scored catalog cover art via Rust iTunes Search
                    func fetchITunesCatalogArt() -> Data? {
                        guard !track.name.isEmpty else { return nil }
                        let buf = track.name.withCString { tPtr in
                            track.artist.withCString { aPtr in
                                track.album.withCString { alPtr in
                                    lyrics_core_fetch_itunes_artwork(tPtr, aPtr, alPtr, track.duration)
                                }
                            }
                        }
                        if let ptr = buf.data, buf.len > 0 {
                            let data = Data(bytes: ptr, count: buf.len)
                            lyrics_core_free_bytes(buf)
                            return data
                        }
                        return nil
                    }

                    if track.sourceID == "com.apple.Music" {
                        let result = MusicIPCBridge.fetchAppleMusicArtworkData(
                            expectedID: track.id,
                            expectedName: track.name
                        )
                        // Local library files & downloaded artwork are 100% authentic and work offline
                        if result.isReliableLocalArtwork, let localData = result.data {
                            return (localData, true)
                        }
                        // Apple Music Streaming (`URL track` + `downloaded = false`):
                        // Music.app AppleScript frequently serves stale artwork from a previous track!
                        // Prefer Apple's iTunes Catalog API (matched on track + artist + album + duration) first.
                        if let catalogData = fetchITunesCatalogArt() {
                            return (catalogData, true)
                        }
                        // Offline / uncataloged fallback only
                        if let fallbackData = result.data {
                            return (fallbackData, false)
                        }
                        return nil
                    }

                    if let rawURL = track.artworkURL, !rawURL.isEmpty {
                        let sanitizedPtr = rawURL.withCString { lyrics_core_sanitize_artwork_url($0) }
                        if let sPtr = sanitizedPtr {
                            let urlStr = String(cString: sPtr)
                            lyrics_core_free_string(sPtr)
                            let buf = urlStr.withCString { lyrics_core_download_bytes($0, 8) }
                            if let ptr = buf.data, buf.len > 0 {
                                let data = Data(bytes: ptr, count: buf.len)
                                lyrics_core_free_bytes(buf)
                                return (data, true)
                            }
                        }
                    }

                    if let catalogData = fetchITunesCatalogArt() {
                        return (catalogData, false)
                    }
                    return nil
                }.value

                guard !Task.isCancelled, self.artworkGeneration == myGen else { return }
                guard let cur = self.currentTrack,
                      cur.name == track.name,
                      cur.artist == track.artist,
                      cur.sourceID == track.sourceID,
                      (!track.id.hasPrefix("yt:") || cur.id == track.id) else {
                    return
                }

                if let fetched,
                   let loadedImage = ColorExtractor.decodeCompactImage(from: fetched.data, maxDimension: maxDim) {
                    ArtworkCache.shared.storeImage(loadedImage, for: track)
                    self.artworkImage = loadedImage
                    self.artworkIsAuthoritative = fetched.authoritative
                    self.artworkRevision += 1
                    NotificationCenter.default.post(name: Self.artworkDidChangeNotification, object: self)
                    return
                }

                if attempt < retryDelays.count {
                    try? await Task.sleep(nanoseconds: retryDelays[attempt])
                }
            }
        }
    }

    // MARK: - 60 FPS Menu Bar Stepper & HUD Active Index

    public func stepMenuBarFrame(deltaTime: Double, isUltraLight: Bool) -> MenuBarStepResult {
        let nowMono = ProcessInfo.processInfo.systemUptime
        let nowUnix = Date().timeIntervalSince1970
        let frame = lyrics_core_menubar_step(coreHandle, deltaTime, nowMono, nowUnix, isUltraLight)
        var lineText = ""
        if let ptr = frame.text_ptr {
            lineText = String(cString: ptr)
            lyrics_core_free_string(ptr)
        }
        return MenuBarStepResult(
            hasTrack: frame.has_track,
            text: lineText,
            lineId: frame.line_id,
            progress: frame.progress,
            isIntro: frame.is_intro,
            isUnsynced: frame.is_unsynced,
            isInterlude: frame.is_interlude,
            peekedAhead: frame.peeked_ahead,
            activeWordIndex: Int(frame.active_word_index),
            activeWordProgress: frame.active_word_progress,
            activeWordBeforeStart: frame.active_word_before_start,
            activeWordAfterEnd: frame.active_word_after_end,
            lineChanged: frame.line_changed,
            transitionProgress: frame.transition_progress,
            animatedOrbAlpha: frame.animated_orb_alpha,
            artScale: frame.art_scale,
            artOpacity: frame.art_opacity,
            needsActiveFrames: frame.needs_active_frames,
            isSparklingCandidate: frame.is_sparkling_candidate,
            sparkleCycleTime: frame.sparkle_cycle_time
        )
    }

    public func resolveHUDActiveIndex() -> (index: Int, isUnsynced: Bool) {
        var unsynced = false
        let idx = lyrics_core_playback_hud_active_index(
            coreHandle,
            ProcessInfo.processInfo.systemUptime,
            &unsynced
        )
        return (Int(idx), unsynced)
    }

    // MARK: - Audio & Haptics Bridge (Zero Per-Frame Heap Allocations)

    public func updateWaveformBandCount(_ count: Int) {
        let clamped = min(128, max(0, count))
        guard clamped != lastSubmittedBandCount else { return }
        lastSubmittedBandCount = clamped
        lyrics_core_audio_update_band_count(audioHandle, Int32(clamped))
    }

    public func tickWaveformBars(
        deltaTime: Double,
        isTapRunning: Bool,
        barCount: Int,
        outHeights: inout [CGFloat]
    ) {
        let count = min(128, max(0, barCount))
        guard count > 0 else {
            outHeights.removeAll(keepingCapacity: true)
            return
        }
        if waveformFloatScratch.count < count {
            waveformFloatScratch = Array(repeating: 2.5, count: count)
        }
        let n = waveformFloatScratch.withUnsafeMutableBufferPointer { ptr in
            lyrics_core_audio_tick_bars(
                audioHandle,
                deltaTime,
                Date().timeIntervalSince1970,
                isPlaying,
                isTapRunning,
                count,
                ptr.baseAddress,
                count
            )
        }
        if outHeights.count != n {
            outHeights = Array(repeating: 2.5, count: n)
        }
        for i in 0..<n {
            outHeights[i] = CGFloat(waveformFloatScratch[i])
        }
    }

    public func setHapticActuatorType(_ type: Int32) {
        lyrics_core_haptics_set_actuator_type(hapticsHandle, type)
    }

    public func testHapticActuatorType(_ type: Int32) {
        lyrics_core_haptics_test_type(hapticsHandle, type)
    }

    // MARK: - Remote Config & OTA Updater via Rust

    public func checkForUpdates(manual: Bool) {
        switch updateState {
        case .downloading, .installing:
            return
        default:
            break
        }
        self.isManualUpdateCheck = manual
        self.updateState = .checking
        NotificationCenter.default.post(name: Self.updateStateDidChangeNotification, object: self)

        currentVersion.withCString { verPtr in
            lyrics_core_check_updates_async(
                verPtr,
                Int32(currentBuild),
                0,
                onRustUpdateChecked
            )
        }
    }

    fileprivate func handleDownloadProgress(_ progress: Double, transferID: UInt) {
        guard transferID == downloadTransferID else { return }
        if case .downloading = updateState {
            updateState = .downloading(progress: progress)
            NotificationCenter.default.post(name: Self.updateStateDidChangeNotification, object: self)
        }
    }

    fileprivate func handleDownloadComplete(success: Bool, error errStr: String, transferID: UInt) {
        guard transferID == downloadTransferID else { return }
        if success {
            installDownloadedUpdate()
        } else if errStr == "Cancelled" {
            updateState = .idle
            showUpdateModal = false
        } else {
            updateState = .failed(error: errStr.isEmpty ? "Download failed" : errStr)
        }
        NotificationCenter.default.post(name: Self.updateStateDidChangeNotification, object: self)
    }

    fileprivate func handleUpdateCheckJSON(_ json: String) {
        guard let data = json.data(using: .utf8),
              let outcome = try? JSONDecoder().decode(RustUpdateCheckOutcome.self, from: data) else {
            self.updateState = .idle
            NotificationCenter.default.post(name: Self.updateStateDidChangeNotification, object: self)
            return
        }

        if let ep = outcome.endpoints {
            let ud = UserDefaults.standard
            ud.set(ep.lrclibSearch, forKey: "config_lrclib_search")
            ud.set(ep.lrclibGet, forKey: "config_lrclib_get")
            ud.set(ep.lyricsOvh, forKey: "config_lyrics_ovh")
            syncSavedEndpoints()
        }

        if outcome.updateAvailable, !outcome.downloadUrl.isEmpty {
            self.updateState = .updateAvailable(
                version: outcome.version,
                releaseNotes: outcome.releaseNotes,
                downloadUrl: outcome.downloadUrl
            )
            self.showUpdateModal = true
            NotificationCenter.default.post(name: Self.updateStateDidChangeNotification, object: self)
            return
        }

        if let errMsg = outcome.error, !errMsg.isEmpty {
            self.updateState = .idle
            NotificationCenter.default.post(name: Self.updateStateDidChangeNotification, object: self)
            if isManualUpdateCheck {
                isManualUpdateCheck = false
                showUpdateErrorAlert(errMsg)
            }
            return
        }

        self.updateState = .upToDate
        NotificationCenter.default.post(name: Self.updateStateDidChangeNotification, object: self)
        if isManualUpdateCheck {
            isManualUpdateCheck = false
            showUpToDateAlert()
        }
    }

    public func startDownloadAndInstall() {
        guard case .updateAvailable(_, _, let dlUrl) = updateState else { return }
        downloadTransferID &+= 1
        let tid = downloadTransferID
        let destURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("LyricsMenuBarUpdate-\(UUID().uuidString).dmg")
        self.activeDmgPath = destURL.path
        self.updateState = .downloading(progress: 0.0)
        NotificationCenter.default.post(name: Self.updateStateDidChangeNotification, object: self)

        dlUrl.withCString { urlPtr in
            destURL.path.withCString { destPtr in
                lyrics_core_download_dmg_async(
                    coreHandle,
                    urlPtr,
                    destPtr,
                    tid,
                    onRustDownloadProgress,
                    onRustDownloadComplete
                )
            }
        }
    }

    public func dismissUpdateModal() {
        if case .downloading = updateState {
            cancelUpdateDownload()
            return
        }
        if case .failed = updateState {
            updateState = .idle
        }
        showUpdateModal = false
        NotificationCenter.default.post(name: Self.updateStateDidChangeNotification, object: self)
    }

    public func cancelUpdateDownload() {
        downloadTransferID &+= 1
        lyrics_core_cancel_download(coreHandle)
        self.updateState = .idle
        self.showUpdateModal = false
        NotificationCenter.default.post(name: Self.updateStateDidChangeNotification, object: self)
    }

    private func installDownloadedUpdate() {
        self.updateState = .installing
        NotificationCenter.default.post(name: Self.updateStateDidChangeNotification, object: self)

        let currentAppPath = Bundle.main.bundlePath
        let targetAppPath = currentAppPath.hasPrefix("/Applications")
            ? currentAppPath
            : "/Applications/Lyrics Menu Bar.app"
        let dmgPath = self.activeDmgPath
        let pid = ProcessInfo.processInfo.processIdentifier

        Task.detached(priority: .userInitiated) {
            let tmpDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("LyricsMenuBarUpdate-\(UUID().uuidString)").path
            let scriptPath = "\(tmpDir)/update.sh"
            let mountPoint = "\(tmpDir)/mount"

            // Zero string interpolation of paths into bash source: all paths passed strictly via positional args "$1".."$5"
            let scriptContent = """
            #!/bin/bash
            set -e
            PID="$1"
            DMG_PATH="$2"
            MOUNT_POINT="$3"
            TMP_DIR="$4"
            TARGET_APP="$5"

            for _ in $(seq 1 25); do
                kill -0 "$PID" 2>/dev/null || break
                sleep 0.2
            done

            STAGING_APP="${TARGET_APP}.staging.$$"
            BACKUP_APP="${TARGET_APP}.backup.$$"
            mkdir -p "$MOUNT_POINT"
            cleanup() {
                hdiutil detach "$MOUNT_POINT" -force 2>/dev/null || true
                rm -rf "$TMP_DIR" "$DMG_PATH" "$STAGING_APP" 2>/dev/null || true
            }
            trap cleanup EXIT

            hdiutil attach "$DMG_PATH" -nobrowse -mountpoint "$MOUNT_POINT" -quiet
            APP_SRC=$(find "$MOUNT_POINT" -maxdepth 1 -name "*.app" | head -n 1)
            if [ -z "$APP_SRC" ] || [ ! -d "$APP_SRC" ]; then
                open -a "$TARGET_APP" 2>/dev/null || true
                exit 1
            fi

            if ! codesign --verify --deep --strict "$APP_SRC" >/dev/null 2>&1; then
                open -a "$TARGET_APP" 2>/dev/null || true
                exit 2
            fi

            rm -rf "$STAGING_APP" "$BACKUP_APP"
            ditto "$APP_SRC" "$STAGING_APP"
            xattr -cr "$STAGING_APP" 2>/dev/null || true

            if [ -d "$TARGET_APP" ]; then
                mv "$TARGET_APP" "$BACKUP_APP"
            fi
            if mv "$STAGING_APP" "$TARGET_APP"; then
                rm -rf "$BACKUP_APP" 2>/dev/null || true
                open -a "$TARGET_APP"
            else
                if [ -d "$BACKUP_APP" ]; then
                    mv "$BACKUP_APP" "$TARGET_APP" 2>/dev/null || true
                fi
                open -a "$TARGET_APP" 2>/dev/null || true
                exit 3
            fi
            """

            do {
                try FileManager.default.createDirectory(atPath: tmpDir, withIntermediateDirectories: true)
                try scriptContent.write(toFile: scriptPath, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptPath)

                let launcher = Process()
                launcher.executableURL = URL(fileURLWithPath: "/usr/bin/nohup")
                launcher.arguments = ["/bin/bash", scriptPath, String(pid), dmgPath, mountPoint, tmpDir, targetAppPath]
                launcher.standardInput = FileHandle.nullDevice
                launcher.standardOutput = FileHandle.nullDevice
                launcher.standardError = FileHandle.nullDevice
                try launcher.run()

                await MainActor.run {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        NSApp.terminate(nil)
                    }
                }
            } catch {
                await MainActor.run {
                    LyricsCoreEngine.shared.updateState = .failed(error: "Installation launcher error: \(error.localizedDescription)")
                    NotificationCenter.default.post(name: LyricsCoreEngine.updateStateDidChangeNotification, object: LyricsCoreEngine.shared)
                }
            }
        }
    }

    private func showUpdateErrorAlert(_ message: String) {
        SettingsMenuController.beginModalPresentation()
        defer { SettingsMenuController.endModalPresentation() }
        let alert = NSAlert()
        alert.messageText = "Update Check Failed"
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    private func showUpToDateAlert() {
        SettingsMenuController.beginModalPresentation()
        defer { SettingsMenuController.endModalPresentation() }
        let alert = NSAlert()
        alert.messageText = "Lyrics Menu Bar is Up to Date"
        alert.informativeText = "You are running the latest version (v\(currentVersion))."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}
