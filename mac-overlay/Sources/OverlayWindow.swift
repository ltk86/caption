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
                activeResizeEdge = []
            }
            needsDisplay = true
        }
    }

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

    override func mouseMoved(with event: NSEvent) {
        guard !clickThrough else { return }
        let localPoint = convert(event.locationInWindow, from: nil)
        let edge = detectResizeEdge(at: localPoint)
        isHoveringHandle = (localPoint.x >= bounds.width - 22 && localPoint.y >= bounds.height - 22)
        updateCursor(for: edge)
    }

    override func mouseExited(with event: NSEvent) {
        isHoveringHandle = false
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

        if backgroundOpacity > 0.001 {
            let backgroundPath = NSBezierPath(roundedRect: bounds, xRadius: 14.0, yRadius: 14.0)
            NSColor.black.withAlphaComponent(backgroundOpacity).setFill()
            backgroundPath.fill()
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
