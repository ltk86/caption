import Foundation

@MainActor
final class CaptionWebSocketClient: ObservableObject {
    @Published var prevLine: String = ""
    @Published var curLine: String = ""
    @Published var isFinal: Bool = false
    @Published var statusText: String = "연결 대기 중"
    @Published var statusLevel: String = "info"
    @Published var isConnected: Bool = false

    private var webSocketTask: URLSessionWebSocketTask?
    private var urlSession: URLSession?
    private var reconnectTask: Task<Void, Never>?
    private var manualDisconnect: Bool = true

    private var currentUrlString: String = ""
    private var currentToken: String = ""
    private var currentSrcLang: String = "en-US"
    private var lastWasFinal: Bool = false

    func connect(urlString: String, token: String, srcLang: String) {
        currentUrlString = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        currentToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        currentSrcLang = srcLang.trimmingCharacters(in: .whitespacesAndNewlines)
        manualDisconnect = false
        reconnectTask?.cancel()
        openSocket()
    }

    func updateLanguage(_ srcLang: String) {
        let trimmed = srcLang.trimmingCharacters(in: .whitespacesAndNewlines)
        currentSrcLang = trimmed.isEmpty ? "en-US" : trimmed
        guard let task = webSocketTask, task.state == .running else { return }

        let payload: [String: Any] = [
            "type": "config",
            "role": "viewer",
            "srcLang": currentSrcLang,
            "token": currentToken
        ]
        if let jsonData = try? JSONSerialization.data(withJSONObject: payload),
           let jsonString = String(data: jsonData, encoding: .utf8) {
            task.send(.string(jsonString)) { _ in }
        }
    }

    func disconnect() {
        manualDisconnect = true
        reconnectTask?.cancel()
        reconnectTask = nil
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        webSocketTask = nil
        urlSession?.invalidateAndCancel()
        urlSession = nil
        isConnected = false
        statusText = "연결 해제됨"
        statusLevel = "info"
    }

    private func openSocket() {
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        urlSession?.invalidateAndCancel()

        guard let url = URL(string: currentUrlString) else {
            statusText = "올바른 서버 주소(wss://...)를 입력하세요."
            statusLevel = "error"
            isConnected = false
            return
        }

        statusText = "로컬 맥 서버 연결 중..."
        statusLevel = "info"

        let session = URLSession(configuration: .default)
        let task = session.webSocketTask(with: url)
        self.urlSession = session
        self.webSocketTask = task
        task.resume()

        let configPayload: [String: Any] = [
            "type": "config",
            "role": "viewer",
            "srcLang": currentSrcLang.isEmpty ? "en-US" : currentSrcLang,
            "token": currentToken
        ]
        if let jsonData = try? JSONSerialization.data(withJSONObject: configPayload),
           let jsonString = String(data: jsonData, encoding: .utf8) {
            task.send(.string(jsonString)) { [weak self] error in
                if let error {
                    Task { @MainActor in
                        self?.handleSocketFailure("전송 실패: \(error.localizedDescription)", code: nil)
                    }
                }
            }
        }

        listen(on: task)
    }

    private func listen(on task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self else { return }
            Task { @MainActor in
                guard self.webSocketTask === task else { return }
                switch result {
                case .success(let message):
                    self.isConnected = true
                    if case .string(let text) = message {
                        self.handleIncomingJSON(text)
                    }
                    self.listen(on: task)
                case .failure(let error):
                    let closeCode = task.closeCode.rawValue
                    self.handleSocketFailure(error.localizedDescription, code: closeCode)
                }
            }
        }
    }

    private func handleIncomingJSON(_ raw: String) {
        guard let data = raw.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else {
            return
        }

        if type == "caption", let text = json["text"] as? String, !text.isEmpty {
            let finalFlag = (json["isFinal"] as? Bool) ?? false
            let shouldShift = !curLine.isEmpty && (
                lastWasFinal || (curLine.count >= 10 && Double(text.count) < Double(curLine.count) * 0.6)
            )
            if shouldShift {
                prevLine = curLine
            }
            curLine = text
            isFinal = finalFlag
            lastWasFinal = finalFlag
        } else if type == "status", let message = json["message"] as? String {
            statusText = message
            statusLevel = (json["level"] as? String) ?? "info"
        }
    }

    private func handleSocketFailure(_ message: String, code: Int?) {
        isConnected = false
        if manualDisconnect { return }

        if code == 4401 {
            manualDisconnect = true
            statusText = "접속 비밀번호가 올바르지 않습니다."
            statusLevel = "error"
            return
        }

        statusText = "연결 끊김(\(message)) - 2초 후 재시도..."
        statusLevel = "warn"

        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, !self.manualDisconnect else { return }
                self.openSocket()
            }
        }
    }
}
