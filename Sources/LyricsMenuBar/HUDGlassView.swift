import AppKit
import QuartzCore

// MARK: - 9-Slice Continuous Rounded Mask Image for NSVisualEffectView (macOS 13–15)
// Prevents WindowServer borderless window shadow & backdrop blur square corner bleed.

private func makeRoundedEffectMaskImage(cornerRadius: CGFloat) -> NSImage {
    let r = max(2.0, cornerRadius)
    let edge = r * 2.0 + 4.0
    let img = NSImage(size: NSSize(width: edge, height: edge), flipped: false) { rect in
        NSColor.black.setFill()
        let path = NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r)
        path.fill()
        return true
    }
    img.capInsets = NSEdgeInsets(top: r + 1.0, left: r + 1.0, bottom: r + 1.0, right: r + 1.0)
    img.resizingMode = .stretch
    return img
}

// MARK: - Click-Safe macOS 26 Liquid Glass Wrappers
// Guarantees NSGlassEffectView / NSGlassEffectContainerView internal backdrop subviews
// can NEVER swallow mouse hit-tests aimed at controls inside contentView (including after mode switches).

@available(macOS 26.0, *)
@MainActor
final class ClickSafeGlassEffectView: NSGlassEffectView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue >= 0.01 else { return nil }
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        if let cv = contentView, !cv.isHidden {
            let ptInContentSuper = cv.superview === self
                ? local
                : (cv.superview.map { convert(local, to: $0) } ?? local)
            if let hit = cv.hitTest(ptInContentSuper) {
                return hit
            }
        }
        return super.hitTest(point)
    }
}

@available(macOS 26.0, *)
@MainActor
final class ClickSafeGlassContainerView: NSGlassEffectContainerView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue >= 0.01 else { return nil }
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        if let cv = contentView, !cv.isHidden {
            let ptInContentSuper = cv.superview === self
                ? local
                : (cv.superview.map { convert(local, to: $0) } ?? local)
            if let hit = cv.hitTest(ptInContentSuper) {
                return hit
            }
        }
        return super.hitTest(point)
    }
}

/// Restores frame-based autoresizing after detaching a view from NSGlassEffectView / NSGlassEffectContainerView
/// (which flips translatesAutoresizingMaskIntoConstraints = false and attaches internal constraints).
@MainActor
func restoreFrameBasedHost(_ host: NSView, frame: NSRect) {
    host.removeConstraints(host.constraints)
    host.translatesAutoresizingMaskIntoConstraints = true
    host.autoresizingMask = [.width, .height]
    host.frame = frame
}

// MARK: - Glasswork Optical Specular Rim & Inner Bevel (macOS 13–15 ONLY)
// On macOS 26+, NSGlassEffectView renders Apple's native 3D Liquid Glass rim, so this view is detached.
// On macOS 13–15, it provides Glasswork's lightweight dual-angle catchlight + real-time Dark/Light Mode adaptation.

@MainActor
final class GlassworkRimOverlayView: NSView {
    private let topBevelLayer = CAGradientLayer()
    private let bottomShadeLayer = CAGradientLayer()
    private let innerHairlineLayer = CAShapeLayer()
    private let catchlightGradientLayer = CAGradientLayer()
    private let catchlightMaskLayer = CAShapeLayer()
    private let outerHairlineLayer = CAShapeLayer()

    private var cornerRadius: CGFloat
    private var specularEnabled: Bool = true
    private var backingScale: CGFloat = 2.0

