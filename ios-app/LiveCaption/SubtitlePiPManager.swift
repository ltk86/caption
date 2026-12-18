import AVFoundation
import AVKit
import CoreMedia
import CoreVideo
import SwiftUI
import UIKit

enum PiPFontSize: String, CaseIterable, Identifiable {
    case small
    case medium
    case large

    var id: String { rawValue }

    var label: String {
        switch self {
        case .small: return "작게"
        case .medium: return "보통"
        case .large: return "크게"
        }
    }

    var basePointSize: CGFloat {
        switch self {
        case .small: return 36
        case .medium: return 44
        case .large: return 52
        }
    }
}

final class PiPLayerHostView: UIView {
    override class var layerClass: AnyClass {
        AVSampleBufferDisplayLayer.self
    }

    var sampleBufferLayer: AVSampleBufferDisplayLayer {
        layer as! AVSampleBufferDisplayLayer
    }
}

struct PiPLayerRepresentable: UIViewRepresentable {
    @ObservedObject var pipManager: SubtitlePiPManager

    func makeUIView(context: Context) -> PiPLayerHostView {
        let view = PiPLayerHostView()
        view.backgroundColor = UIColor(red: 11/255, green: 11/255, blue: 15/255, alpha: 1)
        pipManager.attach(layer: view.sampleBufferLayer)
        return view
    }

    func updateUIView(_ uiView: PiPLayerHostView, context: Context) {
        pipManager.attach(layer: uiView.sampleBufferLayer)
    }
}

@MainActor
final class SubtitlePiPManager: NSObject, ObservableObject {
    @Published var isPiPActive: Bool = false
    @Published var isPiPPossible: Bool = false
    @Published var pipError: String?

    private weak var displayLayer: AVSampleBufferDisplayLayer?
    private var pipController: AVPictureInPictureController?
    private var heartbeatTimer: Timer?
    private var possibleObservation: NSKeyValueObservation?

    private var currentPrevLine: String = ""
    private var currentCurLine: String = "자막 대기 중..."
    private var currentOriginal: String = ""
    private var currentStatusHint: String = "자막 대기 중..."
    private var hasSubtitle: Bool = false
    private var currentIsFinal: Bool = true
    private var fontSizeOption: PiPFontSize = .medium
    private var showOriginal: Bool = false
    private var lastPts: CMTime = .invalid

    private let renderWidth: Int = 960
    private let renderHeight: Int = 300

