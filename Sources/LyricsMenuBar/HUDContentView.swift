import AppKit
import QuartzCore

private func rasterizeRetinaSymbol(
    _ name: String,
    pointSize: CGFloat,
    weight: NSFont.Weight,
    color: NSColor,
    canvasSize: NSSize,
    scale: CGFloat
) -> CGImage? {
    let cfg = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
    guard let sym = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg) else {
        return nil
    }
    let safeScale = max(1.0, scale)
    let pxW = max(1, Int(ceil(canvasSize.width * safeScale)))
    let pxH = max(1, Int(ceil(canvasSize.height * safeScale)))
    guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(
            data: nil, width: pxW, height: pxH, bitsPerComponent: 8, bytesPerRow: 0,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
          ) else { return nil }
    ctx.scaleBy(x: safeScale, y: safeScale)
    let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = nsCtx
    let imgSz = sym.size
    let fit = min(1.0, min(canvasSize.width / max(1.0, imgSz.width), canvasSize.height / max(1.0, imgSz.height)))
    let drawW = imgSz.width * fit
    let drawH = imgSz.height * fit
    let rect = NSRect(
        x: (canvasSize.width - drawW) / 2.0,
        y: (canvasSize.height - drawH) / 2.0,
        width: drawW,
        height: drawH
    )
    sym.draw(in: rect, from: .zero, operation: .copy, fraction: 1.0)
    color.setFill()
    NSRect(origin: .zero, size: canvasSize).fill(using: .sourceIn)
    NSGraphicsContext.restoreGraphicsState()
    return ctx.makeImage()
}

private func formatClockTime(_ sec: Double) -> String {
    guard sec.isFinite && sec >= 0 else { return "0:00" }
    let total = Int(sec.rounded(.down))
    let m = total / 60
    let s = total % 60
    return String(format: "%d:%02d", m, s)
}

// MARK: - Tactile Circular Control Button (AppKit + CASpringAnimation)

@MainActor
private final class TactileCircleButton: NSView {
    private let contentLayer = CALayer()
    private let bgLayer = CALayer()
    private let iconLayer = CALayer()
    private let size: CGFloat
    private let iconSize: CGFloat
    private var symbolName: String
    private var isHovered = false
    private var isPressed = false
    private var trackingAreaRef: NSTrackingArea?

    var isOverlayBlocking: (() -> Bool)?
    var onClick: (() -> Void)?

    init(frame: NSRect, symbolName: String, iconSize: CGFloat) {
        self.size = frame.width
        self.iconSize = iconSize
        self.symbolName = symbolName
        super.init(frame: frame)
        setup()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    private func setup() {
        wantsLayer = true
        layer?.masksToBounds = false

        contentLayer.bounds = CGRect(x: 0, y: 0, width: size, height: size)
        contentLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        contentLayer.position = CGPoint(x: size / 2.0, y: size / 2.0)
        contentLayer.masksToBounds = false
        layer?.addSublayer(contentLayer)

        bgLayer.bounds = CGRect(x: 0, y: 0, width: size, height: size)
        bgLayer.position = CGPoint(x: size / 2.0, y: size / 2.0)
        bgLayer.cornerRadius = size / 2.0
        bgLayer.borderWidth = 0.5
        bgLayer.borderColor = NSColor.clear.cgColor
        bgLayer.backgroundColor = NSColor.clear.cgColor
        contentLayer.addSublayer(bgLayer)

        iconLayer.bounds = CGRect(x: 0, y: 0, width: iconSize + 6, height: iconSize + 6)
        iconLayer.position = CGPoint(x: size / 2.0, y: size / 2.0)
        iconLayer.contentsGravity = .resizeAspect
        contentLayer.addSublayer(iconLayer)

        updateSymbol(symbolName)
        updateAppearance()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            isHovered = false
            isPressed = false
            contentLayer.transform = CATransform3DIdentity
        }
        updateSymbol(symbolName)
        updateAppearance()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateSymbol(symbolName)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateSymbol(symbolName)
        updateAppearance()
    }

    func updateSymbol(_ name: String) {
        self.symbolName = name
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let sz = NSSize(width: iconSize + 6, height: iconSize + 6)
        let color = HUDDesignTokens.primaryInk(isDark: isDarkAppearance, alpha: 1.0)
        iconLayer.contents = rasterizeRetinaSymbol(name, pointSize: iconSize, weight: .semibold, color: color, canvasSize: sz, scale: scale)
        iconLayer.contentsScale = scale
    }

    func pulse() {
        animateScale(0.86)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.09) { [weak self] in
            self?.animateScale(1.0)
        }
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef { removeTrackingArea(existing) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard !(isOverlayBlocking?() ?? false) else { return }
        isHovered = true
        updateAppearance()
        animateScale(1.06)
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        isPressed = false
        updateAppearance()
        animateScale(1.0)
    }

    override func mouseDown(with event: NSEvent) {
        guard !(isOverlayBlocking?() ?? false) else { return }
        isPressed = true
        animateScale(0.86)
    }

    override func mouseUp(with event: NSEvent) {
        guard isPressed else { return }
        let pt = convert(event.locationInWindow, from: nil)
        isPressed = false
        animateScale(isHovered ? 1.06 : 1.0)
        if bounds.contains(pt) {
            onClick?()
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
    }

    private func updateAppearance() {
        let isDark = isDarkAppearance
        let ink = HUDDesignTokens.primaryInk(isDark: isDark, alpha: 1.0)
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.14)
        bgLayer.backgroundColor = ink.withAlphaComponent(isHovered ? (isDark ? 0.14 : 0.08) : 0.0).cgColor
        bgLayer.borderColor = ink.withAlphaComponent(isHovered ? (isDark ? 0.28 : 0.14) : 0.0).cgColor
        bgLayer.borderWidth = isHovered ? 0.75 : 0.5
        iconLayer.opacity = isHovered ? 1.0 : 0.90
        CATransaction.commit()
    }

    private func animateScale(_ target: CGFloat) {
        let toTransform = CATransform3DMakeScale(target, target, 1.0)
        if AppPerformance.isUltraLightMode {
            let anim = CABasicAnimation(keyPath: "transform")
            anim.duration = 0.12
            anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
            anim.fromValue = contentLayer.presentation()?.transform ?? contentLayer.transform
            anim.toValue = toTransform
            contentLayer.transform = toTransform
            contentLayer.add(anim, forKey: "btnScale")
        } else {
            let spring = CASpringAnimation(keyPath: "transform")
            spring.mass = 1.0
            spring.stiffness = 420
            spring.damping = 24
            spring.fromValue = contentLayer.presentation()?.transform ?? contentLayer.transform
            spring.toValue = toTransform
            spring.duration = spring.settlingDuration
            contentLayer.transform = toTransform
            contentLayer.add(spring, forKey: "btnScale")
        }
    }
}

// MARK: - Circular Glass Icon Button (Pin / Settings / Close)

@MainActor
private final class FadeablePassthroughView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard alphaValue >= 0.05 else { return nil }
        return super.hitTest(point)
    }

    override func layout() {
        super.layout()
        for sub in subviews where sub.translatesAutoresizingMaskIntoConstraints {
            if sub.frame != bounds {
                sub.frame = bounds
            }
        }
    }
}

@MainActor
private final class GlassIconCircleButton: NSView {
    private let glassSurface: AdaptiveGlassSurfaceView
    private let iconOverlayView = NSView()
    private let iconLayer = CALayer()
    private let badgeLayer = CALayer()
    private var symbolName: String
    private var customTintColor: NSColor?
    private var isActiveBorder: Bool = false
    private let pointSize: CGFloat
    private let weight: NSFont.Weight
    private var backingScale: CGFloat = 2.0
    private var trackingAreaRef: NSTrackingArea?
    var isPointerInside: Bool = false
    var isOverlayBlocking: (() -> Bool)?
    var onHoverChange: ((Bool) -> Void)?
    var onClick: (() -> Void)?

    init(frame: NSRect, symbolName: String, pointSize: CGFloat, weight: NSFont.Weight) {
        self.symbolName = symbolName
        self.pointSize = pointSize
        self.weight = weight
        self.glassSurface = AdaptiveGlassSurfaceView(
            frame: NSRect(origin: .zero, size: frame.size),
            cornerRadius: frame.width / 2.0,
            darkTintAlpha: 0.24,
            usesClearGlass: true
        )
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false

        glassSurface.autoresizingMask = [.width, .height]
        addSubview(glassSurface)

        iconOverlayView.frame = bounds
        iconOverlayView.wantsLayer = true
        iconOverlayView.layer?.backgroundColor = NSColor.clear.cgColor
        iconOverlayView.layer?.masksToBounds = false
        glassSurface.containerView.addSubview(iconOverlayView)

        iconLayer.frame = bounds
        iconLayer.contentsGravity = .resizeAspect
        iconOverlayView.layer?.addSublayer(iconLayer)
        updateSymbolTexture()

        // Host badge directly on self.layer (masksToBounds == false) so circular glass mask never clips it
        badgeLayer.frame = CGRect(x: bounds.width - 6, y: bounds.height - 6, width: 7, height: 7)
        badgeLayer.cornerRadius = 3.5
        badgeLayer.backgroundColor = NSColor.systemOrange.cgColor
        badgeLayer.isHidden = true
        layer?.addSublayer(badgeLayer)
    }

    func refreshMaterial() {
        glassSurface.rebuildMaterialSurface()
        iconOverlayView.frame = glassSurface.containerView.bounds
        if iconOverlayView.superview !== glassSurface.containerView {
            iconOverlayView.removeFromSuperview()
            glassSurface.containerView.addSubview(iconOverlayView)
        }
        updateSymbolTexture()
    }

    func refreshTintOnly() {
        glassSurface.refreshTintAndFrost()
        updateSymbolTexture()
    }

    func setSymbol(_ name: String, tint: NSColor? = nil, activeBorder: Bool = false) {
        self.symbolName = name
        self.customTintColor = tint
        self.isActiveBorder = activeBorder
        updateBorderAndSymbol()
    }