    init(frame: NSRect, cornerRadius: CGFloat) {
        self.cornerRadius = cornerRadius
        super.init(frame: frame)
        setup()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func setup() {
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = true
        layer?.cornerRadius = cornerRadius
        layer?.cornerCurve = .continuous

        topBevelLayer.startPoint = CGPoint(x: 0.5, y: 1.0)
        topBevelLayer.endPoint = CGPoint(x: 0.5, y: 0.88)
        layer?.addSublayer(topBevelLayer)

        bottomShadeLayer.startPoint = CGPoint(x: 0.5, y: 0.0)
        bottomShadeLayer.endPoint = CGPoint(x: 0.5, y: 0.10)
        layer?.addSublayer(bottomShadeLayer)

        innerHairlineLayer.fillColor = NSColor.clear.cgColor
        innerHairlineLayer.lineWidth = 0.75
        layer?.addSublayer(innerHairlineLayer)

        catchlightMaskLayer.fillColor = NSColor.clear.cgColor
        catchlightMaskLayer.strokeColor = NSColor.white.cgColor
        catchlightMaskLayer.lineWidth = 1.25
        catchlightGradientLayer.startPoint = CGPoint(x: 0.0, y: 1.0)
        catchlightGradientLayer.endPoint = CGPoint(x: 1.0, y: 0.0)
        catchlightGradientLayer.mask = catchlightMaskLayer
        layer?.addSublayer(catchlightGradientLayer)

        outerHairlineLayer.fillColor = NSColor.clear.cgColor
        outerHairlineLayer.lineWidth = 0.75
        layer?.addSublayer(outerHairlineLayer)

        applyBackingScale()
        applyOptics()
    }

    func configure(cornerRadius: CGFloat, specularEnabled: Bool) {
        self.cornerRadius = cornerRadius
        self.specularEnabled = specularEnabled
        layer?.cornerRadius = cornerRadius
        applyOptics()
        needsLayout = true
        layout()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyBackingScale()
        applyOptics()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        applyBackingScale()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyOptics()
    }

    private func applyBackingScale() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        backingScale = scale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contentsScale = scale
        topBevelLayer.contentsScale = scale
        bottomShadeLayer.contentsScale = scale
        innerHairlineLayer.contentsScale = scale
        catchlightGradientLayer.contentsScale = scale
        catchlightMaskLayer.contentsScale = scale
        outerHairlineLayer.contentsScale = scale
        CATransaction.commit()
    }

    private func applyOptics() {
        let isDark = isDarkAppearance
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let showRich = specularEnabled && !AppPerformance.isUltraLightMode
        topBevelLayer.isHidden = !showRich
        bottomShadeLayer.isHidden = !showRich
        catchlightGradientLayer.isHidden = !showRich

        if showRich {
            if isDark {
                topBevelLayer.colors = [NSColor.white.withAlphaComponent(0.14).cgColor, NSColor.clear.cgColor]
                bottomShadeLayer.colors = [NSColor.black.withAlphaComponent(0.08).cgColor, NSColor.clear.cgColor]
                innerHairlineLayer.strokeColor = NSColor.white.withAlphaComponent(0.10).cgColor
                catchlightGradientLayer.colors = [
                    NSColor.white.withAlphaComponent(0.42).cgColor,
                    NSColor.white.withAlphaComponent(0.12).cgColor,
                    NSColor.white.withAlphaComponent(0.05).cgColor,
                    NSColor.white.withAlphaComponent(0.20).cgColor
                ]
                outerHairlineLayer.strokeColor = NSColor.black.withAlphaComponent(0.24).cgColor
            } else {
                topBevelLayer.colors = [NSColor.white.withAlphaComponent(0.45).cgColor, NSColor.clear.cgColor]
                bottomShadeLayer.colors = [NSColor.black.withAlphaComponent(0.04).cgColor, NSColor.clear.cgColor]
                innerHairlineLayer.strokeColor = NSColor.white.withAlphaComponent(0.55).cgColor
                catchlightGradientLayer.colors = [
                    NSColor.white.withAlphaComponent(0.92).cgColor,
                    NSColor.white.withAlphaComponent(0.35).cgColor,
                    NSColor.white.withAlphaComponent(0.18).cgColor,
                    NSColor.white.withAlphaComponent(0.58).cgColor
                ]
                outerHairlineLayer.strokeColor = NSColor.black.withAlphaComponent(0.12).cgColor
            }
            catchlightGradientLayer.locations = [0.0, 0.28, 0.68, 1.0]
        } else {
            innerHairlineLayer.strokeColor = isDark
                ? NSColor.white.withAlphaComponent(0.16).cgColor
                : NSColor.white.withAlphaComponent(0.45).cgColor
            outerHairlineLayer.strokeColor = isDark
                ? NSColor.black.withAlphaComponent(0.22).cgColor
                : NSColor.black.withAlphaComponent(0.12).cgColor
        }

        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        topBevelLayer.frame = bounds
        bottomShadeLayer.frame = bounds
        catchlightGradientLayer.frame = bounds

        let r = min(cornerRadius, min(bounds.width, bounds.height) * 0.5)
        let outerInset = bounds.insetBy(dx: 0.375, dy: 0.375)
        outerHairlineLayer.frame = bounds
        outerHairlineLayer.path = CGPath(
            roundedRect: outerInset,
            cornerWidth: max(0, r - 0.375),
            cornerHeight: max(0, r - 0.375),
            transform: nil
        )

        let catchInset = bounds.insetBy(dx: 0.9, dy: 0.9)
        catchlightMaskLayer.frame = bounds
        catchlightMaskLayer.path = CGPath(
            roundedRect: catchInset,
            cornerWidth: max(0, r - 0.9),
            cornerHeight: max(0, r - 0.9),
            transform: nil
        )

        let innerInset = bounds.insetBy(dx: 1.0, dy: 1.0)
        innerHairlineLayer.frame = bounds
        innerHairlineLayer.path = CGPath(
            roundedRect: innerInset,
            cornerWidth: max(0, r - 1.0),
            cornerHeight: max(0, r - 1.0),
            transform: nil
        )

        CATransaction.commit()
    }
}

