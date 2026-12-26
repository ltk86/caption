import AppKit

final class OverlayPanel: NSPanel {
    static let frameAutosaveKey = "CaptionOverlayWindowFrame"

    let overlayView: OverlayContentView

    init() {
        let initialRect = NSRect(x: 200, y: 120, width: 760, height: 156)
        self.overlayView = OverlayContentView(frame: NSRect(origin: .zero, size: initialRect.size))
        super.init(
            contentRect: initialRect,
            styleMask: [.borderless, .nonactivatingPanel, .resizable],
            backing: .buffered,
            defer: false
        )

        becomesKeyOnlyIfNeeded = true
        hidesOnDeactivate = false
        isFloatingPanel = true
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isMovableByWindowBackground = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        minSize = NSSize(width: 240, height: 64)

        overlayView.autoresizingMask = [.width, .height]
        contentView = overlayView

        restoreOrPositionDefaultFrame()
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func restoreOrPositionDefaultFrame() {
        let restored = setFrameUsingName(Self.frameAutosaveKey)
        if !restored {
            applyDefaultFrame()
        } else if !isFrameVisibleOnAnyScreen(frame) {
            applyDefaultFrame()
            saveFrame(usingName: Self.frameAutosaveKey)
        }
        _ = setFrameAutosaveName(Self.frameAutosaveKey)
    }

    private func applyDefaultFrame() {
        let visible = NSScreen.main?.visibleFrame
            ?? NSScreen.screens.first?.visibleFrame
            ?? NSRect(x: 100, y: 100, width: 1280, height: 720)
        let width = min(760.0, max(320.0, visible.width * 0.6))
        let height: CGFloat = 156.0
        let originX = visible.midX - width / 2.0
        let originY = visible.minY + 48.0
        setFrame(NSRect(x: originX, y: originY, width: width, height: height), display: false)
    }

    private func isFrameVisibleOnAnyScreen(_ rect: NSRect) -> Bool {
        guard rect.width >= minSize.width, rect.height >= minSize.height else {
            return false
        }
        let minVisibleSpan: CGFloat = 40.0
        for screen in NSScreen.screens {
            let intersection = rect.intersection(screen.visibleFrame)
            if !intersection.isNull
                && intersection.width >= minVisibleSpan
                && intersection.height >= minVisibleSpan {
                return true
            }
        }
        return false
    }
}

final class HoverBarButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }
}

final class OverlayContentView: NSView {
    private static let maxVisibleEntries = 2

    private struct ResizeEdge: OptionSet {
        let rawValue: Int
        static let left = ResizeEdge(rawValue: 1 << 0)
        static let right = ResizeEdge(rawValue: 1 << 1)
        static let top = ResizeEdge(rawValue: 1 << 2)
        static let bottom = ResizeEdge(rawValue: 1 << 3)
    }

    var entries: [CaptionEntry] = [] {
        didSet { needsDisplay = true }
    }

    var statusMessage: StatusMessage? {
        didSet { needsDisplay = true }
    }

    var fontSize: CGFloat = CGFloat(AppSettings.defaultFontSize) {
        didSet { needsDisplay = true }
    }

    var backgroundOpacity: CGFloat = CGFloat(AppSettings.defaultBackgroundOpacity) {
        didSet { needsDisplay = true }
    }

    var showOriginal: Bool = false {
        didSet { needsDisplay = true }
    }

    var clickThrough: Bool = false {
        didSet {
            if clickThrough {
                isHoveringHandle = false
                isHoveringWindow = false
                activeResizeEdge = []
                updateHoverBarVisibility(animated: false)
            }
            needsDisplay = true
        }
    }

    var onToggleStartStop: (() -> Void)?
    var onAdjustFontSize: ((Double) -> Void)?
    var onRequestLanguageMenu: ((NSView) -> Void)?
    var onBuildSettingsMenu: (() -> NSMenu)?
    var onHideOverlay: (() -> Void)?