    private func updateBorderAndSymbol() {
        glassSurface.setAccentBorder(
            isActiveBorder ? NSColor.controlAccentColor.withAlphaComponent(0.85) : nil
        )
        updateSymbolTexture()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            isPointerInside = false
            iconLayer.opacity = 1.0
        }
        updateBorderAndSymbol()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateSymbolTexture()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateBorderAndSymbol()
    }

    private func updateSymbolTexture() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        backingScale = scale
        let resolvedTint = customTintColor ?? HUDDesignTokens.primaryInk(isDark: isDarkAppearance, alpha: 0.92)
        iconLayer.contents = rasterizeRetinaSymbol(
            symbolName,
            pointSize: pointSize,
            weight: weight,
            color: resolvedTint,
            canvasSize: bounds.size,
            scale: scale
        )
        iconLayer.contentsScale = scale
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    func setShowBadge(_ show: Bool) {
        badgeLayer.isHidden = !show
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef { removeTrackingArea(existing) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard alphaValue >= 0.05, (superview?.alphaValue ?? 1.0) >= 0.05 else { return nil }
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    override func mouseEntered(with event: NSEvent) {
        guard !(isOverlayBlocking?() ?? false) else { return }
        isPointerInside = true
        onHoverChange?(true)
        NSCursor.pointingHand.set()
    }

    override func mouseExited(with event: NSEvent) {
        isPointerInside = false
        onHoverChange?(false)
        NSCursor.arrow.set()
    }

    override func mouseDown(with event: NSEvent) {
        guard !(isOverlayBlocking?() ?? false) else { return }
        iconLayer.opacity = 0.55
    }

    override func mouseUp(with event: NSEvent) {
        iconLayer.opacity = 1.0
        guard !(isOverlayBlocking?() ?? false) else { return }
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            onClick?()
        }
    }
}

@MainActor
private final class ClickableAreaView: NSView {
    private var trackingAreaRef: NSTrackingArea?
    var onClick: (() -> Void)?
    var isClickEnabled: (() -> Bool)?
    var isOverlayBlocking: (() -> Bool)?

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef { removeTrackingArea(existing) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard !(isOverlayBlocking?() ?? false) else { return }
        if isClickEnabled?() ?? true {
            NSCursor.pointingHand.set()
        }
    }

    override func mouseExited(with event: NSEvent) {
        NSCursor.arrow.set()
    }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        guard !(isOverlayBlocking?() ?? false) else { return }
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt), (isClickEnabled?() ?? true) {
            onClick?()
        }
    }
}

// MARK: - Pure CALayer 60 FPS Interactive Timeline Scrubber (26pt height, Left Column)

@MainActor
private final class HUDTimelineScrubber: NSView {
    private let trackLayer = CALayer()
    private let hoverFillLayer = CALayer()
    private let fillLayer = CALayer()
    private let thumbLayer = CALayer()

    private let elapsedLabel = NSTextField(labelWithString: "0:00")
    private let rightLabel = NSTextField(labelWithString: "-0:00")
    private let statusPill = NSButton(frame: .zero)

    private var trackingAreaRef: NSTrackingArea?
    private var isHovered = false
    private var isDragging = false
    private var showTotalInsteadOfRemaining = false

    private var currentTimeVal: Double = 0
    private var durationVal: Double = 0
    private var dragTargetTime: Double = 0
    private var hoverFraction: CGFloat = -1
    private var hasTrackVal: Bool = false
    private var capabilities: PlayerCapabilities = .fullNative
    private var clockMode: ClockMode = .exact

    var isOverlayBlocking: (() -> Bool)?
    var onCommitSeek: ((Double) -> Void)?
    var onEnableSyncTapped: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    private func setup() {
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false

        let railY: CGFloat = 16.5
        trackLayer.anchorPoint = CGPoint(x: 0.0, y: 0.5)
        trackLayer.position = CGPoint(x: 0, y: railY)
        trackLayer.bounds = CGRect(x: 0, y: 0, width: bounds.width, height: 3.0)
        trackLayer.cornerRadius = 1.5
        trackLayer.backgroundColor = NSColor.white.withAlphaComponent(0.18).cgColor
        layer?.addSublayer(trackLayer)

        hoverFillLayer.anchorPoint = CGPoint(x: 0.0, y: 0.5)
        hoverFillLayer.position = CGPoint(x: 0, y: railY)
        hoverFillLayer.bounds = CGRect(x: 0, y: 0, width: 0, height: 5.0)
        hoverFillLayer.cornerRadius = 2.5
        hoverFillLayer.backgroundColor = NSColor.white.withAlphaComponent(0.26).cgColor
        hoverFillLayer.isHidden = true
        layer?.addSublayer(hoverFillLayer)

        fillLayer.anchorPoint = CGPoint(x: 0.0, y: 0.5)
        fillLayer.position = CGPoint(x: 0, y: railY)
        fillLayer.bounds = CGRect(x: 0, y: 0, width: 0, height: 3.0)
        fillLayer.cornerRadius = 1.5
        fillLayer.backgroundColor = NSColor.white.withAlphaComponent(0.85).cgColor
        layer?.addSublayer(fillLayer)

        thumbLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        thumbLayer.position = CGPoint(x: 0, y: railY)
        thumbLayer.bounds = CGRect(x: 0, y: 0, width: 10, height: 10)
        thumbLayer.cornerRadius = 5.0
        thumbLayer.backgroundColor = NSColor.white.cgColor
        thumbLayer.shadowColor = NSColor.black.cgColor
        thumbLayer.shadowOpacity = 0.35
        thumbLayer.shadowRadius = 2.0
        thumbLayer.shadowOffset = .zero
        thumbLayer.transform = CATransform3DMakeScale(0.01, 0.01, 1.0)
        thumbLayer.opacity = 0.0
        layer?.addSublayer(thumbLayer)

        elapsedLabel.frame = NSRect(x: 0, y: 0, width: 48, height: 11)
        elapsedLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 9.0, weight: .medium)
        elapsedLabel.textColor = NSColor.white.withAlphaComponent(0.55)
        elapsedLabel.alignment = .left
        addSubview(elapsedLabel)

