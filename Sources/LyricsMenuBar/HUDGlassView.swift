import AppKit
import QuartzCore

// MARK: - Glasswork Optical Specular Rim & Inner Bevel (Zero-Shader Lightweight CALayer)
// Optical constants inspired by kubai087/glasswork (MIT):
// - Dual-angle catchlight: top-left primary highlight + bottom-right secondary highlight + 0.5pt hairline
// - Tight 8pt top inner thickness bevel + 6pt bottom depth shade (never washes out center lyrics)
// - Crisp 0.5pt dark outer edge hairline for legibility over bright white macOS windows

@MainActor
final class GlassworkRimOverlayView: NSView {
    private let topBevelLayer = CAGradientLayer()
    private let bottomShadeLayer = CAGradientLayer()
    private let innerHairlineLayer = CAShapeLayer()
    private let catchlightGradientLayer = CAGradientLayer()
    private let catchlightMaskLayer = CAShapeLayer()
    private let outerDarkHairlineLayer = CAShapeLayer()

    private var cornerRadius: CGFloat
    private var specularEnabled: Bool = true
    private var isClearPreset: Bool = false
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

        // Top 10pt inner thickness bevel (Glasswork bevel band — stays tight near edge)
        topBevelLayer.startPoint = CGPoint(x: 0.5, y: 1.0)
        topBevelLayer.endPoint = CGPoint(x: 0.5, y: 0.86)
        layer?.addSublayer(topBevelLayer)

        // Bottom 8pt subtle depth shade
        bottomShadeLayer.startPoint = CGPoint(x: 0.5, y: 0.0)
        bottomShadeLayer.endPoint = CGPoint(x: 0.5, y: 0.10)
        layer?.addSublayer(bottomShadeLayer)

        // Subtle even inner hairline (0.5pt white @ 0.08)
        innerHairlineLayer.fillColor = NSColor.clear.cgColor
        innerHairlineLayer.lineWidth = 0.75
        layer?.addSublayer(innerHairlineLayer)

        // Dual-angle Glasswork catchlight: bright top-left -> subtle middle -> secondary bottom-right
        catchlightMaskLayer.fillColor = NSColor.clear.cgColor
        catchlightMaskLayer.strokeColor = NSColor.white.cgColor
        catchlightMaskLayer.lineWidth = 1.25
        catchlightGradientLayer.startPoint = CGPoint(x: 0.0, y: 1.0) // Top-left in AppKit layer coords
        catchlightGradientLayer.endPoint = CGPoint(x: 1.0, y: 0.0)   // Bottom-right
        catchlightGradientLayer.mask = catchlightMaskLayer
        layer?.addSublayer(catchlightGradientLayer)

        // Razor-sharp 0.5pt dark outer hairline (keeps crisp separation over bright Light Mode windows)
        outerDarkHairlineLayer.fillColor = NSColor.clear.cgColor
        outerDarkHairlineLayer.lineWidth = 0.75
        layer?.addSublayer(outerDarkHairlineLayer)