// MARK: - Adaptive Native Glass Surface Helper (Buttons, Pills, Modal Cards)
// On macOS 26+: ClickSafeGlassEffectView (zero double border, zero hit-test swallow, matches System Dark/Light + Frost).
// On macOS 13–15 / Lightweight: single-pass NSVisualEffectView with live Dark/Light & Frost tint.

@MainActor
final class AdaptiveGlassSurfaceView: NSView {
    private var legacyEffect: NSVisualEffectView?
    private var liquidGlassView: NSView? // ClickSafeGlassEffectView on macOS 26+
    private let tintOverlay = CALayer()
    private let specularRim = CAShapeLayer()
    private let contentHost = NSView()

    private var renderedLiquidMode: Bool?
    private var surfaceCornerRadius: CGFloat
    private var legacyTintAlpha: CGFloat
    private var usesClearGlass: Bool
    private var borderAccentColor: NSColor?

    var containerView: NSView { contentHost }

    init(frame: NSRect, cornerRadius: CGFloat, darkTintAlpha: CGFloat = 0.24, usesClearGlass: Bool = true) {
        self.surfaceCornerRadius = cornerRadius
        self.legacyTintAlpha = darkTintAlpha
        self.usesClearGlass = usesClearGlass
        super.init(frame: frame)
        setup()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    private func setup() {
        wantsLayer = true
        layer?.masksToBounds = false

        contentHost.frame = bounds
        contentHost.autoresizingMask = [.width, .height]
        contentHost.wantsLayer = true
        contentHost.layer?.backgroundColor = NSColor.clear.cgColor
        contentHost.layer?.cornerRadius = surfaceCornerRadius
        contentHost.layer?.cornerCurve = .continuous
        contentHost.layer?.masksToBounds = true

        tintOverlay.frame = bounds
        tintOverlay.cornerRadius = surfaceCornerRadius
        tintOverlay.cornerCurve = .continuous
        tintOverlay.zPosition = -1
        contentHost.layer?.addSublayer(tintOverlay)

        specularRim.fillColor = NSColor.clear.cgColor
        specularRim.lineWidth = 0.75
        specularRim.zPosition = 50
        contentHost.layer?.addSublayer(specularRim)

        rebuildMaterialSurface(force: true)
    }

    func setCornerRadius(_ radius: CGFloat) {
        self.surfaceCornerRadius = radius
        contentHost.layer?.cornerRadius = radius
        tintOverlay.cornerRadius = radius
        if #available(macOS 26.0, *), let gv = liquidGlassView as? NSGlassEffectView {
            gv.cornerRadius = radius
        }
        legacyEffect?.layer?.cornerRadius = radius
        if renderedLiquidMode == false {
            layer?.cornerRadius = radius
        }
        needsLayout = true
        layout()
    }