        rightLabel.frame = NSRect(x: bounds.width - 48, y: 0, width: 48, height: 11)
        rightLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 9.0, weight: .medium)
        rightLabel.textColor = NSColor.white.withAlphaComponent(0.55)
        rightLabel.alignment = .right
        addSubview(rightLabel)

        statusPill.frame = NSRect(x: bounds.width - 70, y: -1, width: 70, height: 13)
        statusPill.isBordered = false
        statusPill.wantsLayer = true
        statusPill.layer?.cornerRadius = 7.0
        statusPill.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.24).cgColor
        statusPill.font = NSFont.systemFont(ofSize: 8.5, weight: .semibold)
        statusPill.contentTintColor = NSColor(calibratedRed: 1.0, green: 0.78, blue: 0.35, alpha: 1.0)
        statusPill.title = "Enable Sync"
        statusPill.target = self
        statusPill.action = #selector(statusPillClicked)
        statusPill.isHidden = true
        addSubview(statusPill)
    }

    @objc private func statusPillClicked() {
        if capabilities.contains(.requiresBrowserJS) {
            onEnableSyncTapped?()
        }
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef { removeTrackingArea(existing) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingAreaRef = area
    }

    private var isInteractiveSeekable: Bool {
        capabilities.contains(.canSeek) && durationVal > 1.0 && !capabilities.contains(.isAdPlaying)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refreshAppearanceColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearanceColors()
    }

    private func refreshAppearanceColors() {
        let isDark = isDarkAppearance
        let ink = HUDDesignTokens.primaryInk(isDark: isDark, alpha: 1.0)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        trackLayer.backgroundColor = ink.withAlphaComponent(isDark ? 0.20 : 0.16).cgColor
        hoverFillLayer.backgroundColor = ink.withAlphaComponent(isDark ? 0.28 : 0.24).cgColor
        fillLayer.backgroundColor = ink.withAlphaComponent(isInteractiveSeekable ? (isDark ? 0.90 : 0.82) : 0.35).cgColor
        thumbLayer.backgroundColor = isDark ? NSColor.white.cgColor : NSColor(white: 0.12, alpha: 1.0).cgColor
        CATransaction.commit()
        let showThumb = (isHovered || isDragging) && isInteractiveSeekable
        elapsedLabel.textColor = ink.withAlphaComponent(showThumb ? 0.90 : 0.60)
        rightLabel.textColor = ink.withAlphaComponent(showThumb ? 0.82 : 0.60)
        if hasTrackVal {
            update(currentTime: currentTimeVal, duration: durationVal, capabilities: capabilities, clockMode: clockMode, hasTrack: hasTrackVal)
        }
    }

    func update(currentTime: Double, duration: Double, capabilities: PlayerCapabilities, clockMode: ClockMode, hasTrack: Bool) {
        self.capabilities = capabilities
        self.clockMode = clockMode
        self.hasTrackVal = hasTrack
        self.durationVal = max(0, duration)
        if !isDragging {
            self.currentTimeVal = max(0, currentTime)
        }

        if !hasTrack {
            isHidden = true
            return
        }
        isHidden = false

        let isDark = isDarkAppearance
        let ink = HUDDesignTokens.primaryInk(isDark: isDark, alpha: 1.0)
        let shownTime = isDragging ? dragTargetTime : currentTimeVal
        let fraction: CGFloat = durationVal > 0.5 ? CGFloat(min(1.0, max(0.0, shownTime / durationVal))) : 0.0

        // Status pill & right timestamp
        if capabilities.contains(.isAdPlaying) {
            statusPill.isHidden = false
            statusPill.title = "Ad Playing"
            statusPill.layer?.backgroundColor = NSColor.systemYellow.withAlphaComponent(isDark ? 0.22 : 0.28).cgColor
            statusPill.contentTintColor = isDark
                ? NSColor(calibratedRed: 1.0, green: 0.88, blue: 0.4, alpha: 1.0)
                : NSColor(calibratedRed: 0.55, green: 0.38, blue: 0.0, alpha: 1.0)
            statusPill.isEnabled = false
            rightLabel.isHidden = true
            elapsedLabel.stringValue = formatClockTime(shownTime)
        } else if capabilities.contains(.requiresBrowserJS) {
            statusPill.isHidden = false
            statusPill.title = "Enable Sync"
            statusPill.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(isDark ? 0.24 : 0.20).cgColor
            statusPill.contentTintColor = isDark
                ? NSColor(calibratedRed: 1.0, green: 0.78, blue: 0.35, alpha: 1.0)
                : NSColor(calibratedRed: 0.72, green: 0.34, blue: 0.0, alpha: 1.0)
            statusPill.isEnabled = true
            rightLabel.isHidden = true
            elapsedLabel.stringValue = "~\(formatClockTime(shownTime))"
        } else if clockMode == .approximate {
            statusPill.isHidden = false
            statusPill.title = "Approx"
            statusPill.layer?.backgroundColor = ink.withAlphaComponent(0.12).cgColor
            statusPill.contentTintColor = ink.withAlphaComponent(0.68)
            statusPill.isEnabled = false
            rightLabel.isHidden = true
            elapsedLabel.stringValue = "~\(formatClockTime(shownTime))"
        } else {
            statusPill.isHidden = true
            rightLabel.isHidden = false
            elapsedLabel.stringValue = formatClockTime(shownTime)
            if durationVal > 0.5 {
                if showTotalInsteadOfRemaining {
                    rightLabel.stringValue = formatClockTime(durationVal)
                } else {
                    rightLabel.stringValue = "-\(formatClockTime(max(0, durationVal - shownTime)))"
                }
            } else {
                rightLabel.stringValue = "--:--"
            }
        }

        let railH: CGFloat = (isHovered || isDragging) && isInteractiveSeekable ? 5.0 : 3.0
        let fillW = bounds.width * fraction

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        trackLayer.bounds = CGRect(x: 0, y: 0, width: bounds.width, height: railH)
        trackLayer.cornerRadius = railH / 2.0
        trackLayer.backgroundColor = ink.withAlphaComponent(isDark ? 0.20 : 0.16).cgColor
        fillLayer.bounds = CGRect(x: 0, y: 0, width: fillW, height: railH)
        fillLayer.cornerRadius = railH / 2.0
        fillLayer.backgroundColor = ink.withAlphaComponent(isInteractiveSeekable ? (isDark ? 0.90 : 0.82) : 0.35).cgColor
        thumbLayer.position = CGPoint(x: max(5, min(bounds.width - 5, fillW)), y: 16.5)
        thumbLayer.backgroundColor = isDark ? NSColor.white.cgColor : NSColor(white: 0.12, alpha: 1.0).cgColor

        if isHovered && isInteractiveSeekable && !isDragging && hoverFraction >= 0 {
            hoverFillLayer.isHidden = false
            hoverFillLayer.bounds = CGRect(x: 0, y: 0, width: bounds.width * hoverFraction, height: railH)
            hoverFillLayer.backgroundColor = ink.withAlphaComponent(isDark ? 0.28 : 0.24).cgColor
        } else {
            hoverFillLayer.isHidden = true
        }
        CATransaction.commit()
    }

    private func setHoverVisuals(_ active: Bool) {
        let isDark = isDarkAppearance
        let ink = HUDDesignTokens.primaryInk(isDark: isDark, alpha: 1.0)
        let showThumb = active && isInteractiveSeekable
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.14)
        thumbLayer.opacity = showThumb ? 1.0 : 0.0
        let scale: CGFloat = isDragging ? 1.2 : (showThumb ? 1.0 : 0.01)
        thumbLayer.transform = CATransform3DMakeScale(scale, scale, 1.0)
        elapsedLabel.textColor = ink.withAlphaComponent(showThumb ? 0.92 : 0.60)
        rightLabel.textColor = ink.withAlphaComponent(showThumb ? 0.84 : 0.60)
        CATransaction.commit()
    }

    override func mouseEntered(with event: NSEvent) {
        guard !(isOverlayBlocking?() ?? false) else { return }
        isHovered = true
        if isInteractiveSeekable { NSCursor.pointingHand.set() }
        setHoverVisuals(true)
    }

    override func mouseMoved(with event: NSEvent) {
        guard !(isOverlayBlocking?() ?? false) else { return }
        let pt = convert(event.locationInWindow, from: nil)
        hoverFraction = max(0, min(1, pt.x / max(1, bounds.width)))
        if isInteractiveSeekable && pt.y >= 8 {
            NSCursor.pointingHand.set()
        } else if !statusPill.isHidden && statusPill.frame.contains(pt) && statusPill.isEnabled {
            NSCursor.pointingHand.set()
        } else if !rightLabel.isHidden && rightLabel.frame.contains(pt) {
            NSCursor.pointingHand.set()
        } else {
            NSCursor.arrow.set()
        }
        update(currentTime: currentTimeVal, duration: durationVal, capabilities: capabilities, clockMode: clockMode, hasTrack: hasTrackVal)
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        hoverFraction = -1
        if !isDragging {
            NSCursor.arrow.set()
            setHoverVisuals(false)
            update(currentTime: currentTimeVal, duration: durationVal, capabilities: capabilities, clockMode: clockMode, hasTrack: hasTrackVal)
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard !(isOverlayBlocking?() ?? false) else { return }
        let pt = convert(event.locationInWindow, from: nil)
        if !rightLabel.isHidden && rightLabel.frame.contains(pt) {
            showTotalInsteadOfRemaining.toggle()
            update(currentTime: currentTimeVal, duration: durationVal, capabilities: capabilities, clockMode: clockMode, hasTrack: hasTrackVal)
            return
        }
        guard isInteractiveSeekable else {
            if capabilities.contains(.requiresBrowserJS) {
                onEnableSyncTapped?()
            }
            return
        }
        isDragging = true
        let frac = max(0.0, min(1.0, Double(pt.x / max(1, bounds.width))))
        dragTargetTime = frac * durationVal
        setHoverVisuals(true)
        update(currentTime: dragTargetTime, duration: durationVal, capabilities: capabilities, clockMode: clockMode, hasTrack: hasTrackVal)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragging else { return }
        let pt = convert(event.locationInWindow, from: nil)
        let frac = max(0.0, min(1.0, Double(pt.x / max(1, bounds.width))))
        dragTargetTime = frac * durationVal
        update(currentTime: dragTargetTime, duration: durationVal, capabilities: capabilities, clockMode: clockMode, hasTrack: hasTrackVal)
    }

    override func mouseUp(with event: NSEvent) {
        guard isDragging else { return }
        isDragging = false
        currentTimeVal = dragTargetTime
        onCommitSeek?(dragTargetTime)
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        setHoverVisuals(isHovered)
        update(currentTime: currentTimeVal, duration: durationVal, capabilities: capabilities, clockMode: clockMode, hasTrack: hasTrackVal)
    }
}

    // MARK: - Guided Browser Full-Sync Onboarding Overlay (Adaptive Dark/Light + Liquid Glass)

@MainActor
private final class HUDBrowserSyncOverlay: NSView {
    private var cardGlass: AdaptiveGlassSurfaceView!
    private let boxView = NSView()
    private let closeBtn = NSButton(frame: .zero)
    private let titleLabel = NSTextField(labelWithString: "Enable Full Sync")
    private let subtitleLabel = NSTextField(labelWithString: "Pinned until enabled — auto-detects as soon as you tick the box.")
    private let stepsLabel = NSTextField(wrappingLabelWithString: "")
    private let hintLabel = NSTextField(labelWithString: "")
    private let statusLabel = NSTextField(labelWithString: "")
    private let laterBtn = NSButton(title: "Later", target: nil, action: nil)
    private let openBrowserBtn = NSButton(title: "Open Browser", target: nil, action: nil)
    private let recheckBtn = NSButton(title: "Re-check", target: nil, action: nil)

    private var targetBundleID: String = "com.apple.Safari"
    private var autoCheckTimer: Timer?
    private var isChecking: Bool = false
    private var isUnlocked: Bool = false
    var onDismiss: (() -> Void)?
    var onOpenBrowser: (() -> Void)?
    var onSyncUnlocked: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    func stopAutoCheck() {
        autoCheckTimer?.invalidate()
        autoCheckTimer = nil
    }

    override func removeFromSuperview() {
        stopAutoCheck()
        super.removeFromSuperview()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyAppearanceColors()
    }

    func refreshMaterial() {
        cardGlass.rebuildMaterialSurface()
        applyAppearanceColors()
    }

    func refreshTint() {
        cardGlass.refreshTintAndFrost()
        applyAppearanceColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearanceColors()
    }

    private func setup() {
        wantsLayer = true
        layer?.cornerRadius = HUDDesignTokens.panelCornerRadius
        layer?.cornerCurve = .continuous

        let cardW: CGFloat = 448
        let cardH: CGFloat = 214
        let cardR = HUDDesignTokens.modalCardCornerRadius
        let innerR = HUDDesignTokens.modalInnerBoxCornerRadius
        let cardFrame = NSRect(x: (bounds.width - cardW) / 2.0, y: (bounds.height - cardH) / 2.0, width: cardW, height: cardH)

        cardGlass = AdaptiveGlassSurfaceView(frame: cardFrame, cornerRadius: cardR, darkTintAlpha: 0.72, usesClearGlass: false)
        addSubview(cardGlass)
        let host = cardGlass.containerView

        titleLabel.frame = NSRect(x: 16, y: cardH - 30, width: 380, height: 18)
        titleLabel.font = NSFont.systemFont(ofSize: 13.5, weight: .bold)
        host.addSubview(titleLabel)

        subtitleLabel.frame = NSRect(x: 16, y: cardH - 47, width: 400, height: 14)
        subtitleLabel.font = NSFont.systemFont(ofSize: 10.5)
        host.addSubview(subtitleLabel)

        closeBtn.frame = NSRect(x: cardW - 32, y: cardH - 30, width: 20, height: 20)
        closeBtn.isBordered = false
        closeBtn.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close")
        closeBtn.target = self
        closeBtn.action = #selector(laterTapped)
        host.addSubview(closeBtn)

        boxView.frame = NSRect(x: 16, y: 58, width: cardW - 32, height: 98)
        boxView.wantsLayer = true
        boxView.layer?.cornerRadius = innerR
        boxView.layer?.cornerCurve = .continuous
        boxView.layer?.borderWidth = 0.5

        stepsLabel.frame = NSRect(x: 11, y: 24, width: boxView.bounds.width - 22, height: 66)
        stepsLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        boxView.addSubview(stepsLabel)

        hintLabel.frame = NSRect(x: 11, y: 6, width: boxView.bounds.width - 22, height: 15)
        hintLabel.font = NSFont.systemFont(ofSize: 10, weight: .medium)
        boxView.addSubview(hintLabel)
        host.addSubview(boxView)

        statusLabel.frame = NSRect(x: 16, y: 40, width: cardW - 32, height: 15)
        statusLabel.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        statusLabel.isHidden = true
        host.addSubview(statusLabel)

        laterBtn.frame = NSRect(x: 16, y: 10, width: 70, height: 26)
        laterBtn.bezelStyle = .rounded
        laterBtn.target = self
        laterBtn.action = #selector(laterTapped)
        host.addSubview(laterBtn)

        openBrowserBtn.frame = NSRect(x: cardW - 216, y: 10, width: 110, height: 26)
        openBrowserBtn.bezelStyle = .rounded
        openBrowserBtn.target = self
        openBrowserBtn.action = #selector(openBrowserTapped)
        host.addSubview(openBrowserBtn)

        recheckBtn.frame = NSRect(x: cardW - 100, y: 10, width: 84, height: 26)
        recheckBtn.bezelStyle = .rounded
        recheckBtn.keyEquivalent = "\r"
        recheckBtn.target = self
        recheckBtn.action = #selector(recheckTapped)
        host.addSubview(recheckBtn)

        applyAppearanceColors()
    }

