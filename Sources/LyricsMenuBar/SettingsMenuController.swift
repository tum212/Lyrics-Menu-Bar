import AppKit

// MARK: - Live Interactive Frost / Opacity Slider Inside NSMenu
@MainActor
private final class GlassFrostSliderMenuView: NSView {
    private let titleLabel = NSTextField(labelWithString: "Glass Frost / Opacity")
    private let valueLabel = NSTextField(labelWithString: "0%")
    private let slider: NSSlider
    var onValueChanged: ((Int) -> Void)?

    init(initialPercent: Int) {
        self.slider = NSSlider(value: Double(initialPercent), minValue: 0, maxValue: 100, target: nil, action: nil)
        super.init(frame: NSRect(x: 0, y: 0, width: 224, height: 48))

        titleLabel.frame = NSRect(x: 16, y: 27, width: 145, height: 15)
        titleLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        titleLabel.textColor = .secondaryLabelColor
        addSubview(titleLabel)

        valueLabel.frame = NSRect(x: 164, y: 27, width: 44, height: 15)
        valueLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        valueLabel.alignment = .right
        valueLabel.textColor = .labelColor
        valueLabel.stringValue = "\(initialPercent)%"
        addSubview(valueLabel)

        slider.frame = NSRect(x: 16, y: 6, width: 192, height: 18)
        slider.controlSize = .small
        slider.isContinuous = true
        slider.target = self
        slider.action = #selector(sliderChanged(_:))
        addSubview(slider)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    @objc private func sliderChanged(_ sender: NSSlider) {
        let val = min(100, max(0, Int(sender.doubleValue.rounded())))
        valueLabel.stringValue = "\(val)%"
        onValueChanged?(val)
    }
}

// MARK: - Clean Flat Native NSMenu (v3.0.2 — Apple HIG Minimal Hierarchy)

@MainActor
final class SettingsMenuController: NSObject {
    static let shared = SettingsMenuController()

    private static var modalPresentationDepth: Int = 0
    static var isPresentingModal: Bool { modalPresentationDepth > 0 }
    static let modalPresentationDidEndNotification = Notification.Name("ModalPresentationDidEnd")

    var isHUDPinned: Bool = false

    static func beginModalPresentation() {
        modalPresentationDepth += 1
    }

    static func endModalPresentation() {
        modalPresentationDepth = max(0, modalPresentationDepth - 1)
        if modalPresentationDepth == 0 {
            NotificationCenter.default.post(name: modalPresentationDidEndNotification, object: nil)
        }
    }

    private override init() {
        super.init()
    }

    private func makeMenu(title: String = "") -> NSMenu {
        let m = NSMenu(title: title)
        m.autoenablesItems = false
        m.appearance = NSApp.effectiveAppearance
        return m
    }

