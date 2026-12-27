import AppKit
import Foundation

public enum AppCapabilities {
    /// True on macOS 14.2+ where CoreAudio Process Tap (CATapDescription) is available
    public static var supportsAudioTap: Bool {
        if #available(macOS 14.2, *) {
            return true
        }
        return false
    }

    /// True on macOS 26.0+ (Tahoe) where native AppKit NSGlassEffectView Liquid Glass is available
    public static var supportsLiquidGlass: Bool {
        if #available(macOS 26.0, *) {
            return true
        }
        return false
    }
}

public enum GlassStylePreset: String, Sendable {
    /// Native macOS 26 Control Center Crystal-Clear Liquid Glass (.clear, untinted)
    case clear = "clear"
    /// Native macOS 26 Regular Frosted Liquid Glass (.regular, untinted)
    case regular = "regular"

    public static var current: GlassStylePreset {
        let raw = UserDefaults.standard.string(forKey: AppSettingKey.glassStyle) ?? "clear"
        return GlassStylePreset(rawValue: raw) ?? .clear
    }
}

/// Adjustable Glass Frost / Opacity (0% = Crystal Clear Control Center, 100% = Deep Frosted Matte).
/// Works live on macOS 26+ Liquid Glass AND macOS 13–15 / Lightweight Mode without any view teardown.
public enum GlassFrostSetting {
    public static let presets: [(percent: Int, label: String)] = [
        (0, "Crystal Clear (0%)"),
        (25, "Subtle Frost (25%)"),
        (50, "Balanced Frost (50%)"),
        (75, "Frosted (75%)"),
        (90, "Heavy Frost (90%)")
    ]

    public static var defaultPercent: Int {
        AppCapabilities.supportsLiquidGlass ? 0 : 25
    }

    public static var currentPercent: Int {
        let ud = UserDefaults.standard
        guard ud.object(forKey: AppSettingKey.glassFrostLevel) != nil else {
            return defaultPercent
        }
        return min(100, max(0, ud.integer(forKey: AppSettingKey.glassFrostLevel)))
    }

    public static var currentFraction: CGFloat {
        CGFloat(currentPercent) / 100.0
    }
}

/// Concentric, OS-symmetric corner geometry matching macOS Control Center on each OS generation.
/// - macOS 26+ (Tahoe Liquid Glass): 26pt outer squircle, 14pt concentric art, 18pt modal card.
/// - macOS 13–15 (Ventura / Sonoma / Sequoia): 18pt Control Center outer radius, 10pt art, 12pt modal card.
public enum HUDDesignTokens {
    public enum StyleProfile: Sendable {
        case macOS26LiquidGlass
        case macOS13To15ControlCenter
    }

    /// Optional test override used only by offline QA snapshot probes
    nonisolated(unsafe) public static var testingProfileOverride: StyleProfile? = nil

    public static var activeProfile: StyleProfile {
        if let override = testingProfileOverride { return override }
        return AppCapabilities.supportsLiquidGlass ? .macOS26LiquidGlass : .macOS13To15ControlCenter
    }

    public static var isLiquidGlassActive: Bool {
        activeProfile == .macOS26LiquidGlass && AppCapabilities.supportsLiquidGlass && !AppPerformance.isUltraLightMode
    }

    public static var panelCornerRadius: CGFloat {
        activeProfile == .macOS26LiquidGlass ? 26.0 : 18.0
    }

    public static var albumArtCornerRadius: CGFloat {
        // Exact concentric math: panelCornerRadius (26pt) - outerInset (14pt) = 12pt on macOS 26
        activeProfile == .macOS26LiquidGlass ? 12.0 : 9.0
    }

    public static var modalCardCornerRadius: CGFloat {
        activeProfile == .macOS26LiquidGlass ? 18.0 : 12.0
    }

    public static var modalInnerBoxCornerRadius: CGFloat {
        activeProfile == .macOS26LiquidGlass ? 12.0 : 8.0
    }

    public static var sourceBadgeCornerRadius: CGFloat {
        activeProfile == .macOS26LiquidGlass ? 6.0 : 5.0
    }

    /// Adaptive Glasswork glass tint (dark #1e1e22 in Dark Mode; clean white #F5F5F8 in Light Mode)
    public static func adaptiveGlassTint(alpha: CGFloat, isDark: Bool, albumAccent: NSColor? = nil) -> NSColor {
        let baseR: CGFloat = isDark ? (30.0 / 255.0) : (245.0 / 255.0)
        let baseG: CGFloat = isDark ? (30.0 / 255.0) : (245.0 / 255.0)
        let baseB: CGFloat = isDark ? (34.0 / 255.0) : (248.0 / 255.0)
        guard let accent = albumAccent?.usingColorSpace(.sRGB) else {
            return NSColor(srgbRed: baseR, green: baseG, blue: baseB, alpha: alpha)
        }
        let mix: CGFloat = isDark ? 0.08 : 0.05
        let r = baseR * (1.0 - mix) + accent.redComponent * mix
        let g = baseG * (1.0 - mix) + accent.greenComponent * mix
        let b = baseB * (1.0 - mix) + accent.blueComponent * mix
        return NSColor(srgbRed: r, green: g, blue: b, alpha: alpha)
    }

    /// Primary adaptive ink color (luminous white in Dark Mode, crisp charcoal in Light Mode)
    public static func primaryInk(isDark: Bool, alpha: CGFloat = 1.0) -> NSColor {
        isDark
            ? NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: alpha)
            : NSColor(srgbRed: 0.07, green: 0.07, blue: 0.09, alpha: alpha)
    }

    /// Secondary adaptive ink color
    public static func secondaryInk(isDark: Bool, alpha: CGFloat = 0.68) -> NSColor {
        isDark
            ? NSColor(srgbRed: 0.94, green: 0.94, blue: 0.98, alpha: alpha)
            : NSColor(srgbRed: 0.16, green: 0.16, blue: 0.20, alpha: alpha)
    }
}