    private func applyAppearanceColors() {
        let isDark = isDarkAppearance
        let ink = HUDDesignTokens.primaryInk(isDark: isDark, alpha: 1.0)
        layer?.backgroundColor = NSColor.black.withAlphaComponent(isDark ? 0.42 : 0.16).cgColor
        titleLabel.textColor = ink
        subtitleLabel.textColor = ink.withAlphaComponent(0.70)
        closeBtn.contentTintColor = ink.withAlphaComponent(0.75)
        stepsLabel.textColor = ink.withAlphaComponent(0.95)
        boxView.layer?.backgroundColor = ink.withAlphaComponent(isDark ? 0.08 : 0.06).cgColor
        boxView.layer?.borderColor = ink.withAlphaComponent(isDark ? 0.14 : 0.12).cgColor
        if !isUnlocked {
            hintLabel.textColor = isDark
                ? NSColor(calibratedRed: 0.48, green: 0.82, blue: 1.0, alpha: 0.95)
                : NSColor.systemBlue
        }
    }

    private func shakeCard() {
        let anim = CAKeyframeAnimation(keyPath: "transform.translation.x")
        anim.values = [0, -5, 5, -4, 4, 0]
        anim.duration = 0.28
        cardGlass.layer?.add(anim, forKey: "shake")
    }

    func configure(forBundleID bundleID: String) {
        self.targetBundleID = bundleID
        self.isUnlocked = false
        let name = MusicSourceRegistry.shared.displayName(forBundleID: bundleID)
        titleLabel.stringValue = "Enable Full Sync for \(name)"
        openBrowserBtn.title = "Open \(name)"
        statusLabel.isHidden = true
        recheckBtn.isEnabled = true

        if bundleID == "com.apple.Safari" || bundleID == "com.apple.SafariTechnologyPreview" {
            stepsLabel.stringValue =
                "1. Safari Settings (⌘,) › Advanced › ☑ Show features for web developers\n" +
                "2. Click the new Developer tab on the top bar of Safari Settings\n" +
                "3. Tick ☑ Allow JavaScript from Apple Events"
            hintLabel.stringValue = "● Live guide pinned — waiting for Safari (macOS requires 1-time tick)"
        } else {
            stepsLabel.stringValue =
                "1. Click View in \(name)'s top menu bar\n" +
                "2. Hover Developer › tick ✓ Allow JavaScript from Apple Events\n" +
                "3. Done — progress bar, click-to-seek & live lyrics unlock instantly"
            hintLabel.stringValue = "● Live guide pinned — waiting for \(name) (auto-closes when enabled)"
        }
        startAutoCheckLoop()
    }

    private func startAutoCheckLoop() {
        stopAutoCheck()
        let t = Timer.scheduledTimer(withTimeInterval: 1.8, repeats: true) { [weak self] _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.performCheck(manual: false)
                }
            }
        }
        autoCheckTimer = t
        RunLoop.main.add(t, forMode: .common)
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func scrollWheel(with event: NSEvent) {}

    @objc private func laterTapped() {
        stopAutoCheck()
        onDismiss?()
    }

    @objc private func openBrowserTapped() {
        onOpenBrowser?()
    }

    @objc private func recheckTapped() {
        performCheck(manual: true)
    }

    private func performCheck(manual: Bool) {
        guard !isChecking, !isUnlocked else { return }
        isChecking = true
        let isDark = isDarkAppearance
        if manual {
            recheckBtn.isEnabled = false
            statusLabel.isHidden = false
            statusLabel.textColor = HUDDesignTokens.primaryInk(isDark: isDark, alpha: 0.75)
            statusLabel.stringValue = "Checking browser connection..."
        }

        let bid = targetBundleID
        Task { @MainActor [weak self] in
            let unlocked = await MusicIPCBridge.shared.retryBrowserSync(forBundleID: bid)
            guard let self else { return }
            self.isChecking = false
            self.recheckBtn.isEnabled = true
            let dark = self.isDarkAppearance
            if unlocked {
                self.isUnlocked = true
                self.stopAutoCheck()
                let okColor = dark ? NSColor(calibratedRed: 0.35, green: 0.92, blue: 0.55, alpha: 1.0) : NSColor.systemGreen
                self.hintLabel.textColor = okColor
                self.hintLabel.stringValue = "✓ Connected! Full Sync & Seeking Unlocked!"
                self.statusLabel.isHidden = false
                self.statusLabel.textColor = okColor
                self.statusLabel.stringValue = "✓ Full Sync & Seeking Enabled!"
                NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.85) { [weak self] in
                    self?.onSyncUnlocked?()
                }
            } else if manual {
                self.statusLabel.isHidden = false
                self.statusLabel.textColor = dark ? NSColor(calibratedRed: 1.0, green: 0.72, blue: 0.35, alpha: 1.0) : NSColor.systemOrange
                self.statusLabel.stringValue = "Not enabled yet — tick the checkbox above; this card detects it automatically."
                self.shakeCard()
            }
        }
    }
}

// MARK: - Native AppKit Software Update Modal Overlay

