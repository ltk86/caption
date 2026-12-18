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
    private var monoFormat: AVAudioFormat?
    private var didLogInputFormat = false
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
            self.monoFormat = nil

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
        monoFormat = nil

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

    private func commonFormatName(_ format: AVAudioCommonFormat) -> String {
        switch format {
        case .pcmFormatFloat32:
            return "float32"
        case .pcmFormatFloat64:
            return "float64"
        case .pcmFormatInt16:
            return "int16"
        case .pcmFormatInt32:
            return "int32"
        case .otherFormat:
            return "other"
        @unknown default:
            return "unknown(\(format.rawValue))"
        }
    }

    private func ensureMonoFormat(sampleRate: Double) -> AVAudioFormat? {
        if let existing = monoFormat, existing.sampleRate == sampleRate {
            return existing
        }
        let created = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        )
        monoFormat = created
        return created
    }

    private func clampUnit(_ value: Float) -> Float {
        guard value.isFinite else { return 0.0 }
        return min(1.0, max(-1.0, value))
    }

    private func downmixToMonoFloat32(_ inputBuffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let inputFormat = inputBuffer.format
        let frameCount = Int(inputBuffer.frameLength)
        let channelCount = Int(inputFormat.channelCount)
        guard frameCount > 0, channelCount >= 2 else { return nil }

        guard let targetMonoFormat = ensureMonoFormat(sampleRate: inputFormat.sampleRate),
              let monoBuffer = AVAudioPCMBuffer(
                  pcmFormat: targetMonoFormat,
                  frameCapacity: inputBuffer.frameLength
              ),
              let monoData = monoBuffer.floatChannelData?[0] else {
            return nil
        }

        let channelDivisor = Float(channelCount)

        switch inputFormat.commonFormat {
        case .pcmFormatFloat32:
            if inputFormat.isInterleaved {
                guard let interleaved = inputBuffer.floatChannelData?[0] else { return nil }
                for frameIndex in 0..<frameCount {
                    let baseIndex = frameIndex * channelCount
                    var sum: Float = 0.0
                    for channelIndex in 0..<channelCount {
                        let sample = interleaved[baseIndex + channelIndex]
                        if sample.isFinite {
                            sum += sample
                        }
                    }
                    monoData[frameIndex] = clampUnit(sum / channelDivisor)
                }
            } else {
                guard let channelData = inputBuffer.floatChannelData else { return nil }
                for frameIndex in 0..<frameCount {
                    var sum: Float = 0.0
                    for channelIndex in 0..<channelCount {
                        let sample = channelData[channelIndex][frameIndex]
                        if sample.isFinite {
                            sum += sample
                        }
                    }
                    monoData[frameIndex] = clampUnit(sum / channelDivisor)
                }
            }

        case .pcmFormatInt16:
            let scale: Float = 1.0 / 32768.0
            if inputFormat.isInterleaved {
                guard let interleaved = inputBuffer.int16ChannelData?[0] else { return nil }
                for frameIndex in 0..<frameCount {
                    let baseIndex = frameIndex * channelCount
                    var sum: Float = 0.0
                    for channelIndex in 0..<channelCount {
                        sum += Float(interleaved[baseIndex + channelIndex]) * scale
                    }
                    monoData[frameIndex] = clampUnit(sum / channelDivisor)
                }
            } else {
                guard let channelData = inputBuffer.int16ChannelData else { return nil }
                for frameIndex in 0..<frameCount {
                    var sum: Float = 0.0
                    for channelIndex in 0..<channelCount {
                        sum += Float(channelData[channelIndex][frameIndex]) * scale
                    }
                    monoData[frameIndex] = clampUnit(sum / channelDivisor)
                }
            }

        case .pcmFormatInt32:
            let scale: Float = 1.0 / 2147483648.0
            if inputFormat.isInterleaved {
                guard let interleaved = inputBuffer.int32ChannelData?[0] else { return nil }
                for frameIndex in 0..<frameCount {
                    let baseIndex = frameIndex * channelCount
                    var sum: Float = 0.0
                    for channelIndex in 0..<channelCount {
                        sum += Float(interleaved[baseIndex + channelIndex]) * scale
                    }
                    monoData[frameIndex] = clampUnit(sum / channelDivisor)
                }
            } else {
                guard let channelData = inputBuffer.int32ChannelData else { return nil }
                for frameIndex in 0..<frameCount {
                    var sum: Float = 0.0
                    for channelIndex in 0..<channelCount {
                        sum += Float(channelData[channelIndex][frameIndex]) * scale
                    }
                    monoData[frameIndex] = clampUnit(sum / channelDivisor)
                }
            }

        default:
            return nil
        }

        monoBuffer.frameLength = inputBuffer.frameLength
        return monoBuffer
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

        if !didLogInputFormat {
            didLogInputFormat = true
            let interleavedText: NSString = inputFormat.isInterleaved ? "true" : "false"
            let formatName = commonFormatName(inputFormat.commonFormat) as NSString
            NSLog(
                "[SystemAudioCapture] 입력 오디오 포맷: sampleRate=%.1fHz, channels=%u, interleaved=%@, commonFormat=%@",
                inputFormat.sampleRate,
                inputFormat.channelCount,
                interleavedText,
                formatName
            )
        }

        inputBuffer.frameLength = AVAudioFrameCount(numSamples)
        let copyStatus = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer,
            at: 0,
            frameCount: Int32(numSamples),
            into: inputBuffer.mutableAudioBufferList
        )
        guard copyStatus == 0 else { return }

        let bufferForConverter: AVAudioPCMBuffer
        if inputFormat.channelCount >= 2 {
            guard let monoBuffer = downmixToMonoFloat32(inputBuffer) else { return }
            bufferForConverter = monoBuffer
        } else {
            bufferForConverter = inputBuffer
        }

        guard let activeConverter = ensureConverter(for: bufferForConverter.format) else { return }

        let ratio = targetFormat.sampleRate / bufferForConverter.format.sampleRate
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
            return bufferForConverter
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
