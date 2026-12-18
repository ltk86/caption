import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import ScreenCaptureKit

final class SystemAudioCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    static let permissionGuideMessage = "시스템 설정 > 개인정보 보호 및 보안 > 화면 및 시스템 오디오 녹음에서 CaptionOverlay를 허용한 뒤 다시 시작하세요"

    private static let targetSampleRate: Double = 16000.0
    private static let chunkSampleCount: Int = 1600
    private static let silenceThresholdSeconds: TimeInterval = 30.0
    private static let silenceSampleAmplitude: Int32 = 4

    var onPCMChunk: ((Data) -> Void)?
    var onSilenceStateChanged: ((Bool) -> Void)?
    var onPermissionRequired: ((String) -> Void)?
    var onCaptureError: ((String) -> Void)?

    private let audioQueue = DispatchQueue(label: "com.caption.overlay.audio", qos: .userInteractive)
    private let targetFormat: AVAudioFormat

    private var stream: SCStream?
    private var converter: AVAudioConverter?
    private var pendingSamples: [Int16] = []
    private var silenceTimer: DispatchSourceTimer?
    private var lastNonSilentUptime: TimeInterval = 0
    private var silenceWarningSent = false
    private let tokenLock = NSLock()
    private var sessionToken: Int = 0
    private var activeToken: Int = 0
    private var isActive = false

    override init() {
        self.targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: Self.targetSampleRate,
            channels: 1,
            interleaved: true
        )!
        super.init()
    }

    func start() {
        let token = advanceSessionToken()

        if !CGPreflightScreenCaptureAccess() {
            _ = CGRequestScreenCaptureAccess()
            audioQueue.async { [weak self] in
                guard let self = self, self.currentSessionToken() == token else { return }
                self.stopInternal()
            }
            DispatchQueue.main.async { [weak self] in
                self?.onPermissionRequired?(Self.permissionGuideMessage)
            }
            return
        }

        audioQueue.async { [weak self] in
            guard let self = self, self.currentSessionToken() == token else { return }
            self.stopInternal()
            self.activeToken = token
            self.isActive = true
            self.lastNonSilentUptime = ProcessInfo.processInfo.systemUptime
            self.silenceWarningSent = false
            self.pendingSamples.removeAll(keepingCapacity: true)
            self.converter = nil

            Task {
                await self.setupAndStartStream(token: token)
            }
        }
    }

    func stop() {
        let token = advanceSessionToken()
        audioQueue.async { [weak self] in
            guard let self = self, self.currentSessionToken() == token else { return }
            self.stopInternal()
        }
    }

    private func advanceSessionToken() -> Int {
        tokenLock.lock()
        defer { tokenLock.unlock() }
        sessionToken += 1
        return sessionToken
    }

    private func currentSessionToken() -> Int {
        tokenLock.lock()
        defer { tokenLock.unlock() }
        return sessionToken
    }

    private func advanceSessionToken(ifMatches expected: Int) -> Bool {
        tokenLock.lock()
        defer { tokenLock.unlock() }
        guard sessionToken == expected else { return false }
        sessionToken += 1
        return true
    }

    private func setupAndStartStream(token: Int) async {
        guard currentSessionToken() == token else { return }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: true
            )

            let mainDisplayID = CGMainDisplayID()
            guard let display = content.displays.first(where: { $0.displayID == mainDisplayID })
                    ?? content.displays.first else {
                notifyError(token: token, message: "캡처할 디스플레이를 찾을 수 없습니다.")
                return
            }

            let filter = SCContentFilter(display: display, excludingWindows: [])
            let config = SCStreamConfiguration()
            config.capturesAudio = true
            config.excludesCurrentProcessAudio = true
            config.width = 2
            config.height = 2
            config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
            config.showsCursor = false
            config.queueDepth = 3

            let newStream = SCStream(filter: filter, configuration: config, delegate: self)
            try newStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)

            let shouldProceed: Bool = await withCheckedContinuation { continuation in
                audioQueue.async { [weak self] in
                    guard let self = self,
                          self.isActive,
                          self.activeToken == token,
                          self.currentSessionToken() == token else {
                        continuation.resume(returning: false)
                        return
                    }
                    self.stream = newStream
                    continuation.resume(returning: true)
                }
            }

            guard shouldProceed else { return }

            try await newStream.startCapture()

            audioQueue.async { [weak self] in
                guard let self = self,
                      self.isActive,
                      self.activeToken == token,
                      self.currentSessionToken() == token else {
                    Task {
                        try? await newStream.stopCapture()
                    }
                    return
                }
                self.lastNonSilentUptime = ProcessInfo.processInfo.systemUptime
                self.startSilenceTimer(token: token)
            }
        } catch {
            if isPermissionError(error) {
                audioQueue.async { [weak self] in
                    guard let self = self, self.advanceSessionToken(ifMatches: token) else { return }
                    self.stopInternal()
                    DispatchQueue.main.async {
                        self.onPermissionRequired?(Self.permissionGuideMessage)
                    }
                }
            } else {
                notifyError(token: token, message: "오디오 캡처 시작 실패: \(error.localizedDescription)")
            }
        }
    }

    private func stopInternal() {
        isActive = false
        activeToken = 0
        silenceTimer?.cancel()
        silenceTimer = nil
        pendingSamples.removeAll(keepingCapacity: false)
        converter = nil

        if silenceWarningSent {
            silenceWarningSent = false
            DispatchQueue.main.async { [weak self] in
                self?.onSilenceStateChanged?(false)
            }
        }

        if let activeStream = stream {
            stream = nil
            Task {
                try? await activeStream.stopCapture()
            }
        }
    }

    private func startSilenceTimer(token: Int) {
        silenceTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: audioQueue)
        timer.schedule(deadline: .now() + 2.0, repeating: 2.0)
        timer.setEventHandler { [weak self] in
            guard let self = self,
                  self.isActive,
                  self.activeToken == token,
                  self.currentSessionToken() == token else {
                return
            }
            let silentElapsed = ProcessInfo.processInfo.systemUptime - self.lastNonSilentUptime
            if silentElapsed >= Self.silenceThresholdSeconds && !self.silenceWarningSent {
                self.silenceWarningSent = true
                DispatchQueue.main.async {
                    self.onSilenceStateChanged?(true)
                }
            }
        }
        timer.resume()
        silenceTimer = timer
    }

    private func notifyError(token: Int, message: String) {
        audioQueue.async { [weak self] in
            guard let self = self, self.advanceSessionToken(ifMatches: token) else { return }
            self.stopInternal()
            DispatchQueue.main.async {
                self.onCaptureError?(message)
            }
        }
    }

    private func isPermissionError(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == SCStreamErrorDomain
            && nsError.code == SCStreamError.userDeclined.rawValue
    }

    private func ensureConverter(for inputFormat: AVAudioFormat) -> AVAudioConverter? {
        if let existing = converter,
           existing.inputFormat.sampleRate == inputFormat.sampleRate,
           existing.inputFormat.channelCount == inputFormat.channelCount,
           existing.inputFormat.commonFormat == inputFormat.commonFormat,
           existing.inputFormat.isInterleaved == inputFormat.isInterleaved {
            return existing
        }
        let created = AVAudioConverter(from: inputFormat, to: targetFormat)
        converter = created
        return created
    }

    // MARK: - SCStreamOutput

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard isActive,
              self.stream === stream,
              currentSessionToken() == activeToken,
              type == .audio,
              CMSampleBufferIsValid(sampleBuffer),
              CMSampleBufferDataIsReady(sampleBuffer) else {
            return
        }

        let numSamples = CMSampleBufferGetNumSamples(sampleBuffer)
        guard numSamples > 0,
              let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc),
              let inputFormat = AVAudioFormat(streamDescription: asbdPtr),
              let inputBuffer = AVAudioPCMBuffer(
                  pcmFormat: inputFormat,
                  frameCapacity: AVAudioFrameCount(numSamples)
              ) else {
            return
        }

        inputBuffer.frameLength = AVAudioFrameCount(numSamples)
        let copyStatus = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer,
            at: 0,
            frameCount: Int32(numSamples),
            into: inputBuffer.mutableAudioBufferList
        )
        guard copyStatus == 0 else { return }

        guard let activeConverter = ensureConverter(for: inputFormat) else { return }

        let ratio = targetFormat.sampleRate / inputFormat.sampleRate
        let outputCapacity = AVAudioFrameCount(max(64.0, ceil(Double(numSamples) * ratio) + 64.0))
        guard let outputBuffer = AVAudioPCMBuffer(
            pcmFormat: targetFormat,
            frameCapacity: outputCapacity
        ) else {
            return
        }

        var suppliedInput = false
        var convertError: NSError?
        let status = activeConverter.convert(to: outputBuffer, error: &convertError) { _, outStatus in
            if suppliedInput {
                outStatus.pointee = .noDataNow
                return nil
            }
            suppliedInput = true
            outStatus.pointee = .haveData
            return inputBuffer
        }

        guard status != .error, convertError == nil else { return }
        let convertedCount = Int(outputBuffer.frameLength)
        guard convertedCount > 0, let channelData = outputBuffer.int16ChannelData?[0] else { return }

        var detectedSound = false
        pendingSamples.reserveCapacity(pendingSamples.count + convertedCount)
        for index in 0..<convertedCount {
            let sample = channelData[index]
            if abs(Int32(sample)) > Self.silenceSampleAmplitude {
                detectedSound = true
            }
            pendingSamples.append(sample)
        }

        if detectedSound {
            lastNonSilentUptime = ProcessInfo.processInfo.systemUptime
            if silenceWarningSent {
                silenceWarningSent = false
                DispatchQueue.main.async { [weak self] in
                    self?.onSilenceStateChanged?(false)
                }
            }
        }

        while pendingSamples.count >= Self.chunkSampleCount {
            var leSamples = [Int16](repeating: 0, count: Self.chunkSampleCount)
            for index in 0..<Self.chunkSampleCount {
                leSamples[index] = pendingSamples[index].littleEndian
            }
            pendingSamples.removeFirst(Self.chunkSampleCount)
            let chunkData = leSamples.withUnsafeBytes { Data($0) }
            onPCMChunk?(chunkData)
        }
    }

    // MARK: - SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        audioQueue.async { [weak self] in
            guard let self = self, self.isActive, self.stream === stream else { return }
            let token = self.activeToken
            if self.isPermissionError(error) {
                guard self.advanceSessionToken(ifMatches: token) else { return }
                self.stopInternal()
                DispatchQueue.main.async {
                    self.onPermissionRequired?(Self.permissionGuideMessage)
                }
            } else {
                self.notifyError(token: token, message: "오디오 캡처가 중단되었습니다: \(error.localizedDescription)")
            }
        }
    }
}