@MainActor
private final class HUDUpdateModalOverlay: NSView {
    private var cardGlass: AdaptiveGlassSurfaceView!
    private let titleLabel = NSTextField(labelWithString: "Software Update")
    private let versionPillLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let closeBtn = NSButton(frame: .zero)
    private let notesScroll = NSScrollView()
    private let notesTextView = NSTextView()
    private let progressContainer = NSView()
    private let progressTitle = NSTextField(labelWithString: "Downloading update")
    private let progressPercent = NSTextField(labelWithString: "0%")
    private let progressTrack = CALayer()
    private let progressFill = CAGradientLayer()
    private let installingSpinner = NSProgressIndicator()
    private let installingLabel = NSTextField(labelWithString: "Restarting app in a moment...")
    private let laterButton = NSButton(title: "Later", target: nil, action: nil)
    private let updateNowButton = NSButton(title: "Update Now", target: nil, action: nil)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyAppearanceColors()
    }

    func refreshMaterial() {
        cardGlass.rebuildMaterialSurface()
        applyAppearanceColors()
    }

    func refreshTint() {
        cardGlass.refreshTintAndFrost()
        applyAppearanceColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearanceColors()
    }

    private func setup() {
        wantsLayer = true
        layer?.cornerRadius = HUDDesignTokens.panelCornerRadius
        layer?.cornerCurve = .continuous

        let cardW: CGFloat = 410
        let cardH: CGFloat = 200
        let cardR = HUDDesignTokens.modalCardCornerRadius
        let innerR = HUDDesignTokens.modalInnerBoxCornerRadius
        let cardFrame = NSRect(x: (bounds.width - cardW) / 2.0, y: (bounds.height - cardH) / 2.0, width: cardW, height: cardH)

        cardGlass = AdaptiveGlassSurfaceView(frame: cardFrame, cornerRadius: cardR, darkTintAlpha: 0.72, usesClearGlass: false)
        addSubview(cardGlass)
        let host = cardGlass.containerView

        let iconView = NSImageView(frame: NSRect(x: 16, y: cardH - 16 - 44, width: 44, height: 44))
        iconView.image = NSApp.applicationIconImage
        iconView.wantsLayer = true
        iconView.layer?.cornerRadius = innerR
        iconView.layer?.cornerCurve = .continuous
        iconView.layer?.masksToBounds = true
        host.addSubview(iconView)

        titleLabel.frame = NSRect(x: 72, y: cardH - 36, width: 130, height: 18)
        titleLabel.font = NSFont.systemFont(ofSize: 13.5, weight: .bold)
        host.addSubview(titleLabel)

        versionPillLabel.frame = NSRect(x: 206, y: cardH - 36, width: 64, height: 17)
        versionPillLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
        versionPillLabel.alignment = .center
        versionPillLabel.wantsLayer = true
        versionPillLabel.layer?.cornerRadius = 8.5
        host.addSubview(versionPillLabel)

        subtitleLabel.frame = NSRect(x: 72, y: cardH - 56, width: 295, height: 15)
        subtitleLabel.font = NSFont.systemFont(ofSize: 11)
        subtitleLabel.lineBreakMode = .byTruncatingTail
        host.addSubview(subtitleLabel)

        closeBtn.frame = NSRect(x: cardW - 36, y: cardH - 36, width: 20, height: 20)
        closeBtn.isBordered = false
        closeBtn.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Dismiss")
        closeBtn.imageScaling = .scaleProportionallyDown
        closeBtn.target = self
        closeBtn.action = #selector(dismissTapped)
        host.addSubview(closeBtn)

        notesScroll.frame = NSRect(x: 16, y: 54, width: cardW - 32, height: 74)
        notesScroll.hasVerticalScroller = true
        notesScroll.hasHorizontalScroller = false
        notesScroll.autohidesScrollers = true
        notesScroll.drawsBackground = true
        notesScroll.wantsLayer = true
        notesScroll.layer?.cornerRadius = innerR
        notesScroll.layer?.cornerCurve = .continuous
        notesScroll.layer?.borderWidth = 0.5

        let contentSize = notesScroll.contentSize
        notesTextView.frame = NSRect(origin: .zero, size: contentSize)
        notesTextView.minSize = NSSize(width: 0, height: contentSize.height)
        notesTextView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        notesTextView.isVerticallyResizable = true
        notesTextView.isHorizontallyResizable = false
        notesTextView.autoresizingMask = [.width]
        notesTextView.textContainer?.containerSize = NSSize(width: contentSize.width, height: CGFloat.greatestFiniteMagnitude)
        notesTextView.textContainer?.widthTracksTextView = true
        notesTextView.isEditable = false
        notesTextView.isSelectable = true
        notesTextView.drawsBackground = false
        notesTextView.font = NSFont.systemFont(ofSize: 11)
        notesTextView.textContainerInset = NSSize(width: 6, height: 6)
        notesScroll.documentView = notesTextView
        host.addSubview(notesScroll)

        progressContainer.frame = NSRect(x: 16, y: 54, width: cardW - 32, height: 54)
        progressContainer.wantsLayer = true
        progressContainer.layer?.cornerRadius = innerR
        progressContainer.layer?.cornerCurve = .continuous
        progressTitle.frame = NSRect(x: 12, y: 28, width: 200, height: 16)
        progressTitle.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        progressPercent.frame = NSRect(x: cardW - 104, y: 28, width: 60, height: 16)
        progressPercent.alignment = .right
        progressPercent.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        progressTrack.frame = CGRect(x: 12, y: 12, width: cardW - 56, height: 6)
        progressTrack.cornerRadius = 3
        progressFill.frame = CGRect(x: 0, y: 0, width: 6, height: 6)
        progressFill.cornerRadius = 3
        progressFill.colors = [
            NSColor(calibratedRed: 0.1, green: 0.6, blue: 1.0, alpha: 1.0).cgColor,
            NSColor(calibratedRed: 0.35, green: 0.85, blue: 1.0, alpha: 1.0).cgColor
        ]
        progressFill.startPoint = CGPoint(x: 0, y: 0.5)
        progressFill.endPoint = CGPoint(x: 1, y: 0.5)
        progressTrack.addSublayer(progressFill)
        progressContainer.layer?.addSublayer(progressTrack)
        progressContainer.addSubview(progressTitle)
        progressContainer.addSubview(progressPercent)
        progressContainer.isHidden = true
        host.addSubview(progressContainer)

        installingSpinner.style = .spinning
        installingSpinner.controlSize = .small
        installingSpinner.frame = NSRect(x: 115, y: 74, width: 16, height: 16)
        installingSpinner.isHidden = true
        installingLabel.frame = NSRect(x: 138, y: 73, width: 220, height: 18)
        installingLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        installingLabel.isHidden = true
        host.addSubview(installingSpinner)
        host.addSubview(installingLabel)

        laterButton.frame = NSRect(x: 16, y: 14, width: 78, height: 28)
        laterButton.bezelStyle = .rounded
        laterButton.target = self
        laterButton.action = #selector(laterOrCancelTapped)
        host.addSubview(laterButton)

        updateNowButton.frame = NSRect(x: cardW - 122, y: 14, width: 106, height: 28)
        updateNowButton.bezelStyle = .rounded
        updateNowButton.keyEquivalent = "\r"
        updateNowButton.target = self
        updateNowButton.action = #selector(updateNowTapped)
        host.addSubview(updateNowButton)

        applyAppearanceColors()
    }

    private func applyAppearanceColors() {
        let isDark = isDarkAppearance
        let ink = HUDDesignTokens.primaryInk(isDark: isDark, alpha: 1.0)
        layer?.backgroundColor = NSColor.black.withAlphaComponent(isDark ? 0.35 : 0.14).cgColor
        titleLabel.textColor = ink
        versionPillLabel.textColor = isDark ? NSColor(calibratedRed: 0.4, green: 0.8, blue: 1.0, alpha: 1.0) : NSColor.systemBlue
        versionPillLabel.layer?.backgroundColor = NSColor.systemBlue.withAlphaComponent(isDark ? 0.22 : 0.14).cgColor
        subtitleLabel.textColor = ink.withAlphaComponent(0.72)
        closeBtn.contentTintColor = ink.withAlphaComponent(0.75)
        notesScroll.backgroundColor = ink.withAlphaComponent(isDark ? 0.08 : 0.05)
        notesScroll.layer?.borderColor = ink.withAlphaComponent(0.12).cgColor
        notesTextView.textColor = ink.withAlphaComponent(0.88)
        progressContainer.layer?.backgroundColor = ink.withAlphaComponent(isDark ? 0.08 : 0.05).cgColor
        progressTitle.textColor = ink.withAlphaComponent(0.82)
        progressPercent.textColor = ink
        progressTrack.backgroundColor = ink.withAlphaComponent(0.15).cgColor
        installingLabel.textColor = ink.withAlphaComponent(0.85)
    }

    func refreshState() {
        let eng = LyricsCoreEngine.shared
        switch eng.updateState {
        case .updateAvailable(let ver, let notes, _):
            versionPillLabel.isHidden = false
            versionPillLabel.stringValue = "v\(ver)"
            subtitleLabel.stringValue = "Lyrics Menu Bar \(ver) is available (Current: v\(eng.currentVersion))"
            notesTextView.string = notes
            notesScroll.isHidden = false
            progressContainer.isHidden = true
            installingSpinner.isHidden = true
            installingSpinner.stopAnimation(nil)
            installingLabel.isHidden = true
            closeBtn.isHidden = false
            closeBtn.isEnabled = true
            laterButton.isHidden = false
            laterButton.title = "Later"
            updateNowButton.isHidden = false

        case .downloading(let progress):
            versionPillLabel.isHidden = versionPillLabel.stringValue.isEmpty
            notesScroll.isHidden = true
            progressContainer.isHidden = false
            installingSpinner.isHidden = true
            installingSpinner.stopAnimation(nil)
            installingLabel.isHidden = true
            closeBtn.isHidden = true
            closeBtn.isEnabled = false
            subtitleLabel.stringValue = "Downloading package from GitHub Releases..."
            progressPercent.stringValue = "\(Int(progress * 100))%"
            let maxW = progressTrack.bounds.width
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            progressFill.frame = CGRect(x: 0, y: 0, width: max(6.0, maxW * CGFloat(progress)), height: 6)
            CATransaction.commit()
            laterButton.isHidden = false
            laterButton.title = "Cancel"
            updateNowButton.isHidden = true

        case .installing:
            notesScroll.isHidden = true
            progressContainer.isHidden = true
            installingSpinner.isHidden = false
            installingSpinner.startAnimation(nil)
            installingLabel.isHidden = false
            closeBtn.isHidden = true
            closeBtn.isEnabled = false
            subtitleLabel.stringValue = "Verifying package and relaunching application..."
            laterButton.isHidden = true
            updateNowButton.isHidden = true

        case .failed(let err):
            versionPillLabel.isHidden = true
            notesScroll.isHidden = false
            notesTextView.string = err
            progressContainer.isHidden = true
            installingSpinner.isHidden = true
            installingSpinner.stopAnimation(nil)
            installingLabel.isHidden = true
            closeBtn.isHidden = false
            closeBtn.isEnabled = true
            subtitleLabel.stringValue = "Update failed"
            laterButton.isHidden = false
            laterButton.title = "Close"
            updateNowButton.isHidden = true

        default:
            break
        }
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func scrollWheel(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if cardGlass.frame.contains(pt), !notesScroll.isHidden {
            notesScroll.scrollWheel(with: event)
        }
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if !cardGlass.frame.contains(pt) {
            switch LyricsCoreEngine.shared.updateState {
            case .downloading, .installing:
                return
            default:
                LyricsCoreEngine.shared.dismissUpdateModal()
            }
        }
    }

    @objc private func dismissTapped() { LyricsCoreEngine.shared.dismissUpdateModal() }

    @objc private func laterOrCancelTapped() {
        if case .downloading = LyricsCoreEngine.shared.updateState {
            LyricsCoreEngine.shared.cancelUpdateDownload()
        } else {
            LyricsCoreEngine.shared.dismissUpdateModal()
        }
    }

    @objc private func updateNowTapped() { LyricsCoreEngine.shared.startDownloadAndInstall() }
}

// MARK: - Main Zero-SwiftUI HUD Content View (480 x 240 — Apple HIG Left-Column Reflow)

@MainActor
final class HUDContentView: NSView {
    // Apple-HIG 480x240 Symmetric Grid:
    // • Uniform 14pt outer inset on all 4 edges (Top=14, Left=14, Right=14, Optical Bottom=14)
    // • Exact 1:2 split: Left Zone 160pt (14 inset + 124 rail + 22 gutter) | Right Zone 320pt (306 lyrics + 14 inset)
    // • Single flush vertical rail (x = 14...138, width = 124, center = 76) shared by Art, Title/Artist, Scrubber & mirrored Transport
    // • Concentric corners: panel (26pt) - inset (14pt) = album art (12pt)
    let lyricsView = HUDLyricsView(frame: NSRect(x: 160, y: 14, width: 306, height: 212))

    private let artButton = ClickableAreaView(frame: NSRect(x: 14, y: 102, width: 124, height: 124))
    private let artContentLayer = CALayer()
    private let artImageLayer = CALayer()
    private let artPlaceholderLayer = CALayer()
    private let artPlaceholderGrad = CAGradientLayer()
    private let artSymbolLayer = CALayer()
    // Inset cleanly 6pt inside bottom-right of album art so the 124x124 squircle silhouette stays unbroken
    private let sourceBadgeView = NSImageView(frame: NSRect(x: 112, y: 108, width: 20, height: 20))

    private let trackInfoButton = ClickableAreaView(frame: NSRect(x: 14, y: 66, width: 124, height: 28))
    private let titleLabel = NSTextField(labelWithString: "No Music Playing")
    private let artistLabel = NSTextField(labelWithString: "Open any music app")

    private let scrubber = HUDTimelineScrubber(frame: NSRect(x: 14, y: 40, width: 124, height: 20))

    // Exact mirror symmetry around x = 76 (prev left inset = 10pt from 14, next right inset = 10pt from 138)
    private let prevBtn = TactileCircleButton(frame: NSRect(x: 24, y: 10, width: 26, height: 26), symbolName: "backward.fill", iconSize: 13)
    private let playPauseBtn = TactileCircleButton(frame: NSRect(x: 62, y: 9, width: 28, height: 28), symbolName: "play.fill", iconSize: 15)
    private let nextBtn = TactileCircleButton(frame: NSRect(x: 102, y: 10, width: 26, height: 26), symbolName: "forward.fill", iconSize: 13)

