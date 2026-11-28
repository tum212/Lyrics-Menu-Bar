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
    /// Native macOS 26 Liquid Glass (.regular) + Glasswork smoky tint & dual-angle specular rim
    case regular = "regular"
    /// Native macOS 26 Liquid Glass (.clear) + Glasswork clear optics & contrast-safe scrim
    case clear = "clear"

    public static var current: GlassStylePreset {
        let raw = UserDefaults.standard.string(forKey: AppSettingKey.glassStyle) ?? "regular"
        return GlassStylePreset(rawValue: raw) ?? .regular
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
        activeProfile == .macOS26LiquidGlass ? 14.0 : 10.0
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

    /// Glasswork smoky dark tint base: rgb(30, 30, 34) (#1e1e22)
    public static func smokyGlassTint(alpha: CGFloat, albumAccent: NSColor? = nil) -> NSColor {
        let baseR: CGFloat = 30.0 / 255.0
        let baseG: CGFloat = 30.0 / 255.0
        let baseB: CGFloat = 34.0 / 255.0
        guard let accent = albumAccent?.usingColorSpace(.sRGB) else {
            return NSColor(srgbRed: baseR, green: baseG, blue: baseB, alpha: alpha)
        }
        // Subtle 10% ambient album-color blend — preserves 4.5:1+ WCAG legibility
        let mix: CGFloat = 0.10
        let r = baseR * (1.0 - mix) + accent.redComponent * mix
        let g = baseG * (1.0 - mix) + accent.greenComponent * mix
        let b = baseB * (1.0 - mix) + accent.blueComponent * mix
        return NSColor(srgbRed: r, green: g, blue: b, alpha: alpha)
    }
}

public enum AppPerformance {
    /// Hardware & OS-aware default: Auto-ON for Intel Macs (x86_64), macOS 13, or Low Power Mode
    public static var defaultUltraLightMode: Bool {
        #if arch(x86_64)
        return true
        #else
        if #available(macOS 14.2, *) {
            return ProcessInfo.processInfo.isLowPowerModeEnabled
        }
        return true
        #endif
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

    // Lyrics & Focus
    public static let lyricsFocusMode = "lyricsFocusMode"
    public static let lyricsMaxWidth = "lyricsMaxWidth"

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
            AppSettingKey.glassStyle: GlassStylePreset.regular.rawValue,
            AppSettingKey.lyricsFocusMode: true,
            AppSettingKey.lyricsMaxWidth: 200,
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

        // One-time auto-tuning for Intel / macOS 13 machines upgrading from older builds
        if defaultUltraLight && !UserDefaults.standard.bool(forKey: "ultraLightAutoTuned_b56") {
            UserDefaults.standard.set(true, forKey: AppSettingKey.ultraLightMode)
            UserDefaults.standard.set(false, forKey: AppSettingKey.specularEdgeEnabled)
            if !supportsTap {
                UserDefaults.standard.set(0, forKey: AppSettingKey.waveformBars)
            }
            UserDefaults.standard.set(true, forKey: "ultraLightAutoTuned_b56")
        }
    }
}