    func setAccentBorder(_ color: NSColor?) {
        self.borderAccentColor = color
        updateAppearanceColors()
    }

    /// Zero-teardown live update for Dark/Light Mode, Frost Level, and Style Preset changes.
    func refreshTintAndFrost() {
        if #available(macOS 26.0, *), let gv = liquidGlassView as? NSGlassEffectView {
            gv.style = usesClearGlass ? .clear : .regular
        }
        updateAppearanceColors()
    }

    func rebuildMaterialSurface(force: Bool = false) {
        let targetLiquid = HUDDesignTokens.isLiquidGlassActive
        if !force && renderedLiquidMode == targetLiquid {
            refreshTintAndFrost()
            return
        }
        renderedLiquidMode = targetLiquid

        // CRITICAL: Detach contentView BEFORE removing NSGlassEffectView so its deferred dealloc
        // cannot mutate contentHost after reparenting!
        if #available(macOS 26.0, *), let gv = liquidGlassView as? NSGlassEffectView {
            gv.contentView = nil
        }
        liquidGlassView?.removeFromSuperview()
        liquidGlassView = nil
        legacyEffect?.removeFromSuperview()
        legacyEffect = nil
        contentHost.removeFromSuperview()

        // CRITICAL: Restore frame-based layout (NSGlassEffectView flips tAMIC to false!)
        restoreFrameBasedHost(contentHost, frame: bounds)

        let r = surfaceCornerRadius
        if #available(macOS 26.0, *), targetLiquid {
            layer?.masksToBounds = false
            layer?.cornerRadius = 0
            let gv = ClickSafeGlassEffectView(frame: bounds)
            gv.autoresizingMask = [.width, .height]
            gv.cornerRadius = r
            gv.style = usesClearGlass ? .clear : .regular
            gv.tintColor = nil
            gv.contentView = contentHost
            addSubview(gv)
            liquidGlassView = gv
        } else {
            layer?.masksToBounds = true
            layer?.cornerRadius = r
            layer?.cornerCurve = .continuous
            let ve = NSVisualEffectView(frame: bounds)
            ve.autoresizingMask = [.width, .height]
            ve.material = .popover
            ve.blendingMode = .withinWindow
            ve.state = .active
            ve.wantsLayer = true
            ve.layer?.cornerRadius = r
            ve.layer?.cornerCurve = .continuous
            ve.layer?.masksToBounds = true
            addSubview(ve)
            addSubview(contentHost)
            legacyEffect = ve
        }

        updateAppearanceColors()
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    private func updateAppearanceColors() {
        let isDark = isDarkAppearance
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let isLiquid = HUDDesignTokens.isLiquidGlassActive
        let frost = GlassFrostSetting.currentFraction

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        specularRim.contentsScale = scale

        if isLiquid {
            if !usesClearGlass && legacyTintAlpha >= 0.45 {
                // Modals & toast always retain crisp readability floor + respond subtly to frost
                let base: CGFloat = isDark ? 0.34 : 0.44
                let a = min(0.76, base + frost * 0.28)
                tintOverlay.backgroundColor = HUDDesignTokens.adaptiveGlassTint(alpha: a, isDark: isDark).cgColor
            } else if frost > 0.01 {
                // Subtle frost tint on floating pills/buttons so they stay harmonious with the main shell
                let a = frost * (isDark ? 0.26 : 0.28)
                tintOverlay.backgroundColor = HUDDesignTokens.adaptiveGlassTint(alpha: a, isDark: isDark).cgColor
            } else {
                tintOverlay.backgroundColor = NSColor.clear.cgColor
            }
            if let accent = borderAccentColor {
                specularRim.isHidden = false
                specularRim.strokeColor = accent.cgColor
                specularRim.lineWidth = 1.0
            } else {
                specularRim.isHidden = true
            }
        } else {
            let base = isDark ? legacyTintAlpha : (legacyTintAlpha + 0.04)
            let a = min(0.88, base + frost * 0.32)
            tintOverlay.backgroundColor = HUDDesignTokens.adaptiveGlassTint(alpha: a, isDark: isDark).cgColor
            specularRim.isHidden = false
            if let accent = borderAccentColor {
                specularRim.strokeColor = accent.cgColor
                specularRim.lineWidth = 1.0
            } else {
                specularRim.strokeColor = isDark
                    ? NSColor.white.withAlphaComponent(0.20).cgColor
                    : NSColor.black.withAlphaComponent(0.12).cgColor
                specularRim.lineWidth = 0.75
            }
        }
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateAppearanceColors()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateAppearanceColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearanceColors()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        liquidGlassView?.frame = bounds
        legacyEffect?.frame = bounds
        // CRITICAL: Only slam contentHost.frame when NOT managed by NSGlassEffectView!
        if liquidGlassView == nil {
            contentHost.frame = bounds
        }
        tintOverlay.frame = contentHost.bounds
        let r = min(surfaceCornerRadius, min(bounds.width, bounds.height) * 0.5)
        let inset = contentHost.bounds.insetBy(dx: 0.5, dy: 0.5)
        specularRim.frame = contentHost.bounds
        specularRim.path = CGPath(roundedRect: inset, cornerWidth: max(0, r - 0.5), cornerHeight: max(0, r - 0.5), transform: nil)
        CATransaction.commit()
    }
}