extension NSView {
    /// Live dark/light mode state matching the window & system effectiveAppearance
    var isDarkAppearance: Bool {
        effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }
}

public enum AppPerformance {
    /// True strictly on legacy hardware or macOS 13 (never triggered by temporary Low Power Mode)
    public static var isLegacyHardwareOrOS: Bool {
        #if arch(x86_64)
        return true
        #else
        if #available(macOS 14.2, *) {
            return false
        }
        return true
        #endif
    }

    /// Hardware & OS-aware default: Auto-ON for Intel Macs (x86_64), macOS 13, or Low Power Mode
    public static var defaultUltraLightMode: Bool {
        if isLegacyHardwareOrOS { return true }
        return ProcessInfo.processInfo.isLowPowerModeEnabled
    }

    /// Live runtime Ultra-Light Mode flag (user toggleable in Settings; follows Low Power Mode dynamically when unset)
    public static var isUltraLightMode: Bool {
        if UserDefaults.standard.object(forKey: AppSettingKey.ultraLightMode) != nil {
            return UserDefaults.standard.bool(forKey: AppSettingKey.ultraLightMode)
        }
        return defaultUltraLightMode
    }
}

public enum AppSettingKey {
    // Performance & Glass Material
    public static let ultraLightMode = "ultraLightMode"
    public static let glassStyle = "glassStyle"
    public static let glassFrostLevel = "glassFrostLevel"

    // Lyrics & Focus
    public static let lyricsFocusMode = "lyricsFocusMode"
    public static let lyricsMaxWidth = "lyricsMaxWidth"
    public static let youtubeCaptionsEnabled = "youtubeCaptionsEnabled"

    // Visibility & UI
    public static let showLyrics = "showLyrics"
    public static let showAlbumArt = "showAlbumArt"
    public static let audioFeaturesEnabled = "audioFeaturesEnabled"
    public static let specularEdgeEnabled = "specularEdgeEnabled"

    // Music Source & Universal Streaming
    public static let musicSourceMode = "musicSourceMode"
    public static let universalNowPlayingEnabled = "universalNowPlayingEnabled"

    // Audio & Waveform
    public static let waveformBars = "waveformBars"
    public static let lastWaveformBars = "lastWaveformBars"

    // Haptics
    public static let hapticEnabled = "hapticEnabled"
    public static let hapticIntensity = "hapticIntensity"
    public static let hapticActuatorType = "hapticActuatorType"

    // System
    public static let launchAtLogin = "launchAtLogin"
}

public enum AppDefaults {
    public static let defaultLyricsWidths: [Int] = [100, 150, 200, 260]

    public static func register() {
        let supportsTap = AppCapabilities.supportsAudioTap
        let defaultUltraLight = AppPerformance.defaultUltraLightMode

        // Intentionally omit `ultraLightMode` from register(defaults:) so runtime Low Power Mode changes work dynamically
        UserDefaults.standard.register(defaults: [
            AppSettingKey.glassStyle: GlassStylePreset.clear.rawValue,
            AppSettingKey.glassFrostLevel: GlassFrostSetting.defaultPercent,
            AppSettingKey.lyricsFocusMode: true,
            AppSettingKey.lyricsMaxWidth: 200,
            AppSettingKey.youtubeCaptionsEnabled: true,
            AppSettingKey.showLyrics: true,
            AppSettingKey.showAlbumArt: true,
            AppSettingKey.audioFeaturesEnabled: supportsTap && !defaultUltraLight,
            AppSettingKey.specularEdgeEnabled: !defaultUltraLight,
            AppSettingKey.musicSourceMode: "Auto",
            AppSettingKey.universalNowPlayingEnabled: true,
            AppSettingKey.waveformBars: (defaultUltraLight || !supportsTap) ? 0 : 14,
            AppSettingKey.hapticEnabled: false,
            AppSettingKey.hapticIntensity: 0,
            AppSettingKey.hapticActuatorType: 0
        ])

        // Ensure unsupported macOS 14.2+ audio tap stays off on macOS 13
        if !supportsTap {
            UserDefaults.standard.set(false, forKey: AppSettingKey.audioFeaturesEnabled)
            UserDefaults.standard.set(0, forKey: AppSettingKey.hapticIntensity)
        }

        // One-time auto-tuning strictly for Intel / macOS 13 machines (NEVER permanently lock Apple Silicon on Low Power Mode!)
        if AppPerformance.isLegacyHardwareOrOS && !UserDefaults.standard.bool(forKey: "ultraLightAutoTuned_b56") {
            UserDefaults.standard.set(true, forKey: AppSettingKey.ultraLightMode)
            UserDefaults.standard.set(false, forKey: AppSettingKey.specularEdgeEnabled)
            if !supportsTap {
                UserDefaults.standard.set(0, forKey: AppSettingKey.waveformBars)
            }
            UserDefaults.standard.set(true, forKey: "ultraLightAutoTuned_b56")
        }

        // One-time v3.0 migration: upgrade v2.2 "regular" default to Control Center Crystal Clear on macOS 26+
        if AppCapabilities.supportsLiquidGlass && !UserDefaults.standard.bool(forKey: "glassStyleV3Migrated") {
            UserDefaults.standard.set(GlassStylePreset.clear.rawValue, forKey: AppSettingKey.glassStyle)
            UserDefaults.standard.set(true, forKey: "glassStyleV3Migrated")
        }
    }
}
