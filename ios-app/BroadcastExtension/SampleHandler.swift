import CoreMedia
import Foundation
import ReplayKit

final class SampleHandler: RPBroadcastSampleHandler {
    private let sendQueue = DispatchQueue(label: "com.caption.broadcast.send")
    private var webSocketTask: URLSessionWebSocketTask?
    private var urlSession: URLSession?
    private var pendingPCM = Data()
    private let chunkByteThreshold = 4096 * 2 // 16kHz Int16 mono 0.256초 분량

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        let wsUrlString = CaptionConfig.wsUrl
        let token = CaptionConfig.token
        let srcLang = CaptionConfig.srcLang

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
                task.send(.string(text)) { _ in }
            }
            self.drainReceiveLoop(on: task)
        }
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .audioApp else { return }
        guard let pcmData = AudioResampler.convertToMono16kInt16(sampleBuffer: sampleBuffer) else { return }

        sendQueue.async { [weak self] in
            guard let self, let task = self.webSocketTask else { return }
            self.pendingPCM.append(pcmData)
            if self.pendingPCM.count >= self.chunkByteThreshold {
                let chunk = self.pendingPCM
                self.pendingPCM.removeAll(keepingCapacity: true)
                task.send(.data(chunk)) { _ in }
            }
        }
    }

    override func broadcastFinished() {
        sendQueue.sync {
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

    private func drainReceiveLoop(on task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self else { return }
            if case .success = result {
                self.drainReceiveLoop(on: task)
            }
        }
    }
}