// MARK: - Main HUD Panel Glass Backdrop (Crystal-Clear macOS 26 Liquid Glass + Adjustable Frost + Concentric macOS 13–15 Control Center)

@MainActor
final class HUDGlassView: NSView {
    private var legacyVisualEffect: NSVisualEffectView?
    private var liquidGlassView: NSView? // ClickSafeGlassEffectView on macOS 26+
    let innerHostView = NSView()
    private let ambientVeilLayer = CALayer()
    private let opticalRimView: GlassworkRimOverlayView

    private var renderedLiquidMode: Bool?
    private weak var embeddedContentView: NSView?
    private var albumAccentColor: NSColor?

    private var activeCornerRadius: CGFloat { HUDDesignTokens.panelCornerRadius }

    override init(frame frameRect: NSRect) {
        self.opticalRimView = GlassworkRimOverlayView(frame: NSRect(origin: .zero, size: frameRect.size), cornerRadius: HUDDesignTokens.panelCornerRadius)
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) {
        self.opticalRimView = GlassworkRimOverlayView(frame: .zero, cornerRadius: HUDDesignTokens.panelCornerRadius)
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false

        innerHostView.frame = bounds
        innerHostView.autoresizingMask = [.width, .height]
        innerHostView.wantsLayer = true
        innerHostView.layer?.backgroundColor = NSColor.clear.cgColor
        innerHostView.layer?.cornerRadius = activeCornerRadius
        innerHostView.layer?.cornerCurve = .continuous
        innerHostView.layer?.masksToBounds = true

        ambientVeilLayer.frame = bounds
        ambientVeilLayer.cornerRadius = activeCornerRadius
        ambientVeilLayer.cornerCurve = .continuous
        ambientVeilLayer.zPosition = -1
        innerHostView.layer?.addSublayer(ambientVeilLayer)

        opticalRimView.frame = bounds
        opticalRimView.autoresizingMask = [.width, .height]

        updateForPerformanceMode(force: true)
    }