    // Auto-Fading Top-Right Controls: [Pin] [Settings] [Close] — closeBtn top-right sits at exact (466, 226) = 14pt Top & Right
    private let topControlsContainer = FadeablePassthroughView(frame: NSRect(x: 366, y: 194, width: 106, height: 38))
    private let topControlsButtonsHost = NSView(frame: NSRect(x: 0, y: 0, width: 106, height: 38))
    private var topControlsGlassBatcher: NSView?
    private var renderedTopControlsLiquidMode: Bool?
    private let pinBtn = GlassIconCircleButton(frame: NSRect(x: 6, y: 6, width: 26, height: 26), symbolName: "pin", pointSize: 11, weight: .semibold)
    private let settingsBtn = GlassIconCircleButton(frame: NSRect(x: 40, y: 6, width: 26, height: 26), symbolName: "ellipsis", pointSize: 12, weight: .bold)
    private let closeBtn = GlassIconCircleButton(frame: NSRect(x: 74, y: 6, width: 26, height: 26), symbolName: "chevron.up", pointSize: 10, weight: .bold)

    // Quick Lyrics Offset Pill — flush with lyrics left (160) & panel top horizon (226)
    private let offsetPill = AdaptiveGlassSurfaceView(frame: NSRect(x: 160, y: 206, width: 84, height: 20), cornerRadius: 10, darkTintAlpha: 0.34, usesClearGlass: true)
    private let offsetMinusBtn = NSButton(frame: NSRect(x: 2, y: 0, width: 20, height: 20))
    private let offsetValueBtn = NSButton(frame: NSRect(x: 22, y: 0, width: 40, height: 20))
    private let offsetPlusBtn = NSButton(frame: NSRect(x: 62, y: 0, width: 20, height: 20))

    // Non-Blocking Liquid Glass Micro-Toast — centered cleanly over right lyrics column
    private let toastView = AdaptiveGlassSurfaceView(frame: NSRect(x: 208, y: 14, width: 210, height: 24), cornerRadius: 12, darkTintAlpha: 0.52, usesClearGlass: false)
    private let toastLabel = NSTextField(labelWithString: "")
    private var toastTimer: Timer?
    private var lastControlsFadeReschedule: CFTimeInterval = 0

    private var hudTrackingAreaRef: NSTrackingArea?
    private var controlsFadeTimer: Timer?
    private var isTopControlsVisible: Bool = false
    private var isPinned: Bool = false

    private var updateModal: HUDUpdateModalOverlay?
    private var browserSyncModal: HUDBrowserSyncOverlay?
    private var lastArtworkRevision = -1
    private var lastIsPlaying = false
    private var lastSourceBadgeID = ""
    private var hasInitializedPlayState = false

    var hasActiveModal: Bool {
        updateModal != nil || browserSyncModal != nil
    }

    var onTogglePin: (() -> Void)?
    var onTemporaryPinForSetup: (() -> Void)?

    override var mouseDownCanMoveWindow: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    private func setup() {
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        let modalCheck: () -> Bool = { [weak self] in self?.hasActiveModal ?? false }

        // 1. Left Column: Album Art (100 x 100) + Source App Badge
        artButton.wantsLayer = true
        artButton.layer?.masksToBounds = false
        artButton.isOverlayBlocking = modalCheck

        let artR = HUDDesignTokens.albumArtCornerRadius
        artContentLayer.bounds = artButton.bounds
        artContentLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        artContentLayer.position = CGPoint(x: artButton.bounds.width / 2.0, y: artButton.bounds.height / 2.0)
        artContentLayer.cornerRadius = artR
        artContentLayer.cornerCurve = .continuous
        artContentLayer.masksToBounds = true
        artContentLayer.borderWidth = 0.75
        artButton.layer?.shadowColor = NSColor.black.cgColor
        artButton.layer?.shadowOpacity = 0.28
        artButton.layer?.shadowRadius = 7.0
        artButton.layer?.shadowOffset = CGSize(width: 0, height: -3)
        artButton.layer?.shadowPath = CGPath(roundedRect: artButton.bounds, cornerWidth: artR, cornerHeight: artR, transform: nil)
        artButton.layer?.addSublayer(artContentLayer)

        artPlaceholderGrad.frame = artButton.bounds
        artPlaceholderGrad.startPoint = CGPoint(x: 0, y: 1)
        artPlaceholderGrad.endPoint = CGPoint(x: 1, y: 0)
        artPlaceholderLayer.frame = artButton.bounds
        artPlaceholderLayer.addSublayer(artPlaceholderGrad)

        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        artSymbolLayer.frame = artButton.bounds
        artSymbolLayer.contentsGravity = .resizeAspect
        artSymbolLayer.contentsScale = scale
        artSymbolLayer.contents = rasterizeRetinaSymbol(
            "play.fill",
            pointSize: 32,
            weight: .regular,
            color: NSColor.white.withAlphaComponent(0.45),
            canvasSize: artButton.bounds.size,
            scale: scale
        )
        artPlaceholderLayer.addSublayer(artSymbolLayer)
        artContentLayer.addSublayer(artPlaceholderLayer)

        artImageLayer.frame = artButton.bounds
        artImageLayer.contentsGravity = .resizeAspectFill
        artImageLayer.contentsScale = scale
        artImageLayer.isHidden = true
        artContentLayer.addSublayer(artImageLayer)
        addSubview(artButton)

        // Active Source App Badge pinned to bottom-right corner of Album Art
        sourceBadgeView.wantsLayer = true
        sourceBadgeView.imageScaling = .scaleProportionallyUpOrDown
        sourceBadgeView.layer?.cornerRadius = HUDDesignTokens.sourceBadgeCornerRadius
        sourceBadgeView.layer?.cornerCurve = .continuous
        sourceBadgeView.layer?.masksToBounds = true
        sourceBadgeView.layer?.borderWidth = 1.5
        sourceBadgeView.layer?.borderColor = NSColor(white: 0.12, alpha: 0.92).cgColor
        sourceBadgeView.layer?.backgroundColor = NSColor(white: 0.14, alpha: 0.95).cgColor
        sourceBadgeView.isHidden = true
        addSubview(sourceBadgeView)

        // Clickable Track Info (flush with 124pt album art edges)
        trackInfoButton.isOverlayBlocking = modalCheck
        titleLabel.frame = NSRect(x: 0, y: 13, width: 124, height: 15)
        titleLabel.alignment = .center
        titleLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        titleLabel.textColor = .white
        titleLabel.lineBreakMode = .byTruncatingTail
        trackInfoButton.addSubview(titleLabel)

        artistLabel.frame = NSRect(x: 0, y: 0, width: 124, height: 13)
        artistLabel.alignment = .center
        artistLabel.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        artistLabel.textColor = NSColor.white.withAlphaComponent(0.70)
        artistLabel.lineBreakMode = .byTruncatingTail
        trackInfoButton.addSubview(artistLabel)
        addSubview(trackInfoButton)

        let hasTrackCheck: () -> Bool = { LyricsCoreEngine.shared.currentTrack != nil }
        artButton.isClickEnabled = hasTrackCheck
        artButton.onClick = { [weak self] in self?.handleActivateMusicApp() }
        trackInfoButton.isClickEnabled = hasTrackCheck
        trackInfoButton.onClick = { [weak self] in self?.handleActivateMusicApp() }

        // Interactive Timeline Scrubber
        scrubber.isOverlayBlocking = modalCheck
        scrubber.onCommitSeek = { [weak self] target in
            if !MusicIPCBridge.shared.seek(to: target) {
                self?.showToast("Seek unavailable for this player")
            }
        }
        scrubber.onEnableSyncTapped = { [weak self] in
            self?.showBrowserSyncSetup()
        }
        addSubview(scrubber)

        // Playback Controls
        prevBtn.isOverlayBlocking = modalCheck
        playPauseBtn.isOverlayBlocking = modalCheck
        nextBtn.isOverlayBlocking = modalCheck
        prevBtn.onClick = { MusicIPCBridge.shared.previousTrack() }
        playPauseBtn.onClick = { MusicIPCBridge.shared.playPause() }
        nextBtn.onClick = { MusicIPCBridge.shared.nextTrack() }
        addSubview(prevBtn)
        addSubview(playPauseBtn)
        addSubview(nextBtn)

        // 2. Right Column: Virtualized 60 FPS Lyrics Stream
        lyricsView.isOverlayBlocking = modalCheck
        lyricsView.onSeek = { _, line in
            let eng = LyricsCoreEngine.shared
            let seekTime = max(0, line.time - eng.lyricsOffset)
            if MusicIPCBridge.shared.seek(to: seekTime) {
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            }
        }
        lyricsView.onNonSeekableLineClick = { [weak self] _, line, optionHeld in
            guard let self else { return }
            let eng = LyricsCoreEngine.shared
            if optionHeld || !eng.activeCapabilities.contains(.requiresBrowserJS) {
                eng.syncLyricsToLine(line)
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                self.showToast("✓ Synced lyrics to this line")
            } else {
                self.showBrowserSyncSetup()
            }
        }
        lyricsView.onSyncToLine = { [weak self] line in
            let eng = LyricsCoreEngine.shared
            eng.syncLyricsToLine(line)
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            if eng.activeClockMode == .exact {
                let sign = eng.lyricsOffset >= 0 ? "+" : ""
                self?.showToast(String(format: "✓ Synced (%@%.1fs)", sign, eng.lyricsOffset))
            } else {
                self?.showToast("✓ Lyrics anchored to line")
            }
        }
        lyricsView.onCopiedText = { [weak self] msg in
            self?.showToast(msg)
        }
        addSubview(lyricsView)

        // 3. Quick Lyrics Offset Pill (top-left of lyrics column when offset != 0)
        offsetPill.isHidden = true

        for (btn, title, sel) in [
            (offsetMinusBtn, "−", #selector(offsetMinusTapped)),
            (offsetValueBtn, "0.0s", #selector(offsetResetTapped)),
            (offsetPlusBtn, "+", #selector(offsetPlusTapped))
        ] {
            btn.isBordered = false
            btn.title = title
            btn.font = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .semibold)
            btn.contentTintColor = NSColor.white.withAlphaComponent(0.92)
            btn.target = self
            btn.action = sel
            offsetPill.containerView.addSubview(btn)
        }
        addSubview(offsetPill)

        // 4. Top-Right Auto-Fade Controls: [Pin] [Settings] [Close]
        topControlsContainer.wantsLayer = true
        topControlsContainer.layer?.backgroundColor = NSColor.clear.cgColor
        topControlsContainer.alphaValue = 0.0
        topControlsContainer.isHidden = true

        let onBtnHover: (Bool) -> Void = { [weak self] hovering in
            guard let self else { return }
            if hovering {
                self.revealTopControls(scheduleFadeOut: false)
            } else {
                self.scheduleTopControlsFadeOut()
            }
        }
        pinBtn.isOverlayBlocking = modalCheck
        settingsBtn.isOverlayBlocking = modalCheck
        closeBtn.isOverlayBlocking = modalCheck
        pinBtn.onHoverChange = onBtnHover
        settingsBtn.onHoverChange = onBtnHover
        closeBtn.onHoverChange = onBtnHover

        pinBtn.toolTip = "Pin HUD Always on Top (P)"
        settingsBtn.toolTip = "Settings (⌘,)"
        closeBtn.toolTip = "Close HUD (Esc)"

        pinBtn.onClick = { [weak self] in self?.onTogglePin?() }
        settingsBtn.onClick = { [weak self] in
            guard let self else { return }
            self.controlsFadeTimer?.invalidate()
            self.controlsFadeTimer = nil
            SettingsMenuController.shared.showMenu(anchoredTo: self.settingsBtn)
            self.scheduleTopControlsFadeOut()
        }
        closeBtn.onClick = {
            NotificationCenter.default.post(name: Notification.Name("ClosePopover"), object: nil)
        }

        topControlsButtonsHost.wantsLayer = true
        topControlsButtonsHost.layer?.backgroundColor = NSColor.clear.cgColor
        topControlsButtonsHost.addSubview(pinBtn)
        topControlsButtonsHost.addSubview(settingsBtn)
        topControlsButtonsHost.addSubview(closeBtn)
        rebuildTopControlsBatcher()
        addSubview(topControlsContainer)

        // 5. Non-Blocking Micro-Toast
        toastView.alphaValue = 0.0
        toastView.isHidden = true
        toastLabel.frame = NSRect(x: 10, y: 4, width: 190, height: 15)
        toastLabel.font = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
        toastLabel.textColor = .white
        toastLabel.alignment = .center
        toastView.containerView.addSubview(toastLabel)
        addSubview(toastView)

        // Observe RustCore notifications
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(handleTrackChanged), name: LyricsCoreEngine.trackDidChangeNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleLyricsChanged), name: LyricsCoreEngine.lyricsDidChangeNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleArtworkChanged), name: LyricsCoreEngine.artworkDidChangeNotification, object: nil)
        nc.addObserver(self, selector: #selector(handlePlayStateChanged), name: LyricsCoreEngine.playStateDidChangeNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleUpdateStateChanged), name: LyricsCoreEngine.updateStateDidChangeNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleOffsetChanged), name: LyricsCoreEngine.lyricsOffsetDidChangeNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleCapabilitiesChanged), name: LyricsCoreEngine.capabilitiesDidChangeNotification, object: nil)

        applyAppearanceColors()
        refreshAll()
        refreshUpdateModal()
    }

