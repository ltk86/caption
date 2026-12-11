import AVFoundation
import AVKit
import CoreMedia
import CoreVideo
import SwiftUI
import UIKit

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
    private var currentIsFinal: Bool = true
    private var frameCounter: Int64 = 0

    private let renderWidth: Int = 720
    private let renderHeight: Int = 240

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

    func updateSubtitle(prevLine: String, curLine: String, isFinal: Bool) {
        currentPrevLine = prevLine
        currentCurLine = curLine.isEmpty ? "자막 대기 중..." : curLine
        currentIsFinal = isFinal
        enqueueCurrentFrame()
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

    private func enqueueCurrentFrame() {
        guard let layer = displayLayer else { return }
        if layer.status == .failed {
            layer.flush()
        }
        guard let pixelBuffer = renderSubtitlePixelBuffer(
            prevLine: currentPrevLine,
            curLine: currentCurLine,
            isFinal: currentIsFinal
        ) else { return }

        guard let sampleBuffer = makeSampleBuffer(from: pixelBuffer) else { return }
        layer.enqueue(sampleBuffer)
    }

    private func renderSubtitlePixelBuffer(prevLine: String, curLine: String, isFinal: Bool) -> CVPixelBuffer? {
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

        ctx.setFillColor(red: 11/255, green: 11/255, blue: 15/255, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: renderWidth, height: renderHeight))

        // UIKit 텍스트 좌표계(좌상단 원점)로 맞추기 위해 뒤집기
        ctx.translateBy(x: 0, y: CGFloat(renderHeight))
        ctx.scaleBy(x: 1, y: -1)

        UIGraphicsPushContext(ctx)
        defer { UIGraphicsPopContext() }

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byTruncatingHead

        let sidePadding: CGFloat = 24
        let usableWidth = CGFloat(renderWidth) - sidePadding * 2

        if !prevLine.isEmpty {
            let prevAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 24, weight: .medium),
                .foregroundColor: UIColor(white: 1.0, alpha: 0.55),
                .paragraphStyle: paragraph
            ]
            let prevRect = CGRect(x: sidePadding, y: 26, width: usableWidth, height: 34)
            NSAttributedString(string: prevLine, attributes: prevAttrs).draw(in: prevRect)
        }

        let mainParagraph = NSMutableParagraphStyle()
        mainParagraph.alignment = .center
        mainParagraph.lineBreakMode = .byWordWrapping

        let mainColor: UIColor = isFinal ? .white : UIColor(white: 0.80, alpha: 1.0)
        let curAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 34, weight: .bold),
            .foregroundColor: mainColor,
            .paragraphStyle: mainParagraph
        ]
        let curTop: CGFloat = prevLine.isEmpty ? 72 : 76
        let curRect = CGRect(x: sidePadding, y: curTop, width: usableWidth, height: CGFloat(renderHeight) - curTop - 16)
        NSAttributedString(string: curLine, attributes: curAttrs).draw(in: curRect)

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

        frameCounter += 1
        let pts = CMTime(value: frameCounter, timescale: 30)
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 1),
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