    /// Embeds HUDContentView inside innerHostView once — stays stably mounted across mode switches!
    public func setEmbeddedContent(_ content: NSView) {
        embeddedContentView?.removeFromSuperview()
        embeddedContentView = content
        content.translatesAutoresizingMaskIntoConstraints = true
        content.autoresizingMask = [.width, .height]
        content.frame = innerHostView.bounds
        innerHostView.addSubview(content)
        if opticalRimView.superview === innerHostView {
            // Keep non-interactive opticalRimView on top of content on macOS 13–15
            opticalRimView.removeFromSuperview()
            innerHostView.addSubview(opticalRimView)
        }
    }

    /// Subtle ambient album hue for macOS 13–15 glass (macOS 26 Liquid Glass stays pure Control Center)
    public func updateAlbumAccentColor(_ color: NSColor?) {
        self.albumAccentColor = color
        applyTintColors()
    }

    /// Zero-teardown live update for Liquid Glass Style (.clear / .regular) & Frost Level (0%–100%).
    public func applyGlassStyleAndFrost() {
        let preset = GlassStylePreset.current
        if #available(macOS 26.0, *), let gv = liquidGlassView as? NSGlassEffectView {
            gv.style = (preset == .regular) ? .regular : .clear
        }
        applyTintColors()
    }

    /// Zero-teardown live update for Specular Edge Highlight on macOS 13–15.
    public func applySpecularEdgeSetting() {
        guard !HUDDesignTokens.isLiquidGlassActive else { return }
        let isUltraLight = AppPerformance.isUltraLightMode
        let specularOn = UserDefaults.standard.object(forKey: AppSettingKey.specularEdgeEnabled) == nil
            ? !AppPerformance.defaultUltraLightMode
            : UserDefaults.standard.bool(forKey: AppSettingKey.specularEdgeEnabled)
        opticalRimView.configure(cornerRadius: activeCornerRadius, specularEnabled: specularOn && !isUltraLight)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyTintColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTintColors()
    }

    public func updateForPerformanceMode(force: Bool = false) {
        let r = activeCornerRadius
        let targetLiquid = HUDDesignTokens.isLiquidGlassActive
        let isUltraLight = AppPerformance.isUltraLightMode
        let preset = GlassStylePreset.current
        let specularOn = UserDefaults.standard.object(forKey: AppSettingKey.specularEdgeEnabled) == nil
            ? !AppPerformance.defaultUltraLightMode
            : UserDefaults.standard.bool(forKey: AppSettingKey.specularEdgeEnabled)

        innerHostView.layer?.cornerRadius = r
        ambientVeilLayer.cornerRadius = r

        // Fast path: if Liquid Glass vs VisualEffect mode did NOT change, update style/frost/rim in-place (ZERO reparenting!)
        if !force && renderedLiquidMode == targetLiquid {
            if #available(macOS 26.0, *), let gv = liquidGlassView as? NSGlassEffectView {
                gv.cornerRadius = r
                gv.style = (preset == .regular) ? .regular : .clear
            }
            if !targetLiquid {
                opticalRimView.configure(cornerRadius: r, specularEnabled: specularOn && !isUltraLight)
            }
            applyTintColors()
            window?.invalidateShadow()
            return
        }

        renderedLiquidMode = targetLiquid

        // CRITICAL: Detach contentView BEFORE removing NSGlassEffectView so its deferred dealloc
        // never mutates innerHostView after reparenting!
        if #available(macOS 26.0, *), let gv = liquidGlassView as? NSGlassEffectView {
            gv.contentView = nil
        }
        opticalRimView.removeFromSuperview()
        innerHostView.removeFromSuperview()
        liquidGlassView?.removeFromSuperview()
        liquidGlassView = nil
        legacyVisualEffect?.removeFromSuperview()
        legacyVisualEffect = nil

        // CRITICAL: Restore frame-based layout on innerHostView (NSGlassEffectView flips tAMIC = false!)
        // Keep embeddedContentView stably mounted inside innerHostView!
        restoreFrameBasedHost(innerHostView, frame: bounds)
        if let content = embeddedContentView {
            content.translatesAutoresizingMaskIntoConstraints = true
            content.autoresizingMask = [.width, .height]
            content.frame = innerHostView.bounds
        }

        if #available(macOS 26.0, *), targetLiquid {
            // Pure Crystal-Clear macOS 26 Control Center Liquid Glass (+ optional adjustable frost)
            layer?.masksToBounds = false
            layer?.cornerRadius = 0
            let gv = ClickSafeGlassEffectView(frame: bounds)
            gv.autoresizingMask = [.width, .height]
            gv.cornerRadius = r
            gv.style = (preset == .regular) ? .regular : .clear
            gv.tintColor = nil
            gv.contentView = innerHostView
            addSubview(gv)
            liquidGlassView = gv
        } else {
            // macOS 13–15 Concentric Control Center Glass OR 60 FPS Ultra-Light Mode
            layer?.masksToBounds = true
            layer?.cornerRadius = r
            layer?.cornerCurve = .continuous

            let ve = NSVisualEffectView(frame: bounds)
            ve.autoresizingMask = [.width, .height]
            ve.material = .popover
            ve.blendingMode = .behindWindow
            ve.state = .active
            ve.maskImage = makeRoundedEffectMaskImage(cornerRadius: r)
            ve.wantsLayer = true
            ve.layer?.masksToBounds = true
            ve.layer?.cornerRadius = r
            ve.layer?.cornerCurve = .continuous
            addSubview(ve)
            addSubview(innerHostView)
            legacyVisualEffect = ve

            opticalRimView.frame = innerHostView.bounds
            opticalRimView.configure(cornerRadius: r, specularEnabled: specularOn && !isUltraLight)
            innerHostView.addSubview(opticalRimView)
        }

        applyTintColors()
        needsLayout = true
        layoutSubtreeIfNeeded()
        window?.invalidateShadow()
        window?.invalidateCursorRects(for: self)
    }

    public func applyTintColors() {
        let isDark = isDarkAppearance
        let isUltraLight = AppPerformance.isUltraLightMode
        let frost = GlassFrostSetting.currentFraction

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if #available(macOS 26.0, *), let gv = liquidGlassView as? NSGlassEffectView {
            if frost <= 0.005 {
                // 0%: Pure Crystal-Clear Tahoe Control Center Liquid Glass (zero tint, zero veil)
                gv.tintColor = nil
                ambientVeilLayer.backgroundColor = NSColor.clear.cgColor
            } else {
                // Adjustable Frost (1%–100%): smooth adaptive Dark/Light glass frost without dimming content!
                let tintAlpha = frost * (isDark ? 0.50 : 0.58)
                let veilAlpha = frost * (isDark ? 0.56 : 0.60)
                gv.tintColor = HUDDesignTokens.adaptiveGlassTint(alpha: tintAlpha, isDark: isDark)
                ambientVeilLayer.backgroundColor = HUDDesignTokens.adaptiveGlassTint(alpha: veilAlpha, isDark: isDark).cgColor
            }
        } else {
            // macOS 13–15 Control Center OR Lightweight Mode: smooth adaptive frost veil (0.08 -> 0.84)
            let baseMin: CGFloat = isUltraLight ? 0.06 : 0.08
            let veilAlpha = min(0.86, baseMin + frost * (isDark ? 0.74 : 0.76))
            ambientVeilLayer.backgroundColor = HUDDesignTokens.adaptiveGlassTint(
                alpha: veilAlpha,
                isDark: isDark,
                albumAccent: isUltraLight ? nil : albumAccentColor
            ).cgColor
        }

        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        liquidGlassView?.frame = bounds
        legacyVisualEffect?.frame = bounds
        // CRITICAL: Only set innerHostView.frame when NOT managed by NSGlassEffectView!
        if liquidGlassView == nil {
            innerHostView.frame = bounds
        }
        let hostBounds = innerHostView.bounds
        embeddedContentView?.frame = hostBounds
        ambientVeilLayer.frame = hostBounds
        opticalRimView.frame = hostBounds
        CATransaction.commit()
    }
}