    // MARK: - Hover Auto-Fade Controls & Pin State

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hudTrackingAreaRef { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hudTrackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard !hasActiveModal else { return }
        revealTopControls(scheduleFadeOut: true)
    }

    override func mouseMoved(with event: NSEvent) {
        guard !hasActiveModal else { return }
        let overBtn = pinBtn.isPointerInside || settingsBtn.isPointerInside || closeBtn.isPointerInside
        revealTopControls(scheduleFadeOut: !overBtn)
    }

    override func mouseExited(with event: NSEvent) {
        guard !SettingsMenuController.isPresentingModal else { return }
        fadeOutTopControls(duration: 0.30)
    }

    func revealTopControls(scheduleFadeOut: Bool = true) {
        controlsFadeTimer?.invalidate()
        controlsFadeTimer = nil
        topControlsContainer.isHidden = false
        if !isTopControlsVisible || topControlsContainer.alphaValue < 0.99 {
            isTopControlsVisible = true
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                topControlsContainer.animator().alphaValue = 1.0
                settingsBtn.animator().alphaValue = 1.0
                closeBtn.animator().alphaValue = 1.0
                pinBtn.animator().alphaValue = 1.0
            }
        }
        if scheduleFadeOut {
            scheduleTopControlsFadeOut()
        }
    }

    private func scheduleTopControlsFadeOut() {
        let now = CACurrentMediaTime()
        if controlsFadeTimer != nil && (now - lastControlsFadeReschedule) < 0.25 {
            return
        }
        lastControlsFadeReschedule = now
        controlsFadeTimer?.invalidate()
        let t = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: false) { [weak self] _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if self.pinBtn.isPointerInside || self.settingsBtn.isPointerInside || self.closeBtn.isPointerInside || SettingsMenuController.isPresentingModal {
                        return
                    }
                    self.fadeOutTopControls(duration: 0.45)
                }
            }
        }
        controlsFadeTimer = t
        RunLoop.main.add(t, forMode: .common)
    }

    private func fadeOutTopControls(duration: TimeInterval) {
        controlsFadeTimer?.invalidate()
        controlsFadeTimer = nil
        isTopControlsVisible = false
        let pinnedNow = isPinned
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = duration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            if pinnedNow {
                // Keep subtle Pin indicator visible when pinned while Settings/Close vanish
                topControlsContainer.isHidden = false
                topControlsContainer.animator().alphaValue = 1.0
                pinBtn.animator().alphaValue = 0.50
                settingsBtn.animator().alphaValue = 0.0
                closeBtn.animator().alphaValue = 0.0
            } else {
                topControlsContainer.animator().alphaValue = 0.0
            }
        }, completionHandler: {
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !self.isTopControlsVisible && !self.isPinned && self.topControlsContainer.alphaValue < 0.05 {
                    self.topControlsContainer.isHidden = true
                }
            }
        })
    }

    func resetTopControlsVisibility() {
        controlsFadeTimer?.invalidate()
        controlsFadeTimer = nil
        isTopControlsVisible = false
        if isPinned {
            topControlsContainer.isHidden = false
            topControlsContainer.alphaValue = 1.0
            pinBtn.alphaValue = 0.50
            settingsBtn.alphaValue = 0.0
            closeBtn.alphaValue = 0.0
        } else {
            topControlsContainer.alphaValue = 0.0
            topControlsContainer.isHidden = true
        }
    }

    func setPinnedUI(_ pinned: Bool) {
        self.isPinned = pinned
        pinBtn.setSymbol(
            pinned ? "pin.fill" : "pin",
            tint: pinned ? NSColor.controlAccentColor : nil,
            activeBorder: pinned
        )
        if !isTopControlsVisible {
            fadeOutTopControls(duration: 0.20)
        }
        if pinned {
            showToast("Pinned Always on Top (Drag to move)")
        } else {
            showToast("HUD Unpinned")
        }
    }

    func pulsePlayPauseButton() {
        playPauseBtn.pulse()
    }

    func openSettingsMenu() {
        revealTopControls(scheduleFadeOut: false)
        SettingsMenuController.shared.showMenu(anchoredTo: settingsBtn)
        scheduleTopControlsFadeOut()
    }

    func showToast(_ message: String, duration: TimeInterval = 1.6) {
        toastTimer?.invalidate()
        toastLabel.stringValue = message
        toastView.isHidden = false
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            toastView.animator().alphaValue = 1.0
        }
        let t = Timer.scheduledTimer(withTimeInterval: duration, repeats: false) { [weak self] _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    NSAnimationContext.runAnimationGroup({ ctx in
                        ctx.duration = 0.28
                        self.toastView.animator().alphaValue = 0.0
                    }, completionHandler: {
                        Task { @MainActor [weak self] in
                            if (self?.toastView.alphaValue ?? 0) < 0.05 {
                                self?.toastView.isHidden = true
                            }
                        }
                    })
                }
            }
        }
        toastTimer = t
        RunLoop.main.add(t, forMode: .common)
    }

    // MARK: - Browser Sync Onboarding Modal

    var isShowingBrowserSyncModal: Bool { browserSyncModal != nil }
    var onBrowserSyncModalVisibilityChanged: ((Bool) -> Void)?

    func showBrowserSyncSetup(forBundleID bundleID: String? = nil) {
        let bid = bundleID ?? LyricsCoreEngine.shared.activeSourceID
        if browserSyncModal == nil {
            let overlay = HUDBrowserSyncOverlay(frame: bounds)
            overlay.onDismiss = { [weak self] in self?.dismissBrowserSyncModal() }
            overlay.onOpenBrowser = { [weak self] in
                self?.onTemporaryPinForSetup?()
                MusicIPCBridge.shared.activateMusicApp()
            }
            overlay.onSyncUnlocked = { [weak self] in
                self?.dismissBrowserSyncModal()
                self?.showToast("✓ Full Sync & Seeking Ready")
            }
            addSubview(overlay, positioned: .below, relativeTo: toastView)
            browserSyncModal = overlay
        }
        browserSyncModal?.configure(forBundleID: bid)
        onBrowserSyncModalVisibilityChanged?(true)
    }

    func dismissBrowserSyncModal() {
        browserSyncModal?.stopAutoCheck()
        browserSyncModal?.removeFromSuperview()
        browserSyncModal = nil
        onBrowserSyncModalVisibilityChanged?(false)
    }

    func dismissActiveModalIfAny() -> Bool {
        if browserSyncModal != nil {
            dismissBrowserSyncModal()
            return true
        }
        if updateModal != nil {
            switch LyricsCoreEngine.shared.updateState {
            case .downloading, .installing:
                return true
            default:
                LyricsCoreEngine.shared.dismissUpdateModal()
                return true
            }
        }
        return false
    }

    // MARK: - Offset Controls

    @objc private func offsetMinusTapped() {
        LyricsCoreEngine.shared.adjustLyricsOffset(by: -0.5)
        let v = LyricsCoreEngine.shared.lyricsOffset
        showToast(String(format: "Lyrics Offset %@%.1fs", v >= 0 ? "+" : "", v))
    }

    @objc private func offsetPlusTapped() {
        LyricsCoreEngine.shared.adjustLyricsOffset(by: 0.5)
        let v = LyricsCoreEngine.shared.lyricsOffset
        showToast(String(format: "Lyrics Offset %@%.1fs", v >= 0 ? "+" : "", v))
    }

    @objc private func offsetResetTapped() {
        LyricsCoreEngine.shared.setLyricsOffset(0.0)
        showToast("Lyrics Offset Reset (0.0s)")
    }

    private func refreshOffsetPill() {
        let offset = LyricsCoreEngine.shared.lyricsOffset
        if abs(offset) >= 0.05 && LyricsCoreEngine.shared.currentTrack != nil {
            let sign = offset > 0 ? "+" : ""
            offsetValueBtn.title = String(format: "%@%.1fs", sign, offset)
            offsetPill.isHidden = false
        } else {
            offsetPill.isHidden = true
        }
    }

    // MARK: - Event Handlers & 60 FPS Scrubber Tick

    @objc private func handleTrackChanged() { refreshAll() }
    @objc private func handleLyricsChanged() { lyricsView.invalidateLyricsAndScrollReset(); tickScrubberNow() }
    @objc private func handleArtworkChanged() { refreshArtwork() }
    @objc private func handlePlayStateChanged() { refreshPlayState() }
    @objc private func handleUpdateStateChanged() { refreshUpdateModal() }
    @objc private func handleOffsetChanged() { refreshOffsetPill() }
    @objc private func handleCapabilitiesChanged() { tickScrubberNow() }
    @objc private func handleOpenBrowserSync() { showBrowserSyncSetup() }

    @objc private func handleActivateMusicApp() {
        MusicIPCBridge.shared.activateMusicApp()
        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
    }

    private func rebuildTopControlsBatcher(force: Bool = false) {
        let targetLiquid = HUDDesignTokens.isLiquidGlassActive
        if !force && renderedTopControlsLiquidMode == targetLiquid {
            return
        }
        renderedTopControlsLiquidMode = targetLiquid

        // CRITICAL: Detach contentView BEFORE removing NSGlassEffectContainerView and restore tAMIC = true!
        if #available(macOS 26.0, *), let batcher = topControlsGlassBatcher as? NSGlassEffectContainerView {
            batcher.contentView = nil
        }
        topControlsButtonsHost.removeFromSuperview()
        topControlsGlassBatcher?.removeFromSuperview()
        topControlsGlassBatcher = nil

        restoreFrameBasedHost(topControlsButtonsHost, frame: topControlsContainer.bounds)

        if #available(macOS 26.0, *), targetLiquid {
            let batcher = ClickSafeGlassContainerView(frame: topControlsContainer.bounds)
            batcher.autoresizingMask = [.width, .height]
            batcher.spacing = 8.0
            batcher.contentView = topControlsButtonsHost
            topControlsContainer.addSubview(batcher)
            topControlsGlassBatcher = batcher
        } else {
            topControlsContainer.addSubview(topControlsButtonsHost)
        }
        topControlsContainer.needsLayout = true
        topControlsContainer.layoutSubtreeIfNeeded()
    }

    /// Full material rebuild called ONLY when Liquid Glass <-> Lightweight mode actually changes.
    func refreshGlassAppearance() {
        let artR = HUDDesignTokens.albumArtCornerRadius
        artContentLayer.cornerRadius = artR
        artButton.layer?.shadowPath = CGPath(roundedRect: artButton.bounds, cornerWidth: artR, cornerHeight: artR, transform: nil)
        sourceBadgeView.layer?.cornerRadius = HUDDesignTokens.sourceBadgeCornerRadius
        pinBtn.refreshMaterial()
        settingsBtn.refreshMaterial()
        closeBtn.refreshMaterial()
        rebuildTopControlsBatcher()
        offsetPill.rebuildMaterialSurface()
        toastView.rebuildMaterialSurface()
        browserSyncModal?.refreshMaterial()
        updateModal?.refreshMaterial()
        applyAppearanceColors()
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    /// Zero-teardown live update for Dark/Light Mode, Frost Level, Glass Style, and HUD Open.
    func refreshSurfaceTintsOnly() {
        pinBtn.refreshTintOnly()
        settingsBtn.refreshTintOnly()
        closeBtn.refreshTintOnly()
        offsetPill.refreshTintAndFrost()
        toastView.refreshTintAndFrost()
        browserSyncModal?.refreshTint()
        updateModal?.refreshTint()
        applyAppearanceColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearanceColors()
        refreshBackingScaleTextures()
    }

    private func applyAppearanceColors() {
        let isDark = isDarkAppearance
        let ink = HUDDesignTokens.primaryInk(isDark: isDark, alpha: 1.0)
        let sec = HUDDesignTokens.secondaryInk(isDark: isDark, alpha: 0.72)
        titleLabel.textColor = ink
        artistLabel.textColor = sec
        toastLabel.textColor = ink
        for btn in [offsetMinusBtn, offsetValueBtn, offsetPlusBtn] {
            btn.contentTintColor = ink.withAlphaComponent(0.92)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        artContentLayer.borderColor = isDark
            ? NSColor.white.withAlphaComponent(0.20).cgColor
            : NSColor.black.withAlphaComponent(0.10).cgColor
        artPlaceholderGrad.colors = [
            ink.withAlphaComponent(isDark ? 0.08 : 0.06).cgColor,
            ink.withAlphaComponent(isDark ? 0.03 : 0.02).cgColor
        ]
        sourceBadgeView.layer?.borderColor = (isDark ? NSColor(white: 0.14, alpha: 0.92) : NSColor(white: 0.96, alpha: 0.95)).cgColor
        sourceBadgeView.layer?.backgroundColor = (isDark ? NSColor(white: 0.16, alpha: 0.95) : NSColor(white: 0.98, alpha: 0.96)).cgColor
        CATransaction.commit()
    }

    func tickScrubberNow() {
        let eng = LyricsCoreEngine.shared
        scrubber.update(
            currentTime: eng.currentTime(),
            duration: eng.effectiveDuration(),
            capabilities: eng.activeCapabilities,
            clockMode: eng.activeClockMode,
            hasTrack: eng.currentTrack != nil
        )
    }

    func refreshAll() {
        let eng = LyricsCoreEngine.shared
        if let track = eng.currentTrack {
            titleLabel.stringValue = track.name
            artistLabel.stringValue = track.artist.isEmpty ? track.sourceDisplayName : track.artist
            let appLabel = track.sourceDisplayName
            let tip = "\(track.name) — \(track.artist.isEmpty ? appLabel : track.artist)\nClick to open in \(appLabel)"
            artButton.toolTip = tip
            trackInfoButton.toolTip = tip
            refreshSourceBadge(bundleID: track.sourceID)
        } else {
            titleLabel.stringValue = "No Music Playing"
            artistLabel.stringValue = "Open any music app"
            artButton.toolTip = nil
            trackInfoButton.toolTip = nil
            sourceBadgeView.isHidden = true
            lastSourceBadgeID = ""
        }
        refreshArtwork()
        refreshPlayState()
        refreshOffsetPill()
        tickScrubberNow()
        lyricsView.invalidateLyricsAndScrollReset()
    }

    private func refreshSourceBadge(bundleID: String) {
        guard bundleID != lastSourceBadgeID else { return }
        lastSourceBadgeID = bundleID
        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            let icon = NSWorkspace.shared.icon(forFile: appURL.path)
            icon.size = NSSize(width: 20, height: 20)
            sourceBadgeView.image = icon
            sourceBadgeView.isHidden = false
        } else {
            sourceBadgeView.isHidden = true
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyAppearanceColors()
        refreshBackingScaleTextures()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        refreshBackingScaleTextures()
    }

    private func refreshBackingScaleTextures() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        artSymbolLayer.contentsScale = scale
        artImageLayer.contentsScale = scale
        artSymbolLayer.contents = rasterizeRetinaSymbol(
            "play.fill",
            pointSize: 32,
            weight: .regular,
            color: HUDDesignTokens.primaryInk(isDark: isDarkAppearance, alpha: 0.42),
            canvasSize: artButton.bounds.size,
            scale: scale
        )
    }

    private func refreshArtwork() {
        let eng = LyricsCoreEngine.shared
        guard lastArtworkRevision != eng.artworkRevision else { return }
        lastArtworkRevision = eng.artworkRevision

        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let img = eng.artworkImage {
            artImageLayer.contents = img.cgImage(forProposedRect: nil, context: nil, hints: nil) ?? img
            artImageLayer.contentsScale = scale
            artImageLayer.isHidden = false
            artPlaceholderLayer.isHidden = true
        } else {
            artImageLayer.contents = nil
            artImageLayer.isHidden = true
            artPlaceholderLayer.isHidden = false
        }
        CATransaction.commit()
    }

    private func refreshPlayState() {
        let playing = LyricsCoreEngine.shared.isPlaying
        let animate = hasInitializedPlayState
        guard !hasInitializedPlayState || playing != lastIsPlaying else { return }
        hasInitializedPlayState = true
        lastIsPlaying = playing
        playPauseBtn.updateSymbol(playing ? "pause.fill" : "play.fill")

        let targetScale: CGFloat = playing ? 1.0 : 0.93
        let toTransform = CATransform3DMakeScale(targetScale, targetScale, 1.0)
        if !animate {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            artContentLayer.transform = toTransform
            CATransaction.commit()
            return
        }
        if AppPerformance.isUltraLightMode {
            let anim = CABasicAnimation(keyPath: "transform")
            anim.duration = 0.22
            anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
            anim.fromValue = artContentLayer.presentation()?.transform ?? artContentLayer.transform
            anim.toValue = toTransform
            artContentLayer.transform = toTransform
            artContentLayer.add(anim, forKey: "artScale")
        } else {
            let spring = CASpringAnimation(keyPath: "transform")
            spring.mass = 1.0
            spring.stiffness = 220
            spring.damping = 24
            spring.fromValue = artContentLayer.presentation()?.transform ?? artContentLayer.transform
            spring.toValue = toTransform
            spring.duration = spring.settlingDuration
            artContentLayer.transform = toTransform
            artContentLayer.add(spring, forKey: "artScale")
        }
    }

    private func refreshUpdateModal() {
        let eng = LyricsCoreEngine.shared
        settingsBtn.setShowBadge(eng.hasUpdate)

        if eng.showUpdateModal {
            if updateModal == nil {
                let overlay = HUDUpdateModalOverlay(frame: bounds)
                addSubview(overlay, positioned: .below, relativeTo: toastView)
                updateModal = overlay
            }
            updateModal?.refreshState()
        } else {
            updateModal?.removeFromSuperview()
            updateModal = nil
        }
    }
}