    private func sectionHeader(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    // MARK: - Right-Click Menu Bar Quick Menu

    func showQuickMenu(anchoredTo sender: NSView) {
        let eng = LyricsCoreEngine.shared
        let menu = makeMenu(title: "Lyrics Menu Bar")

        if let track = eng.currentTrack {
            let artistPart = track.artist.isEmpty ? "" : " — \(track.artist)"
            let rawHeader = "♫ \(track.name)\(artistPart)"
            let headerTitle = rawHeader.count > 44 ? String(rawHeader.prefix(42)) + "…" : rawHeader
            menu.addItem(sectionHeader(headerTitle))
        } else {
            menu.addItem(sectionHeader("No Music Playing"))
        }

        let playItem = NSMenuItem(title: eng.isPlaying ? "Pause" : "Play", action: #selector(quickPlayPause), keyEquivalent: "")
        playItem.target = self
        playItem.isEnabled = eng.currentTrack != nil
        menu.addItem(playItem)

        let nextItem = NSMenuItem(title: "Next Track", action: #selector(quickNextTrack), keyEquivalent: "")
        nextItem.target = self
        nextItem.isEnabled = eng.currentTrack != nil
        menu.addItem(nextItem)

        let prevItem = NSMenuItem(title: "Previous Track", action: #selector(quickPrevTrack), keyEquivalent: "")
        prevItem.target = self
        prevItem.isEnabled = eng.currentTrack != nil
        menu.addItem(prevItem)

        menu.addItem(.separator())

        let sourceItem = NSMenuItem(title: "Music Source", action: nil, keyEquivalent: "")
        sourceItem.submenu = buildMusicSourceSubmenu()
        menu.addItem(sourceItem)

        if let track = eng.currentTrack,
           let desc = MusicSourceRegistry.shared.canonicalDescriptor(forBundleID: track.sourceID),
           desc.category == .browser,
           eng.activeCapabilities.contains(.requiresBrowserJS) {
            let syncItem = NSMenuItem(title: "Enable Full Sync (\(desc.displayName))...", action: #selector(openBrowserSyncSetup), keyEquivalent: "")
            syncItem.target = self
            menu.addItem(syncItem)
        }

        let pinItem = NSMenuItem(title: "Pin HUD Always on Top", action: #selector(togglePinHUD), keyEquivalent: "")
        pinItem.target = self
        pinItem.state = isHUDPinned ? .on : .off
        menu.addItem(pinItem)

        let settingsRoot = NSMenuItem(title: "Settings", action: nil, keyEquivalent: "")
        let settingsSub = makeMenu(title: "Settings")
        populateSettingsMenu(into: settingsSub, includeQuit: false)
        settingsRoot.submenu = settingsSub
        menu.addItem(settingsRoot)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit Lyrics Menu Bar", action: #selector(quit), keyEquivalent: "")
        quitItem.target = self
        menu.addItem(quitItem)

        let y = sender.isFlipped ? sender.bounds.maxY + 4 : sender.bounds.minY - 4
        let pt = NSPoint(x: sender.bounds.minX, y: y)
        Self.beginModalPresentation()
        defer { Self.endModalPresentation() }
        menu.popUp(positioning: nil, at: pt, in: sender)
    }

    // MARK: - HUD Settings Menu (...)

    func showMenu(anchoredTo sender: NSView) {
        let menu = makeMenu()
        populateSettingsMenu(into: menu, includeQuit: true)

        let pt = NSPoint(x: sender.bounds.minX, y: sender.bounds.minY - 5)
        Self.beginModalPresentation()
        defer { Self.endModalPresentation() }
        menu.popUp(positioning: nil, at: pt, in: sender)
    }

    private func buildMusicSourceSubmenu() -> NSMenu {
        let sourceSelection = MusicIPCBridge.shared.sourceSelection
        let universalEnabled = MusicIPCBridge.shared.universalNowPlayingEnabled
        let sourceMenu = makeMenu(title: "Music Source")

        let activeLabel = LyricsCoreEngine.shared.currentTrack?.sourceDisplayName
        let autoTitle = activeLabel.map { "Auto (\($0))" } ?? "Auto (Detect Any Player)"
        let autoItem = NSMenuItem(title: autoTitle, action: #selector(setMusicSource(_:)), keyEquivalent: "")
        autoItem.target = self
        autoItem.representedObject = "Auto"
        autoItem.state = (sourceSelection == .auto) ? .on : .off
        sourceMenu.addItem(autoItem)

        let universalItem = NSMenuItem(title: "Detect Web & Streaming Apps", action: #selector(toggleUniversalNowPlaying), keyEquivalent: "")
        universalItem.target = self
        universalItem.state = universalEnabled ? .on : .off
        sourceMenu.addItem(universalItem)

        let registry = MusicSourceRegistry.shared
        let installed = registry.installedPlayers()
        let appPlayers = installed.filter { $0.category != .browser }
        let browsers = installed.filter { $0.category == .browser }

        if !appPlayers.isEmpty {
            sourceMenu.addItem(.separator())
            for desc in appPlayers {
                let running = registry.isRunning(desc)
                let title = running ? "\(desc.displayName)  ●" : desc.displayName
                let item = NSMenuItem(title: title, action: #selector(setMusicSource(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = desc.id
                item.state = (sourceSelection == .specific(bundleID: desc.id)) ? .on : .off
                sourceMenu.addItem(item)
            }
        }

        if !browsers.isEmpty {
            sourceMenu.addItem(.separator())
            for desc in browsers {
                let running = registry.isRunning(desc)
                let title = running ? "\(desc.displayName)  ●" : desc.displayName
                let item = NSMenuItem(title: title, action: #selector(setMusicSource(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = desc.id
                item.state = (sourceSelection == .specific(bundleID: desc.id)) ? .on : .off
                sourceMenu.addItem(item)
            }
            sourceMenu.addItem(.separator())
            let setupItem = NSMenuItem(title: "Browser Full-Sync Guide...", action: #selector(openBrowserSyncSetup), keyEquivalent: "")
            setupItem.target = self
            sourceMenu.addItem(setupItem)
        }

        return sourceMenu
    }

    private func populateSettingsMenu(into menu: NSMenu, includeQuit: Bool) {
        let ud = UserDefaults.standard
        let showLyrics = ud.object(forKey: AppSettingKey.showLyrics) == nil ? true : ud.bool(forKey: AppSettingKey.showLyrics)
        let showAlbumArt = ud.object(forKey: AppSettingKey.showAlbumArt) == nil ? true : ud.bool(forKey: AppSettingKey.showAlbumArt)
        let lyricsFocusMode = ud.object(forKey: AppSettingKey.lyricsFocusMode) == nil ? true : ud.bool(forKey: AppSettingKey.lyricsFocusMode)
        let youtubeCaptions = ud.object(forKey: AppSettingKey.youtubeCaptionsEnabled) == nil ? true : ud.bool(forKey: AppSettingKey.youtubeCaptionsEnabled)
        let lyricsMaxWidth = ud.object(forKey: AppSettingKey.lyricsMaxWidth) == nil ? 200 : ud.integer(forKey: AppSettingKey.lyricsMaxWidth)
        let isUltraLight = AppPerformance.isUltraLightMode
        let hapticIntensity = ud.integer(forKey: AppSettingKey.hapticIntensity)
        let hapticActuatorType = ud.integer(forKey: AppSettingKey.hapticActuatorType)
        let waveformBars = ud.object(forKey: AppSettingKey.waveformBars) == nil
            ? ((AppPerformance.defaultUltraLightMode || !AppCapabilities.supportsAudioTap) ? 0 : 14)
            : ud.integer(forKey: AppSettingKey.waveformBars)

        // ── 1. Music Source (Top-Level, Flat!) ─────────────────────────────
        let sourceItem = NSMenuItem(title: "Music Source", action: nil, keyEquivalent: "")
        sourceItem.submenu = buildMusicSourceSubmenu()
        menu.addItem(sourceItem)

        let pinItem = NSMenuItem(title: "Pin HUD Always on Top", action: #selector(togglePinHUD), keyEquivalent: "")
        pinItem.target = self
        pinItem.state = isHUDPinned ? .on : .off
        menu.addItem(pinItem)

        menu.addItem(.separator())

        // ── 2. Display (Menu Bar + Lyrics + Width + Sync Offset) ───────────
        let displayItem = NSMenuItem(title: "Display & Lyrics", action: nil, keyEquivalent: "")
        let displayMenu = makeMenu(title: "Display & Lyrics")

        let lyricsItem = NSMenuItem(title: "Lyrics in Menu Bar", action: #selector(toggleLyrics), keyEquivalent: "")
        lyricsItem.target = self
        lyricsItem.state = showLyrics ? .on : .off
        displayMenu.addItem(lyricsItem)

        let albumItem = NSMenuItem(title: "Album Cover in Menu Bar", action: #selector(toggleAlbum), keyEquivalent: "")
        albumItem.target = self
        albumItem.state = showAlbumArt ? .on : .off
        displayMenu.addItem(albumItem)

        let focusItem = NSMenuItem(title: "Lyrics Focus Blur", action: #selector(toggleFocusMode), keyEquivalent: "")
        focusItem.target = self
        focusItem.state = lyricsFocusMode ? .on : .off
        displayMenu.addItem(focusItem)

        let ytCCItem = NSMenuItem(title: "YouTube Video Captions (CC)", action: #selector(toggleYouTubeCaptions), keyEquivalent: "")
        ytCCItem.target = self
        ytCCItem.state = youtubeCaptions ? .on : .off
        displayMenu.addItem(ytCCItem)

        displayMenu.addItem(.separator())
        displayMenu.addItem(sectionHeader("Menu Bar Lyrics Width"))
        var widths = [100, 150, 200, 260, 320]
        if lyricsMaxWidth > 0 && !widths.contains(lyricsMaxWidth) {
            widths.append(lyricsMaxWidth)
            widths.sort()
        }
        for w in widths {
            let item = NSMenuItem(title: "\(w) px", action: #selector(setWidth(_:)), keyEquivalent: "")
            item.target = self
            item.tag = w
            item.state = (lyricsMaxWidth == w) ? .on : .off
            displayMenu.addItem(item)
        }
        let wCustomItem = NSMenuItem(title: "Custom Width...", action: #selector(promptCustomWidth), keyEquivalent: "")
        wCustomItem.target = self
        displayMenu.addItem(wCustomItem)

        displayMenu.addItem(.separator())
        let offset = LyricsCoreEngine.shared.lyricsOffset
        let offsetHeader = abs(offset) >= 0.05
            ? String(format: "Lyrics Sync Offset (%@%.1fs)", offset > 0 ? "+" : "", offset)
            : "Lyrics Sync Offset (0.0s)"
        displayMenu.addItem(sectionHeader(offsetHeader))
        for (title, tenths) in [("Earlier −0.5s", -5), ("Reset (0.0s)", 0), ("Later +0.5s", 5)] {
            let item = NSMenuItem(title: title, action: #selector(adjustOffsetMenu(_:)), keyEquivalent: "")
            item.target = self
            item.tag = tenths
            displayMenu.addItem(item)
        }

        displayItem.submenu = displayMenu
        menu.addItem(displayItem)

        // ── 3. Glass & Performance (Direct Frost Slider + Mode Toggles) ────
        let currentFrost = GlassFrostSetting.currentPercent
        let glassItem = NSMenuItem(title: "Glass & Style", action: nil, keyEquivalent: "")
        let glassMenu = makeMenu(title: "Glass & Style")

        // Live Interactive Frost Slider right at the top (1 click to reach!)
        let sliderItem = NSMenuItem()
        let sliderView = GlassFrostSliderMenuView(initialPercent: currentFrost)
        sliderItem.view = sliderView
        glassMenu.addItem(sliderItem)

        var presetItems: [NSMenuItem] = []
        for preset in GlassFrostSetting.presets {
            let item = NSMenuItem(title: preset.label, action: #selector(setGlassFrost(_:)), keyEquivalent: "")
            item.target = self
            item.tag = preset.percent
            item.state = (currentFrost == preset.percent) ? .on : .off
            glassMenu.addItem(item)
            presetItems.append(item)
        }

        sliderView.onValueChanged = { val in
            UserDefaults.standard.set(val, forKey: AppSettingKey.glassFrostLevel)
            for item in presetItems {
                item.state = (item.tag == val) ? .on : .off
            }
            NotificationCenter.default.post(name: Notification.Name("GlassFrostChanged"), object: nil)
        }

        if AppCapabilities.supportsLiquidGlass {
            glassMenu.addItem(.separator())
            let currentStyle = GlassStylePreset.current
            let clearStyleItem = NSMenuItem(title: "Liquid Glass: Crystal Clear", action: #selector(setGlassStyle(_:)), keyEquivalent: "")
            clearStyleItem.target = self
            clearStyleItem.representedObject = GlassStylePreset.clear.rawValue
            clearStyleItem.isEnabled = !isUltraLight
            clearStyleItem.state = (!isUltraLight && currentStyle == .clear) ? .on : .off
            glassMenu.addItem(clearStyleItem)

            let regStyleItem = NSMenuItem(title: "Liquid Glass: Regular Frosted", action: #selector(setGlassStyle(_:)), keyEquivalent: "")
            regStyleItem.target = self
            regStyleItem.representedObject = GlassStylePreset.regular.rawValue
            regStyleItem.isEnabled = !isUltraLight
            regStyleItem.state = (!isUltraLight && currentStyle == .regular) ? .on : .off
            glassMenu.addItem(regStyleItem)
        }

        glassMenu.addItem(.separator())
        let ultraLightItem = NSMenuItem(title: "Lightweight Mode (Low CPU / 60 FPS)", action: #selector(toggleUltraLightMode), keyEquivalent: "")
        ultraLightItem.target = self
        ultraLightItem.state = isUltraLight ? .on : .off
        glassMenu.addItem(ultraLightItem)

        glassItem.submenu = glassMenu
        menu.addItem(glassItem)

        // ── 4. Audio & Haptics (Unified — Zero Redundant Tap Toggle!) ──────
        if !AppCapabilities.supportsAudioTap {
            let unsupported = NSMenuItem(title: "Visualizer & Haptics (macOS 14.2+)", action: nil, keyEquivalent: "")
            unsupported.isEnabled = false
            menu.addItem(unsupported)
        } else {
            let audioItem = NSMenuItem(title: "Visualizer & Haptics", action: nil, keyEquivalent: "")
            let audioMenu = makeMenu(title: "Visualizer & Haptics")

            audioMenu.addItem(sectionHeader("Menu Bar Waveform"))
            var wModes = [0, 8, 14, 24, 32]
            if !wModes.contains(waveformBars) {
                wModes.append(waveformBars)
                wModes.sort()
            }
            for bars in wModes {
                let title = bars == 0 ? "Off" : "\(bars) Bars"
                let item = NSMenuItem(title: title, action: #selector(setWaveform(_:)), keyEquivalent: "")
                item.target = self
                item.tag = bars
                item.state = (waveformBars == bars) ? .on : .off
                audioMenu.addItem(item)
            }
            let waveCustomItem = NSMenuItem(title: "Custom Bars...", action: #selector(promptCustomWaveform), keyEquivalent: "")
            waveCustomItem.target = self
            audioMenu.addItem(waveCustomItem)

            audioMenu.addItem(.separator())
            audioMenu.addItem(sectionHeader("Trackpad Beat Haptics"))
            for (i, mode) in ["Off", "Light", "Medium", "Firm"].enumerated() {
                let item = NSMenuItem(title: mode, action: #selector(setHaptic(_:)), keyEquivalent: "")
                item.target = self
                item.tag = i
                item.state = (hapticIntensity == i) ? .on : .off
                audioMenu.addItem(item)
            }

            let feelItem = NSMenuItem(title: "Haptic Feel", action: nil, keyEquivalent: "")
            let feelMenu = makeMenu(title: "Haptic Feel")
            let types: [(tag: Int, desc: String)] = [
                (0, "Auto (Kick + Beat)"),
                (1, "1 · Subtle Tap"),
                (3, "3 · Standard Click"),
                (4, "4 · Crisp Snap"),
                (6, "6 · Deep Bass Thump")
            ]
            for t in types {
                let item = NSMenuItem(title: t.desc, action: #selector(setHapticType(_:)), keyEquivalent: "")
                item.target = self
                item.tag = t.tag
                item.state = (hapticActuatorType == t.tag) ? .on : .off
                feelMenu.addItem(item)
            }
            feelItem.submenu = feelMenu
            audioMenu.addItem(feelItem)

            audioItem.submenu = audioMenu
            menu.addItem(audioItem)
        }

        menu.addItem(.separator())

        let loginItem = NSMenuItem(title: "Launch at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        loginItem.target = self
        loginItem.state = LaunchAtLoginManager.isEnabled ? .on : .off
        menu.addItem(loginItem)

        let updateTitle = LyricsCoreEngine.shared.hasUpdate ? "Check for Updates... (New!)" : "Check for Updates..."
        let updateItem = NSMenuItem(title: updateTitle, action: #selector(checkForUpdates), keyEquivalent: "")
        updateItem.target = self
        menu.addItem(updateItem)

        let aboutItem = NSMenuItem(title: "About Lyrics Menu Bar...", action: #selector(showAbout), keyEquivalent: "")
        aboutItem.target = self
        menu.addItem(aboutItem)

        if includeQuit {
            menu.addItem(.separator())
            let quitItem = NSMenuItem(title: "Quit Lyrics Menu Bar", action: #selector(quit), keyEquivalent: "")
            quitItem.target = self
            menu.addItem(quitItem)
        }
    }

    // MARK: - Actions

    @objc private func quickPlayPause() { MusicIPCBridge.shared.playPause() }
    @objc private func quickNextTrack() { MusicIPCBridge.shared.nextTrack() }
    @objc private func quickPrevTrack() { MusicIPCBridge.shared.previousTrack() }

    @objc private func adjustOffsetMenu(_ sender: NSMenuItem) {
        if sender.tag == 0 {
            LyricsCoreEngine.shared.setLyricsOffset(0.0)
        } else {
            LyricsCoreEngine.shared.adjustLyricsOffset(by: Double(sender.tag) / 10.0)
        }
    }

    @objc private func togglePinHUD() {
        NotificationCenter.default.post(name: Notification.Name("TogglePinHUD"), object: nil)
    }

    @objc private func openBrowserSyncSetup() {
        NotificationCenter.default.post(name: Notification.Name("OpenBrowserSyncSetup"), object: nil)
    }

    @objc private func checkForUpdates() {
        LyricsCoreEngine.shared.checkForUpdates(manual: true)
    }

    @objc private func setMusicSource(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        UserDefaults.standard.set(key, forKey: AppSettingKey.musicSourceMode)
        if key == "Auto" {
            MusicIPCBridge.shared.pollActivePlayer()
        } else {
            NotificationCenter.default.post(
                name: Notification.Name("ActiveMusicSourceChanged"),
                object: nil,
                userInfo: ["bundleID": key, "sourceID": key]
            )
            MusicIPCBridge.shared.clearAutomationDenialAndPoll(for: key)
        }
    }

    @objc private func toggleUniversalNowPlaying() {
        let newVal = !MusicIPCBridge.shared.universalNowPlayingEnabled
        UserDefaults.standard.set(newVal, forKey: AppSettingKey.universalNowPlayingEnabled)
        MusicIPCBridge.shared.pollActivePlayer()
    }

    @objc private func showAbout() {
        Self.beginModalPresentation()
        defer { Self.endModalPresentation() }
        let eng = LyricsCoreEngine.shared
        let alert = NSAlert()
        let modeLabel = AppPerformance.isUltraLightMode ? "Lightweight Mode" : "Liquid Glass"
        alert.messageText = "Lyrics Menu Bar \(eng.currentVersion) (Build \(eng.currentBuild))"
        alert.informativeText = "Rust Core Engine + Pure AppKit HUD (\(modeLabel))\nSynced lyrics, timeline scrubbing & Force Touch beat haptics for Spotify, Apple Music, YouTube Music, SoundCloud, TIDAL, Deezer & Web Browsers.\n\nShortcuts (HUD open): Space Play/Pause · ←/→ Seek ±5s · [ / ] Offset ±0.5s · P Pin · ⌘C Copy Line.\n\nMIT License · Copyright © 2026 Puwadon"
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    @objc private func setGlassStyle(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String else { return }
        UserDefaults.standard.set(raw, forKey: AppSettingKey.glassStyle)
        NotificationCenter.default.post(name: Notification.Name("GlassStyleChanged"), object: nil)
    }

    @objc private func setGlassFrost(_ sender: NSMenuItem) {
        let clamped = min(100, max(0, sender.tag))
        UserDefaults.standard.set(clamped, forKey: AppSettingKey.glassFrostLevel)
        NotificationCenter.default.post(name: Notification.Name("GlassFrostChanged"), object: nil)
    }

    @objc private func toggleUltraLightMode() {
        let newVal = !AppPerformance.isUltraLightMode
        UserDefaults.standard.set(newVal, forKey: AppSettingKey.ultraLightMode)
        UserDefaults.standard.set(!newVal, forKey: AppSettingKey.specularEdgeEnabled)
        if newVal && !AppCapabilities.supportsAudioTap {
            UserDefaults.standard.set(0, forKey: AppSettingKey.waveformBars)
        }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Notification.Name("UltraLightModeChanged"), object: nil)
        }
    }

    @objc private func toggleFocusMode() {
        let ud = UserDefaults.standard
        let current = ud.object(forKey: AppSettingKey.lyricsFocusMode) != nil ? ud.bool(forKey: AppSettingKey.lyricsFocusMode) : true
        ud.set(!current, forKey: AppSettingKey.lyricsFocusMode)
    }

    @objc private func toggleYouTubeCaptions() {
        let ud = UserDefaults.standard
        let current = ud.object(forKey: AppSettingKey.youtubeCaptionsEnabled) != nil ? ud.bool(forKey: AppSettingKey.youtubeCaptionsEnabled) : true
        ud.set(!current, forKey: AppSettingKey.youtubeCaptionsEnabled)
        LyricsCoreEngine.shared.refreshCurrentTrackLyricsOrCaptions()
        MusicIPCBridge.shared.pollActivePlayer()
    }

    @objc private func toggleLyrics() {
        let ud = UserDefaults.standard
        let current = ud.object(forKey: AppSettingKey.showLyrics) != nil ? ud.bool(forKey: AppSettingKey.showLyrics) : true
        ud.set(!current, forKey: AppSettingKey.showLyrics)
    }

    @objc private func toggleAlbum() {
        let ud = UserDefaults.standard
        let current = ud.object(forKey: AppSettingKey.showAlbumArt) != nil ? ud.bool(forKey: AppSettingKey.showAlbumArt) : true
        ud.set(!current, forKey: AppSettingKey.showAlbumArt)
    }

    @objc private func toggleLaunchAtLogin() {
        LaunchAtLoginManager.isEnabled.toggle()
    }

    @objc private func setWidth(_ sender: NSMenuItem) {
        UserDefaults.standard.set(sender.tag, forKey: AppSettingKey.lyricsMaxWidth)
    }

    private func syncAudioFeaturesAutoFlag() {
        guard AppCapabilities.supportsAudioTap else { return }
        let ud = UserDefaults.standard
        let bars = ud.integer(forKey: AppSettingKey.waveformBars)
        let haptics = ud.integer(forKey: AppSettingKey.hapticIntensity)
        let shouldEnable = (bars > 0 || haptics > 0)
        ud.set(shouldEnable, forKey: AppSettingKey.audioFeaturesEnabled)
        NotificationCenter.default.post(name: Notification.Name(shouldEnable ? "AudioFeaturesEnabled" : "AudioFeaturesDisabled"), object: nil)
    }

    @objc private func setHaptic(_ sender: NSMenuItem) {
        UserDefaults.standard.set(sender.tag, forKey: AppSettingKey.hapticIntensity)
        syncAudioFeaturesAutoFlag()
    }

    @objc private func setWaveform(_ sender: NSMenuItem) {
        UserDefaults.standard.set(sender.tag, forKey: AppSettingKey.waveformBars)
        syncAudioFeaturesAutoFlag()
    }

    @objc private func quit() {
        NSApplication.shared.terminate(nil)
    }

    @objc private func setHapticType(_ sender: NSMenuItem) {
        UserDefaults.standard.set(sender.tag, forKey: AppSettingKey.hapticActuatorType)
        let t: Int32 = sender.tag == 0 ? 4 : Int32(sender.tag)
        LyricsCoreEngine.shared.setHapticActuatorType(Int32(sender.tag))
        LyricsCoreEngine.shared.testHapticActuatorType(t)
    }

    @objc private func promptCustomWidth() {
        Self.beginModalPresentation()
        defer { Self.endModalPresentation() }
        let current = UserDefaults.standard.object(forKey: AppSettingKey.lyricsMaxWidth) == nil ? 200 : UserDefaults.standard.integer(forKey: AppSettingKey.lyricsMaxWidth)
        let alert = NSAlert()
        alert.messageText = "Custom Lyrics Width"
        alert.informativeText = "Enter max width in pixels (50–1000 px):"
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")

        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        input.stringValue = String(current)
        alert.accessoryView = input
        alert.window.initialFirstResponder = input

        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn,
           let val = Int(input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) {
            UserDefaults.standard.set(min(max(0, val), 1000), forKey: AppSettingKey.lyricsMaxWidth)
        }
    }

    @objc private func promptCustomWaveform() {
        Self.beginModalPresentation()
        defer { Self.endModalPresentation() }
        let current = UserDefaults.standard.object(forKey: AppSettingKey.waveformBars) == nil ? 14 : UserDefaults.standard.integer(forKey: AppSettingKey.waveformBars)
        let alert = NSAlert()
        alert.messageText = "Custom Waveform Bars"
        alert.informativeText = "Enter number of bars (0–128):"
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")

        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        input.stringValue = String(current)
        alert.accessoryView = input
        alert.window.initialFirstResponder = input

        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn,
           let val = Int(input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) {
            UserDefaults.standard.set(min(max(0, val), 128), forKey: AppSettingKey.waveformBars)
            syncAudioFeaturesAutoFlag()
        }
    }
}