    private var trackingAreaRef: NSTrackingArea?
    private var activeResizeEdge: ResizeEdge = []
    private var resizeStartScreenPoint: NSPoint = .zero
    private var resizeStartFrame: NSRect = .zero
    private var isHoveringHandle: Bool = false {
        didSet {
            if oldValue != isHoveringHandle {
                needsDisplay = true
            }
        }
    }
    private var isHoveringWindow: Bool = false {
        didSet {
            if oldValue != isHoveringWindow {
                updateHoverBarVisibility(animated: true)
                needsDisplay = true
            }
        }
    }
    private var isPopupMenuOpen: Bool = false

    private let hoverBarView = NSView()
    private let playPauseButton = HoverBarButton()
    private let languageButton = HoverBarButton()
    private let fontDecreaseButton = HoverBarButton()
    private let fontIncreaseButton = HoverBarButton()
    private let settingsButton = HoverBarButton()
    private let hideButton = HoverBarButton()

    private var isControlRunning: Bool = false
    private var shortLanguageLabel: String = "영어"

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupHoverBar()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func layout() {
        super.layout()
        layoutHoverBar()
    }

    private func setupHoverBar() {
        hoverBarView.wantsLayer = true
        hoverBarView.layer?.backgroundColor = NSColor(red: 20/255, green: 22/255, blue: 32/255, alpha: 0.90).cgColor
        hoverBarView.layer?.cornerRadius = 14.0
        hoverBarView.layer?.borderWidth = 1.0
        hoverBarView.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        hoverBarView.isHidden = true
        hoverBarView.alphaValue = 0.0

        configureIconButton(playPauseButton, symbolName: "play.fill", toolTip: "자막 시작 / 중지", action: #selector(handlePlayPauseTapped))
        configureTextButton(languageButton, title: "\(shortLanguageLabel) ▾", toolTip: "원본 언어 변경", action: #selector(handleLanguageTapped))
        configureTextButton(fontDecreaseButton, title: "A-", toolTip: "글자 작게 (-2pt)", action: #selector(handleFontDecreaseTapped))
        configureTextButton(fontIncreaseButton, title: "A+", toolTip: "글자 크게 (+2pt)", action: #selector(handleFontIncreaseTapped))
        configureIconButton(settingsButton, symbolName: "slider.horizontal.3", toolTip: "자막·투명도·서버 설정", action: #selector(handleSettingsTapped))
        configureIconButton(hideButton, symbolName: "xmark", toolTip: "자막 창 숨기기", action: #selector(handleHideTapped))

        for button in [playPauseButton, languageButton, fontDecreaseButton, fontIncreaseButton, settingsButton, hideButton] {
            hoverBarView.addSubview(button)
        }
        addSubview(hoverBarView)
        updateControlState(isRunning: false, shortLanguageLabel: shortLanguageLabel)
        layoutHoverBar()
    }

    private func configureIconButton(_ button: HoverBarButton, symbolName: String, toolTip: String, action: Selector) {
        button.bezelStyle = .regularSquare
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.target = self
        button.action = action
        button.toolTip = toolTip
        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: toolTip) {
            let cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
            button.image = img.withSymbolConfiguration(cfg)
        }
        button.contentTintColor = .white
    }

    private func configureTextButton(_ button: HoverBarButton, title: String, toolTip: String, action: Selector) {
        button.bezelStyle = .regularSquare
        button.isBordered = false
        button.target = self
        button.action = action
        button.toolTip = toolTip
        button.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        button.contentTintColor = .white
        setButtonTitle(button, title: title, color: .white)
    }

    private func setButtonTitle(_ button: HoverBarButton, title: String, color: NSColor) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold),
            .foregroundColor: color,
        ]
        button.attributedTitle = NSAttributedString(string: title, attributes: attrs)
    }

    private func layoutHoverBar() {
        let barHeight: CGFloat = 28.0
        let paddingX: CGFloat = 6.0
        let spacing: CGFloat = 4.0

        languageButton.sizeToFit()
        let langWidth = max(48.0, ceil(languageButton.frame.width) + 8.0)

        let widths: [(HoverBarButton, CGFloat)] = [
            (playPauseButton, 26.0),
            (languageButton, langWidth),
            (fontDecreaseButton, 26.0),
            (fontIncreaseButton, 26.0),
            (settingsButton, 26.0),
            (hideButton, 24.0),
        ]

        let totalContentWidth = widths.reduce(0.0) { $0 + $1.1 } + spacing * CGFloat(widths.count - 1)
        let barWidth = totalContentWidth + paddingX * 2.0

        let barX: CGFloat
        if bounds.width >= barWidth + 20.0 {
            barX = bounds.width - barWidth - 10.0
        } else {
            barX = max(4.0, (bounds.width - barWidth) / 2.0)
        }
        hoverBarView.frame = NSRect(x: barX, y: 8.0, width: min(barWidth, max(120.0, bounds.width - 8.0)), height: barHeight)

        var cursorX = paddingX
        for (button, width) in widths {
            button.frame = NSRect(x: cursorX, y: 2.0, width: width, height: barHeight - 4.0)
            cursorX += width + spacing
        }
    }

    func updateControlState(isRunning: Bool, shortLanguageLabel: String) {
        self.isControlRunning = isRunning
        self.shortLanguageLabel = shortLanguageLabel

        let symbol = isRunning ? "pause.fill" : "play.fill"
        if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: isRunning ? "중지" : "시작") {
            let cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
            playPauseButton.image = img.withSymbolConfiguration(cfg)
        }
        playPauseButton.contentTintColor = isRunning
            ? NSColor(red: 0.35, green: 0.90, blue: 0.56, alpha: 1.0)
            : .white
        playPauseButton.toolTip = isRunning ? "자막 중지" : "자막 시작"

        setButtonTitle(languageButton, title: "\(shortLanguageLabel) ▾", color: .white)
        layoutHoverBar()
    }

    func presentPopupMenu(_ menu: NSMenu, anchoredTo view: NSView) {
        isPopupMenuOpen = true
        let anchorPoint = NSPoint(x: 0.0, y: view.bounds.height + 4.0)
        menu.popUp(positioning: nil, at: anchorPoint, in: view)
        isPopupMenuOpen = false

        let inside = isMouseCurrentlyInside()
        if isHoveringWindow != inside {
            isHoveringWindow = inside
        }
        if !inside {
            isHoveringHandle = false
            NSCursor.arrow.set()
        }
    }

    private func isMouseCurrentlyInside() -> Bool {
        guard let win = window else { return false }
        let winPoint = win.convertPoint(fromScreen: NSEvent.mouseLocation)
        let localPoint = convert(winPoint, from: nil)
        return bounds.contains(localPoint)
    }

    private func updateHoverBarVisibility(animated: Bool) {
        let shouldShow = !clickThrough && (isHoveringWindow || isPopupMenuOpen)
        if shouldShow {
            hoverBarView.isHidden = false
            if animated {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.15
                    hoverBarView.animator().alphaValue = 1.0
                }
            } else {
                hoverBarView.alphaValue = 1.0
            }
        } else {
            if animated {
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.18
                    hoverBarView.animator().alphaValue = 0.0
                }, completionHandler: { [weak self] in
                    guard let self = self else { return }
                    if !self.isHoveringWindow && !self.isPopupMenuOpen {
                        self.hoverBarView.isHidden = true
                    }
                })
            } else {
                hoverBarView.alphaValue = 0.0
                hoverBarView.isHidden = true
            }
        }
    }

    @objc private func handlePlayPauseTapped() {
        onToggleStartStop?()
    }

    @objc private func handleLanguageTapped() {
        onRequestLanguageMenu?(languageButton)
    }

    @objc private func handleFontDecreaseTapped() {
        onAdjustFontSize?(-2.0)
    }

    @objc private func handleFontIncreaseTapped() {
        onAdjustFontSize?(2.0)
    }

    @objc private func handleSettingsTapped() {
        guard let menu = onBuildSettingsMenu?() else { return }
        presentPopupMenu(menu, anchoredTo: settingsButton)
    }

    @objc private func handleHideTapped() {
        onHideOverlay?()
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard !clickThrough else { return nil }
        return onBuildSettingsMenu?()
    }

    // MARK: - Resize & Drag

    private func detectResizeEdge(at point: NSPoint) -> ResizeEdge {
        let gripSize: CGFloat = 20.0
        if point.x >= bounds.width - gripSize && point.y >= bounds.height - gripSize {
            return [.right, .bottom]
        }

        let edgeMargin: CGFloat = 6.0
        var edge: ResizeEdge = []
        if point.x <= edgeMargin { edge.insert(.left) }
        if point.x >= bounds.width - edgeMargin { edge.insert(.right) }
        if point.y <= edgeMargin { edge.insert(.top) }
        if point.y >= bounds.height - edgeMargin { edge.insert(.bottom) }
        return edge
    }

    private func updateCursor(for edge: ResizeEdge) {
        let horizontal = edge.contains(.left) || edge.contains(.right)
        let vertical = edge.contains(.top) || edge.contains(.bottom)
        if horizontal && !vertical {
            NSCursor.resizeLeftRight.set()
        } else if vertical && !horizontal {
            NSCursor.resizeUpDown.set()
        } else {
            NSCursor.arrow.set()
        }
    }

    override func mouseEntered(with event: NSEvent) {
        guard !clickThrough else { return }
        isHoveringWindow = true
    }

    override func mouseMoved(with event: NSEvent) {
        guard !clickThrough else { return }
        if !isHoveringWindow {
            isHoveringWindow = true
        }
        let localPoint = convert(event.locationInWindow, from: nil)
        let edge = detectResizeEdge(at: localPoint)
        isHoveringHandle = (localPoint.x >= bounds.width - 22 && localPoint.y >= bounds.height - 22)
        updateCursor(for: edge)
    }

    override func mouseExited(with event: NSEvent) {
        if isPopupMenuOpen || isMouseCurrentlyInside() {
            return
        }
        isHoveringHandle = false
        isHoveringWindow = false
        NSCursor.arrow.set()
    }

    override func mouseDown(with event: NSEvent) {
        guard !clickThrough, let win = window else { return }
        let localPoint = convert(event.locationInWindow, from: nil)
        let edge = detectResizeEdge(at: localPoint)

        if !edge.isEmpty {
            activeResizeEdge = edge
            resizeStartScreenPoint = NSEvent.mouseLocation
            resizeStartFrame = win.frame
        } else {
            activeResizeEdge = []
            win.performDrag(with: event)
            win.saveFrame(usingName: OverlayPanel.frameAutosaveKey)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard !activeResizeEdge.isEmpty, let win = window else { return }

        let currentPoint = NSEvent.mouseLocation
        let dx = currentPoint.x - resizeStartScreenPoint.x
        let dy = currentPoint.y - resizeStartScreenPoint.y

        let minW = win.minSize.width
        let minH = win.minSize.height
        var frame = resizeStartFrame

        if activeResizeEdge.contains(.right) {
            frame.size.width = max(minW, resizeStartFrame.width + dx)
        }
        if activeResizeEdge.contains(.left) {
            let proposedWidth = max(minW, resizeStartFrame.width - dx)
            frame.origin.x = resizeStartFrame.maxX - proposedWidth
            frame.size.width = proposedWidth
        }
        if activeResizeEdge.contains(.top) {
            frame.size.height = max(minH, resizeStartFrame.height + dy)
        }
        if activeResizeEdge.contains(.bottom) {
            let proposedHeight = max(minH, resizeStartFrame.height - dy)
            frame.origin.y = resizeStartFrame.maxY - proposedHeight
            frame.size.height = proposedHeight
        }

        win.setFrame(frame, display: true)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        if !activeResizeEdge.isEmpty {
            activeResizeEdge = []
            window?.saveFrame(usingName: OverlayPanel.frameAutosaveKey)
        }
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.setFill()
        bounds.fill()

        let activeHover = !clickThrough && (isHoveringWindow || isPopupMenuOpen)
        let effectiveBgOpacity = activeHover ? max(backgroundOpacity, 0.25) : backgroundOpacity

        if effectiveBgOpacity > 0.001 {
            let backgroundPath = NSBezierPath(roundedRect: bounds, xRadius: 14.0, yRadius: 14.0)
            NSColor.black.withAlphaComponent(effectiveBgOpacity).setFill()
            backgroundPath.fill()
        }

        if activeHover {
            let borderPath = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 13.5, yRadius: 13.5)
            NSColor.white.withAlphaComponent(0.18).setStroke()
            borderPath.lineWidth = 1.0
            borderPath.stroke()
        }

        if !clickThrough {
            drawResizeGrip()
        }

        let horizontalPadding: CGFloat = 18.0
        let verticalPadding: CGFloat = 12.0
        let contentWidth = max(40.0, bounds.width - horizontalPadding * 2.0)
        let visibleEntries = Array(entries.suffix(Self.maxVisibleEntries))

        if visibleEntries.isEmpty {
            if let status = statusMessage {
                let attributed = makeStatusAttributedString(status, fontSize: 15.0, alphaMultiplier: 1.0)
                let rect = attributed.boundingRect(
                    with: NSSize(width: contentWidth, height: max(20.0, bounds.height - 20.0)),
                    options: [.usesLineFragmentOrigin, .usesFontLeading]
                )
                let textHeight = ceil(rect.height)
                let drawY = max(10.0, (bounds.height - textHeight) / 2.0)
                attributed.draw(
                    with: NSRect(x: horizontalPadding, y: drawY, width: contentWidth, height: textHeight + 2.0),
                    options: [.usesLineFragmentOrigin, .usesFontLeading]
                )
            }
            return
        }

        var captionTop: CGFloat = verticalPadding
        if let status = statusMessage {
            let alphaMult: CGFloat = (status.level == .warn || status.level == .error) ? 1.0 : 0.78
            let attributed = makeStatusAttributedString(status, fontSize: 12.0, alphaMultiplier: alphaMult)
            let statusRect = attributed.boundingRect(
                with: NSSize(width: contentWidth, height: 60.0),
                options: [.usesLineFragmentOrigin, .usesFontLeading]
            )
            let statusHeight = ceil(statusRect.height)
            attributed.draw(
                with: NSRect(x: horizontalPadding, y: 8.0, width: contentWidth, height: statusHeight + 2.0),
                options: [.usesLineFragmentOrigin, .usesFontLeading]
            )
            captionTop = 8.0 + statusHeight + 6.0
        }

        let clipHeight = max(0.0, bounds.height - captionTop - verticalPadding)
        guard clipHeight > 4.0 else { return }
        let captionArea = NSRect(x: horizontalPadding, y: captionTop, width: contentWidth, height: clipHeight)

        let entrySpacing: CGFloat = 8.0
        let measuredEntries: [(attributed: NSAttributedString, height: CGFloat)] = visibleEntries.enumerated().map { index, entry in
            let isNewest = (index == visibleEntries.count - 1)
            let attributed = makeCaptionAttributedString(entry, isNewest: isNewest)
            let measured = attributed.boundingRect(
                with: NSSize(width: captionArea.width, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading]
            )
            return (attributed: attributed, height: ceil(measured.height))
        }

        let totalSpacing = entrySpacing * CGFloat(max(0, measuredEntries.count - 1))
        let totalHeight = measuredEntries.reduce(CGFloat(0.0)) { $0 + $1.height } + totalSpacing

        let groupTop: CGFloat
        if totalHeight <= captionArea.height {
            groupTop = captionArea.minY + (captionArea.height - totalHeight) / 2.0
        } else {
            groupTop = captionArea.maxY - totalHeight
        }

        NSGraphicsContext.saveGraphicsState()
        NSBezierPath.clip(NSRect(x: 0.0, y: captionArea.minY, width: bounds.width, height: captionArea.height + 2.0))

        var cursorY = groupTop
        for item in measuredEntries {
            let drawRect = NSRect(
                x: captionArea.minX,
                y: cursorY,
                width: captionArea.width,
                height: item.height + 2.0
            )
            if drawRect.maxY > captionArea.minY && drawRect.minY < captionArea.maxY {
                item.attributed.draw(
                    with: drawRect,
                    options: [.usesLineFragmentOrigin, .usesFontLeading]
                )
            }
            cursorY += item.height + entrySpacing
        }

        NSGraphicsContext.restoreGraphicsState()
    }

    private func drawResizeGrip() {
        let offsets: [CGFloat] = [5.0, 9.5, 14.0]
        let fgAlpha: CGFloat = isHoveringHandle ? 0.85 : 0.35

        for offset in offsets {
            let path = NSBezierPath()
            path.move(to: NSPoint(x: bounds.width - offset - 3.0, y: bounds.height - 4.0))
            path.line(to: NSPoint(x: bounds.width - 4.0, y: bounds.height - offset - 3.0))
            path.lineCapStyle = .round

            NSColor.black.withAlphaComponent(0.45).setStroke()
            path.lineWidth = 2.2
            path.stroke()

            NSColor.white.withAlphaComponent(fgAlpha).setStroke()
            path.lineWidth = 1.2
            path.stroke()
        }
    }

    private func makeSubtitleShadow(blur: CGFloat) -> NSShadow {
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.75)
        shadow.shadowOffset = NSSize(width: 0.0, height: 0.0)
        shadow.shadowBlurRadius = blur
        return shadow
    }

    private func makeCaptionAttributedString(_ entry: CaptionEntry, isNewest: Bool) -> NSAttributedString {
        let result = NSMutableAttributedString()

        let mainParagraph = NSMutableParagraphStyle()
        mainParagraph.alignment = .center
        mainParagraph.lineBreakMode = .byWordWrapping
        mainParagraph.lineHeightMultiple = 1.12

        let mainColor: NSColor
        if isNewest {
            mainColor = entry.isFinal ? NSColor.white : NSColor(white: 0.93, alpha: 0.92)
        } else {
            mainColor = NSColor(white: 0.90, alpha: 0.80)
        }

        let mainAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: fontSize, weight: .semibold),
            .foregroundColor: mainColor,
            .strokeColor: NSColor.black,
            .strokeWidth: NSNumber(value: -3.5),
            .shadow: makeSubtitleShadow(blur: 4.0),
            .paragraphStyle: mainParagraph,
        ]
        result.append(NSAttributedString(string: entry.text, attributes: mainAttrs))

        if showOriginal, let original = entry.original, original != entry.text {
            let origParagraph = NSMutableParagraphStyle()
            origParagraph.alignment = .center
            origParagraph.lineBreakMode = .byWordWrapping
            origParagraph.paragraphSpacingBefore = 2.0

            let origSize = max(11.0, (fontSize * 0.58).rounded())
            let origAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: origSize, weight: .regular),
                .foregroundColor: NSColor(white: 0.82, alpha: isNewest ? 0.92 : 0.72),
                .strokeColor: NSColor.black,
                .strokeWidth: NSNumber(value: -3.0),
                .shadow: makeSubtitleShadow(blur: 3.0),
                .paragraphStyle: origParagraph,
            ]
            result.append(NSAttributedString(string: "\n" + original, attributes: origAttrs))
        }

        return result
    }

    private func makeStatusAttributedString(
        _ status: StatusMessage,
        fontSize size: CGFloat,
        alphaMultiplier: CGFloat
    ) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byWordWrapping

        let baseColor: NSColor
        switch status.level {
        case .ok:
            baseColor = NSColor(red: 0.56, green: 0.95, blue: 0.68, alpha: 1.0)
        case .warn:
            baseColor = NSColor(red: 1.0, green: 0.83, blue: 0.36, alpha: 1.0)
        case .error:
            baseColor = NSColor(red: 1.0, green: 0.50, blue: 0.50, alpha: 1.0)
        case .info:
            baseColor = NSColor(white: 0.90, alpha: 0.95)
        }

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: size, weight: .medium),
            .foregroundColor: baseColor.withAlphaComponent(baseColor.alphaComponent * alphaMultiplier),
            .strokeColor: NSColor.black,
            .strokeWidth: NSNumber(value: -3.0),
            .shadow: makeSubtitleShadow(blur: 3.0),
            .paragraphStyle: paragraph,
        ]
        return NSAttributedString(string: status.text, attributes: attrs)
    }
}
