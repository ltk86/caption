import CoreMedia
import Foundation
import ReplayKit

final class SampleHandler: RPBroadcastSampleHandler {
    private let sendQueue = DispatchQueue(label: "com.caption.broadcast.send")
    private var webSocketTask: URLSessionWebSocketTask?
    private var urlSession: URLSession?
    private var pendingPCM = Data()
    private let chunkByteThreshold = 4096 * 2 // 16kHz Int16 mono 0.256초 분량
    private let maxPendingBytes = 32000 // 최대 1초 분량만 버퍼링

    private var serverURL: URL?
    private var token: String = ""
    private var srcLang: String = "en-US"
    private var isFinished: Bool = false
    private var isConfigSent: Bool = false
    private var reconnectScheduled: Bool = false

    private var broadcastStartDate = Date()
    private var videoFrameCount: Int = 0
    private var audioAppCount: Int = 0
    private var audioMicCount: Int = 0
    private var sentNoAudioDiag: Bool = false
    private var sentAudioFormatDiag: Bool = false

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        let wsUrlString = CaptionConfig.wsUrl
        let configToken = CaptionConfig.token
        let configSrcLang = CaptionConfig.srcLang

        guard let url = URL(string: wsUrlString) else {
            let err = NSError(
                domain: "LiveCaptionBroadcast",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "서버 주소가 올바르지 않습니다."]
            )
            finishBroadcastWithError(err)
            return
        }

        sendQueue.async { [weak self] in
            guard let self else { return }
            self.serverURL = url
            self.token = configToken
            self.srcLang = configSrcLang
            self.isFinished = false
            self.isConfigSent = false
            self.reconnectScheduled = false
            self.broadcastStartDate = Date()
            self.videoFrameCount = 0
            self.audioAppCount = 0
            self.audioMicCount = 0
            self.sentNoAudioDiag = false
            self.sentAudioFormatDiag = false
            self.connectSocket()
        }
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        switch sampleBufferType {
        case .video:
            sendQueue.async { [weak self] in
                guard let self, !self.isFinished else { return }
                self.videoFrameCount += 1
                if !self.sentNoAudioDiag,
                   self.audioAppCount == 0,
                   self.isConfigSent,
                   Date().timeIntervalSince(self.broadcastStartDate) >= 3.0 {
                    self.sentNoAudioDiag = true
                    self.sendDiag([
                        "type": "diag",
                        "event": "noAudioApp",
                        "videoFrames": self.videoFrameCount,
                        "audioMicFrames": self.audioMicCount,
                        "level": "warn",
                        "userMessage": "앱 소리 미감지 · 유튜브 재생/볼륨 확인"
                    ])
                }
            }
        case .audioMic:
            sendQueue.async { [weak self] in
                self?.audioMicCount += 1
            }
        case .audioApp:
            let pcmData = AudioResampler.convertToMono16kInt16(sampleBuffer: sampleBuffer)
            let formatDesc: String? = sendQueue.sync {
                sentAudioFormatDiag ? nil : AudioResampler.describeFormat(sampleBuffer: sampleBuffer)
            }
            sendQueue.async { [weak self] in
                guard let self, !self.isFinished else { return }
                self.audioAppCount += 1

                if !self.sentAudioFormatDiag, let formatDesc {
                    self.sentAudioFormatDiag = true
                    let pcmBytes = pcmData?.count ?? 0
                    self.sendDiag([
                        "type": "diag",
                        "event": "audioFormat",
                        "format": formatDesc,
                        "pcmBytes": pcmBytes,
                        "level": pcmBytes > 0 ? "ok" : "warn",
                        "userMessage": pcmBytes > 0 ? "앱 오디오 수신 중" : "앱 오디오 포맷 변환 실패"
                    ])
                }

                guard let pcmData, !pcmData.isEmpty else { return }
                self.pendingPCM.append(pcmData)
                if self.pendingPCM.count > self.maxPendingBytes {
                    let overflow = self.pendingPCM.count - self.maxPendingBytes
                    self.pendingPCM.removeFirst(overflow)
                }
                guard self.isConfigSent, let task = self.webSocketTask else { return }
                if self.pendingPCM.count >= self.chunkByteThreshold {
                    let chunk = self.pendingPCM
                    self.pendingPCM.removeAll(keepingCapacity: true)
                    task.send(.data(chunk)) { [weak self] error in
                        if error != nil {
                            self?.sendQueue.async {
                                self?.scheduleReconnectIfNeeded(failedTask: task)
                            }
                        }
                    }
                }
            }
        @unknown default:
            break
        }
    }

    override func broadcastFinished() {
        sendQueue.sync {
            isFinished = true
            isConfigSent = false
            if !pendingPCM.isEmpty, let task = webSocketTask {
                let tail = pendingPCM
                pendingPCM.removeAll()
                task.send(.data(tail)) { _ in }
            }
            webSocketTask?.cancel(with: .goingAway, reason: nil)
            webSocketTask = nil
            urlSession?.invalidateAndCancel()
            urlSession = nil
        }
    }

    private func connectSocket() {
        guard !isFinished, let url = serverURL else { return }
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        urlSession?.invalidateAndCancel()
        isConfigSent = false
        reconnectScheduled = false

        let session = URLSession(configuration: .default)
        let task = session.webSocketTask(with: url)
        self.urlSession = session
        self.webSocketTask = task
        task.resume()

        let payload: [String: Any] = [
            "type": "config",
            "role": "broadcast",
            "srcLang": srcLang,
            "token": token
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload),
           let text = String(data: data, encoding: .utf8) {
            task.send(.string(text)) { [weak self] error in
                self?.sendQueue.async {
                    guard let self, !self.isFinished, self.webSocketTask === task else { return }
                    if error != nil {
                        self.scheduleReconnectIfNeeded(failedTask: task)
                        return
                    }
                    self.isConfigSent = true
                    self.sendDiag([
                        "type": "diag",
                        "event": "started",
                        "userMessage": "화면 방송 시작됨 · 영상 재생 대기"
                    ])
                }
            }
        }
        drainReceiveLoop(on: task)
    }

    private func scheduleReconnectIfNeeded(failedTask: URLSessionWebSocketTask) {
        guard !isFinished, webSocketTask === failedTask, !reconnectScheduled else { return }
        reconnectScheduled = true
        isConfigSent = false
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        webSocketTask = nil
        urlSession?.invalidateAndCancel()
        urlSession = nil
        sendQueue.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, !self.isFinished else { return }
            self.connectSocket()
        }
    }

    private func sendDiag(_ payload: [String: Any]) {
        guard let task = webSocketTask,
              let data = try? JSONSerialization.data(withJSONObject: payload),
              let text = String(data: data, encoding: .utf8) else {
            return
        }
        task.send(.string(text)) { _ in }
    }

    private func drainReceiveLoop(on task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success:
                self.drainReceiveLoop(on: task)
            case .failure:
                self.sendQueue.async {
                    self.scheduleReconnectIfNeeded(failedTask: task)
                }
            }
        }
    }
}
