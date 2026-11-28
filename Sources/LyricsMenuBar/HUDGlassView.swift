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
// On macOS 26+: untinted native NSGlassEffectView (zero double border, matches System Dark/Light Mode).
// On macOS 13–15: single-pass NSVisualEffectView with real-time Light/Dark adaptive tint & hairline.

@MainActor
final class AdaptiveGlassSurfaceView: NSView {
    private var legacyEffect: NSVisualEffectView?
    private var liquidGlassView: NSView? // NSGlassEffectView on macOS 26+
    private let tintOverlay = CALayer()
    private let specularRim = CAShapeLayer()
    private let contentHost = NSView()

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
        contentHost.layer?.addSublayer(tintOverlay)

        specularRim.fillColor = NSColor.clear.cgColor
        specularRim.lineWidth = 0.75
        contentHost.layer?.addSublayer(specularRim)

        rebuildMaterialSurface()
    }

    func setCornerRadius(_ radius: CGFloat) {
        self.surfaceCornerRadius = radius
        contentHost.layer?.cornerRadius = radius
        tintOverlay.cornerRadius = radius
        if #available(macOS 26.0, *), let gv = liquidGlassView as? NSGlassEffectView {
            gv.cornerRadius = radius
        }
        legacyEffect?.layer?.cornerRadius = radius
        needsLayout = true
        layout()
    }

    func setAccentBorder(_ color: NSColor?) {
        self.borderAccentColor = color
        updateAppearanceColors()
    }

    func rebuildMaterialSurface() {
        liquidGlassView?.removeFromSuperview()
        liquidGlassView = nil
        legacyEffect?.removeFromSuperview()
        legacyEffect = nil
        contentHost.removeFromSuperview()

        let r = surfaceCornerRadius
        if #available(macOS 26.0, *), HUDDesignTokens.isLiquidGlassActive {
            layer?.masksToBounds = false
            let gv = NSGlassEffectView(frame: bounds)
            gv.autoresizingMask = [.width, .height]
            gv.cornerRadius = r
            gv.style = usesClearGlass ? .clear : .regular
            gv.tintColor = nil // Pure crystal-clear native macOS 26 glass matching System Dark/Light Mode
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
        layout()
    }

    private func updateAppearanceColors() {
        let isDark = isDarkAppearance
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let isLiquid = HUDDesignTokens.isLiquidGlassActive

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        specularRim.contentsScale = scale

        if isLiquid {
            // Native NSGlassEffectView renders its own dynamic rim — only show tint for opaque modals/toast
            if !usesClearGlass && legacyTintAlpha >= 0.45 {
                let a: CGFloat = isDark ? 0.34 : 0.42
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
            let a = isDark ? min(0.84, legacyTintAlpha + 0.14) : min(0.78, legacyTintAlpha + 0.16)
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
        contentHost.frame = bounds
        tintOverlay.frame = bounds
        let r = min(surfaceCornerRadius, min(bounds.width, bounds.height) * 0.5)
        let inset = bounds.insetBy(dx: 0.5, dy: 0.5)
        specularRim.frame = bounds
        specularRim.path = CGPath(roundedRect: inset, cornerWidth: max(0, r - 0.5), cornerHeight: max(0, r - 0.5), transform: nil)
        CATransaction.commit()
    }
}

// MARK: - Main HUD Panel Glass Backdrop (Crystal-Clear macOS 26 Liquid Glass + Concentric macOS 13–15 Control Center)

@MainActor
final class HUDGlassView: NSView {
    private var legacyVisualEffect: NSVisualEffectView?
    private var liquidGlassView: NSView? // NSGlassEffectView on macOS 26+
    let innerHostView = NSView()
    private let ambientVeilLayer = CALayer()
    private let opticalRimView: GlassworkRimOverlayView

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
        innerHostView.layer?.addSublayer(ambientVeilLayer)

        opticalRimView.frame = bounds
        opticalRimView.autoresizingMask = [.width, .height]

        updateForPerformanceMode()
    }

    /// Embeds HUDContentView inside the proper Liquid Glass contentView hierarchy (Apple macOS 26 z-order contract)
    public func setEmbeddedContent(_ content: NSView) {
        embeddedContentView?.removeFromSuperview()
        embeddedContentView = content
        content.frame = bounds
        content.autoresizingMask = [.width, .height]
        attachEmbeddedContent()
    }

    /// Subtle ambient album hue for macOS 13–15 glass (macOS 26 Liquid Glass stays pure crystal-clear like Control Center)
    public func updateAlbumAccentColor(_ color: NSColor?) {
        self.albumAccentColor = color
        applyTintColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyTintColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTintColors()
    }

    public func updateForPerformanceMode() {
        let r = activeCornerRadius
        innerHostView.layer?.cornerRadius = r
        ambientVeilLayer.cornerRadius = r

        let isUltraLight = AppPerformance.isUltraLightMode
        let preset = GlassStylePreset.current
        let specularOn = UserDefaults.standard.object(forKey: AppSettingKey.specularEdgeEnabled) == nil
            ? !AppPerformance.defaultUltraLightMode
            : UserDefaults.standard.bool(forKey: AppSettingKey.specularEdgeEnabled)

        embeddedContentView?.removeFromSuperview()
        opticalRimView.removeFromSuperview()
        innerHostView.removeFromSuperview()
        liquidGlassView?.removeFromSuperview()
        liquidGlassView = nil
        legacyVisualEffect?.removeFromSuperview()
        legacyVisualEffect = nil

        if #available(macOS 26.0, *), HUDDesignTokens.isLiquidGlassActive {
            // Pure Crystal-Clear macOS 26 Control Center Liquid Glass (zero fake rim overlay, zero murky tint!)
            layer?.masksToBounds = false
            let gv = NSGlassEffectView(frame: bounds)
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
        }

        attachEmbeddedContent()
        if !HUDDesignTokens.isLiquidGlassActive {
            opticalRimView.configure(cornerRadius: r, specularEnabled: specularOn && !isUltraLight)
            innerHostView.addSubview(opticalRimView)
        }
        applyTintColors()
        needsLayout = true
        layout()
        window?.invalidateShadow()
    }

    private func attachEmbeddedContent() {
        if let content = embeddedContentView {
            content.removeFromSuperview()
            innerHostView.addSubview(content)
        }
    }

    private func applyTintColors() {
        let isDark = isDarkAppearance
        let isUltraLight = AppPerformance.isUltraLightMode

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if #available(macOS 26.0, *), let gv = liquidGlassView as? NSGlassEffectView {
            // Crystal-clear Control Center Liquid Glass: NO dark charcoal dye, automatically follows System Dark/Light Mode!
            gv.tintColor = nil
            ambientVeilLayer.backgroundColor = NSColor.clear.cgColor
        } else {
            // macOS 13–15 Control Center adaptive light/dark glass veil
            let veilAlpha: CGFloat = isUltraLight ? (isDark ? 0.16 : 0.18) : (isDark ? 0.22 : 0.24)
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
        innerHostView.frame = bounds
        embeddedContentView?.frame = bounds
        ambientVeilLayer.frame = bounds
        opticalRimView.frame = bounds
        CATransaction.commit()
    }
}