    func attach(layer: AVSampleBufferDisplayLayer) {
        if displayLayer === layer { return }
        displayLayer = layer
        layer.videoGravity = .resizeAspect

        var timebase: CMTimebase?
        CMTimebaseCreateWithSourceClock(
            allocator: kCFAllocatorDefault,
            sourceClock: CMClockGetHostTimeClock(),
            timebaseOut: &timebase
        )
        if let timebase {
            CMTimebaseSetTime(timebase, time: .zero)
            CMTimebaseSetRate(timebase, rate: 1.0)
            layer.controlTimebase = timebase
        }

        if AVPictureInPictureController.isPictureInPictureSupported() {
            let source = AVPictureInPictureController.ContentSource(
                sampleBufferDisplayLayer: layer,
                playbackDelegate: self
            )
            let controller = AVPictureInPictureController(contentSource: source)
            controller.delegate = self
            controller.canStartPictureInPictureAutomaticallyFromInline = true
            self.pipController = controller
            self.possibleObservation = controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] ctrl, _ in
                Task { @MainActor in
                    self?.isPiPPossible = ctrl.isPictureInPicturePossible
                }
            }
        }

        enqueueCurrentFrame()
        startHeartbeat()
    }

    func applyStyle(fontSize: PiPFontSize, showOriginal: Bool) {
        fontSizeOption = fontSize
        self.showOriginal = showOriginal
        enqueueCurrentFrame(flushFirst: true)
    }

    func updateSubtitle(prevLine: String, curLine: String, original: String, isFinal: Bool) {
        currentPrevLine = prevLine
        currentOriginal = original
        if curLine.isEmpty {
            hasSubtitle = false
            currentCurLine = currentStatusHint
            currentIsFinal = false
        } else {
            hasSubtitle = true
            currentCurLine = curLine
            currentIsFinal = isFinal
        }
        enqueueCurrentFrame(flushFirst: true)
    }

    func updateStatusHint(_ hint: String) {
        let trimmed = hint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        currentStatusHint = trimmed
        if !hasSubtitle {
            currentCurLine = trimmed
            currentIsFinal = false
            enqueueCurrentFrame(flushFirst: true)
        }
    }

    func startPiP() {
        pipError = nil
        enqueueCurrentFrame()
        guard let controller = pipController else {
            pipError = "이 기기에서는 PIP를 지원하지 않습니다."
            return
        }
        if !controller.isPictureInPictureActive {
            controller.startPictureInPicture()
        }
    }

    func stopPiP() {
        guard let controller = pipController, controller.isPictureInPictureActive else { return }
        controller.stopPictureInPicture()
    }

    func togglePiP() {
        if isPiPActive {
            stopPiP()
        } else {
            startPiP()
        }
    }

    private func startHeartbeat() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.enqueueCurrentFrame()
            }
        }
    }

    private func enqueueCurrentFrame(flushFirst: Bool = false) {
        guard let layer = displayLayer else { return }
        if flushFirst || layer.status == .failed {
            layer.flush()
        }
        guard let pixelBuffer = renderSubtitlePixelBuffer(
            prevLine: currentPrevLine,
            curLine: currentCurLine,
            original: currentOriginal,
            isFinal: currentIsFinal
        ) else { return }

        guard let sampleBuffer = makeSampleBuffer(from: pixelBuffer) else { return }
        layer.enqueue(sampleBuffer)
    }

    private func renderSubtitlePixelBuffer(
        prevLine: String,
        curLine: String,
        original: String,
        isFinal: Bool
    ) -> CVPixelBuffer? {
        var pixelBuffer: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            renderWidth,
            renderHeight,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pixelBuffer
        )
        guard status == kCVReturnSuccess, let pb = pixelBuffer else { return nil }

        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
        let colorSpace = CGColorSpaceCreateDeviceRGB()

        guard let ctx = CGContext(
            data: baseAddress,
            width: renderWidth,
            height: renderHeight,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        ) else { return nil }

        let topColor = UIColor(red: 16/255, green: 19/255, blue: 28/255, alpha: 1.0).cgColor
        let bottomColor = UIColor(red: 9/255, green: 11/255, blue: 16/255, alpha: 1.0).cgColor
        if let gradient = CGGradient(
            colorsSpace: colorSpace,
            colors: [bottomColor, topColor] as CFArray,
            locations: [0.0, 1.0]
        ) {
            ctx.drawLinearGradient(
                gradient,
                start: CGPoint(x: 0, y: 0),
                end: CGPoint(x: 0, y: CGFloat(renderHeight)),
                options: []
            )
        } else {
            ctx.setFillColor(red: 11/255, green: 11/255, blue: 15/255, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: renderWidth, height: renderHeight))
        }

        // 상단 미세 하이라이트 보더
        ctx.setFillColor(UIColor(white: 1.0, alpha: 0.14).cgColor)
        ctx.fill(CGRect(x: 0, y: CGFloat(renderHeight) - 2, width: CGFloat(renderWidth), height: 2))

        // UIKit 텍스트 좌표계(좌상단 원점)로 맞추기 위해 뒤집기
        ctx.translateBy(x: 0, y: CGFloat(renderHeight))
        ctx.scaleBy(x: 1, y: -1)

        UIGraphicsPushContext(ctx)
        defer { UIGraphicsPopContext() }

        let sidePadding: CGFloat = 34
        let usableWidth = CGFloat(renderWidth) - sidePadding * 2

        let secondaryText: String
        if showOriginal && !original.isEmpty {
            secondaryText = original
        } else {
            secondaryText = prevLine
        }

        if !secondaryText.isEmpty {
            let secParagraph = NSMutableParagraphStyle()
            secParagraph.alignment = .center
            secParagraph.lineBreakMode = .byTruncatingTail

            let secColor = (showOriginal && !original.isEmpty)
                ? UIColor(red: 0.52, green: 0.80, blue: 0.98, alpha: 0.88)
                : UIColor(white: 1.0, alpha: 0.58)

            let secAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 24, weight: .medium),
                .foregroundColor: secColor,
                .paragraphStyle: secParagraph
            ]
            let secRect = CGRect(x: sidePadding, y: 26, width: usableWidth, height: 34)
            NSAttributedString(string: secondaryText, attributes: secAttrs).draw(in: secRect)
        }

        let mainParagraph = NSMutableParagraphStyle()
        mainParagraph.alignment = .center
        mainParagraph.lineBreakMode = .byWordWrapping
        mainParagraph.lineSpacing = 4

        let shadow = NSShadow()
        shadow.shadowColor = UIColor.black.withAlphaComponent(0.75)
        shadow.shadowBlurRadius = 6
        shadow.shadowOffset = CGSize(width: 0, height: 2)

        let mainColor: UIColor = isFinal ? .white : UIColor(white: 0.86, alpha: 1.0)
        let curTop: CGFloat = secondaryText.isEmpty ? 46 : 74
        let maxBoxHeight = CGFloat(renderHeight) - curTop - 22

        var pointSize = fontSizeOption.basePointSize
        var fittedAttrs: [NSAttributedString.Key: Any] = [:]
        var fittedSize = CGSize.zero

        while pointSize >= 26 {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: pointSize, weight: .bold),
                .foregroundColor: mainColor,
                .paragraphStyle: mainParagraph,
                .shadow: shadow
            ]
            let rect = NSString(string: curLine).boundingRect(
                with: CGSize(width: usableWidth, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: attrs,
                context: nil
            )
            fittedAttrs = attrs
            fittedSize = rect.size
            if ceil(rect.height) <= maxBoxHeight {
                break
            }
            pointSize -= 3
        }

        let verticalOffset = max(0, (maxBoxHeight - ceil(fittedSize.height)) * 0.45)
        let curRect = CGRect(
            x: sidePadding,
            y: curTop + verticalOffset,
            width: usableWidth,
            height: maxBoxHeight - verticalOffset
        )
        NSAttributedString(string: curLine, attributes: fittedAttrs).draw(in: curRect)

        return pb
    }

    private func makeSampleBuffer(from pixelBuffer: CVPixelBuffer) -> CMSampleBuffer? {
        var formatDescription: CMVideoFormatDescription?
        let fmtStatus = CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDescription
        )
        guard fmtStatus == noErr, let formatDescription else { return nil }

        var pts: CMTime
        if let tb = displayLayer?.controlTimebase {
            pts = CMTimebaseGetTime(tb)
        } else {
            pts = CMClockGetTime(CMClockGetHostTimeClock())
        }
        if !pts.isValid || pts.isIndefinite {
            pts = CMClockGetTime(CMClockGetHostTimeClock())
        }
        if lastPts.isValid && CMTimeCompare(pts, lastPts) <= 0 {
            pts = CMTimeAdd(lastPts, CMTime(value: 1, timescale: 1000))
        }
        lastPts = pts

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )

        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: formatDescription,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let sb = sampleBuffer else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }
        return sb
    }
}

extension SubtitlePiPManager: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            self.isPiPActive = true
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            self.isPiPActive = false
        }
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        Task { @MainActor in
            self.isPiPActive = false
            self.pipError = "PIP 시작 실패: \(error.localizedDescription)"
        }
    }
}

extension SubtitlePiPManager: AVPictureInPictureSampleBufferPlaybackDelegate {
    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, setPlaying playing: Bool) {}

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(_ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: CMTime(value: 86400, timescale: 1))
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool {
        false
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, skipByInterval skipInterval: CMTime, completion completionHandler: @escaping () -> Void) {
        completionHandler()
    }
}