        applyBackingScale()
        applyOptics()
    }

    func configure(cornerRadius: CGFloat, specularEnabled: Bool, isClearPreset: Bool) {
        self.cornerRadius = cornerRadius
        self.specularEnabled = specularEnabled
        self.isClearPreset = isClearPreset
        layer?.cornerRadius = cornerRadius
        applyOptics()
        needsLayout = true
        layout()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyBackingScale()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        applyBackingScale()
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
        outerDarkHairlineLayer.contentsScale = scale
        CATransaction.commit()
    }

    private func applyOptics() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let showRich = specularEnabled && !AppPerformance.isUltraLightMode
        topBevelLayer.isHidden = !showRich
        bottomShadeLayer.isHidden = !showRich
        catchlightGradientLayer.isHidden = !showRich

        if showRich {
            let boost: CGFloat = isClearPreset ? 1.22 : 1.0
            topBevelLayer.colors = [
                NSColor.white.withAlphaComponent(min(0.32, 0.16 * boost)).cgColor,
                NSColor.clear.cgColor
            ]
            bottomShadeLayer.colors = [
                NSColor.black.withAlphaComponent(0.10).cgColor,
                NSColor.clear.cgColor
            ]
            innerHairlineLayer.strokeColor = NSColor.white.withAlphaComponent(0.08 * boost).cgColor
            // Glasswork dark glass catchlight: top-left 0.46, mid dip 0.06, bottom-right 0.22
            catchlightGradientLayer.colors = [
                NSColor.white.withAlphaComponent(min(0.68, 0.48 * boost)).cgColor,
                NSColor.white.withAlphaComponent(0.12 * boost).cgColor,
                NSColor.white.withAlphaComponent(0.05).cgColor,
                NSColor.white.withAlphaComponent(min(0.36, 0.22 * boost)).cgColor
            ]
            catchlightGradientLayer.locations = [0.0, 0.28, 0.68, 1.0]
            outerDarkHairlineLayer.strokeColor = NSColor.black.withAlphaComponent(0.28).cgColor
        } else {
            // Ultra-Light / Control Center crisp hairline (zero extra gradient overdraw)
            innerHairlineLayer.strokeColor = NSColor.white.withAlphaComponent(0.18).cgColor
            outerDarkHairlineLayer.strokeColor = NSColor.black.withAlphaComponent(0.24).cgColor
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
        outerDarkHairlineLayer.frame = bounds
        outerDarkHairlineLayer.path = CGPath(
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
// Uses NSGlassEffectView on macOS 26+ (batched inside NSGlassEffectContainerView) and
// single-pass NSVisualEffectView on macOS 13–15 / Ultra-Light Mode.

@MainActor
final class AdaptiveGlassSurfaceView: NSView {
    private var legacyEffect: NSVisualEffectView?
    private var liquidGlassView: NSView? // NSGlassEffectView on macOS 26+
    private let tintOverlay = CALayer()
    private let specularRim = CAShapeLayer()
    private let contentHost = NSView()

    private var surfaceCornerRadius: CGFloat
    private var darkTintAlpha: CGFloat
    private var usesClearGlass: Bool
    private var borderAccentColor: NSColor?

    var containerView: NSView { contentHost }

    init(frame: NSRect, cornerRadius: CGFloat, darkTintAlpha: CGFloat = 0.28, usesClearGlass: Bool = false) {
        self.surfaceCornerRadius = cornerRadius
        self.darkTintAlpha = darkTintAlpha
        self.usesClearGlass = usesClearGlass
        super.init(frame: frame)
        setup()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    private func setup() {
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.cornerRadius = surfaceCornerRadius
        layer?.cornerCurve = .continuous

        contentHost.frame = bounds
        contentHost.autoresizingMask = [.width, .height]
        contentHost.wantsLayer = true
        contentHost.layer?.backgroundColor = NSColor.clear.cgColor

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
        layer?.cornerRadius = radius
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
        updateBorderVisual()
    }

    func rebuildMaterialSurface() {
        liquidGlassView?.removeFromSuperview()
        liquidGlassView = nil
        legacyEffect?.removeFromSuperview()
        legacyEffect = nil
        contentHost.removeFromSuperview()

        let r = surfaceCornerRadius
        if #available(macOS 26.0, *), HUDDesignTokens.isLiquidGlassActive {
            let gv = NSGlassEffectView(frame: bounds)
            gv.autoresizingMask = [.width, .height]
            gv.cornerRadius = r
            gv.style = usesClearGlass ? .clear : .regular
            gv.tintColor = HUDDesignTokens.smokyGlassTint(alpha: darkTintAlpha)
            gv.contentView = contentHost
            addSubview(gv)
            liquidGlassView = gv
            tintOverlay.backgroundColor = NSColor.clear.cgColor
        } else {
            let ve = NSVisualEffectView(frame: bounds)
            ve.autoresizingMask = [.width, .height]
            ve.material = .hudWindow
            ve.blendingMode = .withinWindow
            ve.state = .active
            ve.wantsLayer = true
            ve.layer?.cornerRadius = r
            ve.layer?.cornerCurve = .continuous
            ve.layer?.masksToBounds = true
            addSubview(ve)
            addSubview(contentHost)
            legacyEffect = ve
            tintOverlay.backgroundColor = HUDDesignTokens.smokyGlassTint(alpha: min(0.86, darkTintAlpha + 0.14)).cgColor
        }

        updateBorderVisual()
        needsLayout = true
        layout()
    }

    private func updateBorderVisual() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        specularRim.contentsScale = scale
        if let accent = borderAccentColor {
            specularRim.strokeColor = accent.cgColor
            specularRim.lineWidth = 1.0
        } else {
            specularRim.strokeColor = NSColor.white.withAlphaComponent(HUDDesignTokens.isLiquidGlassActive ? 0.26 : 0.20).cgColor
            specularRim.lineWidth = 0.75
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateBorderVisual()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateBorderVisual()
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

// MARK: - Main HUD Panel Glass Backdrop (macOS 26 Liquid Glass + macOS 13–15 Concentric Control Center)

@MainActor
final class HUDGlassView: NSView {
    private var legacyVisualEffect: NSVisualEffectView?
    private var liquidGlassView: NSView?         // NSGlassEffectView on macOS 26+
    let innerHostView = NSView()
    private let smokyTintLayer = CALayer()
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
        layer?.masksToBounds = true
        layer?.cornerRadius = activeCornerRadius
        layer?.cornerCurve = .continuous

        innerHostView.frame = bounds
        innerHostView.autoresizingMask = [.width, .height]
        innerHostView.wantsLayer = true
        innerHostView.layer?.backgroundColor = NSColor.clear.cgColor

        smokyTintLayer.frame = bounds
        smokyTintLayer.cornerRadius = activeCornerRadius
        smokyTintLayer.cornerCurve = .continuous
        innerHostView.layer?.addSublayer(smokyTintLayer)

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

    /// Subtly tints Liquid Glass / dark smoky veil with the album cover accent (computed once per track, 0% ongoing CPU)
    public func updateAlbumAccentColor(_ color: NSColor?) {
        self.albumAccentColor = color
        applyTintColors()
    }

    public func updateForPerformanceMode() {
        let r = activeCornerRadius
        layer?.cornerRadius = r
        smokyTintLayer.cornerRadius = r

        let isUltraLight = AppPerformance.isUltraLightMode
        let preset = GlassStylePreset.current
        let specularOn = UserDefaults.standard.object(forKey: AppSettingKey.specularEdgeEnabled) == nil
            ? !AppPerformance.defaultUltraLightMode
            : UserDefaults.standard.bool(forKey: AppSettingKey.specularEdgeEnabled)

        // Detach existing backdrop cleanly before switching mode
        embeddedContentView?.removeFromSuperview()
        opticalRimView.removeFromSuperview()
        innerHostView.removeFromSuperview()
        liquidGlassView?.removeFromSuperview()
        liquidGlassView = nil
        legacyVisualEffect?.removeFromSuperview()
        legacyVisualEffect = nil

        if #available(macOS 26.0, *), HUDDesignTokens.isLiquidGlassActive {
            // Let NSGlassEffectView own its hardware-accelerated Liquid Glass squircle curvature without double-clipping
            layer?.masksToBounds = false
            innerHostView.layer?.masksToBounds = true
            innerHostView.layer?.cornerRadius = r
            innerHostView.layer?.cornerCurve = .continuous

            let gv = NSGlassEffectView(frame: bounds)
            gv.autoresizingMask = [.width, .height]
            gv.cornerRadius = r
            gv.style = (preset == .clear) ? .clear : .regular
            gv.contentView = innerHostView
            addSubview(gv)
            liquidGlassView = gv
        } else {
            // macOS 13–15 Concentric Control Center Glass OR 60 FPS Ultra-Light Mode (single-pass AppKit vibrancy)
            layer?.masksToBounds = true
            innerHostView.layer?.masksToBounds = true
            innerHostView.layer?.cornerRadius = r
            innerHostView.layer?.cornerCurve = .continuous

            let ve = NSVisualEffectView(frame: bounds)
            ve.frame = bounds
            ve.autoresizingMask = [.width, .height]
            ve.material = .hudWindow
            ve.blendingMode = .behindWindow
            ve.state = .active
            ve.wantsLayer = true
            ve.layer?.masksToBounds = true
            ve.layer?.cornerRadius = r
            ve.layer?.cornerCurve = .continuous
            addSubview(ve)
            addSubview(innerHostView)
            legacyVisualEffect = ve
        }

        attachEmbeddedContent()
        opticalRimView.configure(
            cornerRadius: r,
            specularEnabled: specularOn && !isUltraLight,
            isClearPreset: preset == .clear
        )
        applyTintColors()
        needsLayout = true
        layout()
    }

    private func attachEmbeddedContent() {
        if let content = embeddedContentView {
            content.removeFromSuperview()
            innerHostView.addSubview(content)
        }
        // Keep Glasswork optical specular rim on top of the backdrop (hitTest == nil so it never blocks clicks)
        opticalRimView.removeFromSuperview()
        innerHostView.addSubview(opticalRimView)
    }

    private func applyTintColors() {
        let isUltraLight = AppPerformance.isUltraLightMode
        let preset = GlassStylePreset.current

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if #available(macOS 26.0, *), let gv = liquidGlassView as? NSGlassEffectView {
            let tintAlpha: CGFloat = (preset == .clear) ? 0.16 : 0.28
            gv.tintColor = HUDDesignTokens.smokyGlassTint(alpha: tintAlpha, albumAccent: albumAccentColor)
            // Subtle contrast floor scrim in Clear mode so white lyrics stay ≥ 4.5:1 legible over white web pages
            smokyTintLayer.backgroundColor = (preset == .clear)
                ? HUDDesignTokens.smokyGlassTint(alpha: 0.14, albumAccent: albumAccentColor).cgColor
                : NSColor.clear.cgColor
        } else {
            // macOS 13–15 Control Center dark glass + Glasswork smoky wash
            let veilAlpha: CGFloat = isUltraLight ? 0.22 : 0.26
            smokyTintLayer.backgroundColor = HUDDesignTokens.smokyGlassTint(
                alpha: veilAlpha,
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
        smokyTintLayer.frame = bounds
        opticalRimView.frame = bounds
        CATransaction.commit()
    }
}
