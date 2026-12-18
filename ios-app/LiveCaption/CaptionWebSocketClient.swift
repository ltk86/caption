import Foundation

struct CaptionHistoryItem: Identifiable, Equatable {
    let id = UUID()
    let timestamp: String
    let original: String
    let translated: String
}

@MainActor
final class CaptionWebSocketClient: ObservableObject {
    @Published var prevLine: String = ""
    @Published var curLine: String = ""
    @Published var curOriginal: String = ""
    @Published var isFinal: Bool = false
    @Published var statusText: String = "연결 대기 중"
    @Published var statusLevel: String = "info"
    @Published var isConnected: Bool = false
    @Published var isBroadcastConnected: Bool = false
    @Published var history: [CaptionHistoryItem] = []

    var onSubtitleUpdate: ((String, String, String, Bool) -> Void)?
    var onStatusUpdate: ((String, String) -> Void)?

    private var webSocketTask: URLSessionWebSocketTask?
    private var urlSession: URLSession?
    private var reconnectTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var manualDisconnect: Bool = true

    private var currentUrlString: String = ""
    private var currentToken: String = ""
    private var currentSrcLang: String = "en-US"
    private var lastWasFinal: Bool = false

    private static let timeFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        return fmt
    }()

    func connect(urlString: String, token: String, srcLang: String) {
        currentUrlString = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        currentToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        currentSrcLang = srcLang.trimmingCharacters(in: .whitespacesAndNewlines)
        manualDisconnect = false
        reconnectTask?.cancel()
        openSocket()
    }

    func ensureConnected() {
        guard !manualDisconnect else { return }
        if let task = webSocketTask, task.state == .running {
            return
        }
        reconnectTask?.cancel()
        openSocket()
    }

    func clearHistory() {
        history.removeAll()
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
        pingTask?.cancel()
        pingTask = nil
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        webSocketTask = nil
        urlSession?.invalidateAndCancel()
        urlSession = nil
        isConnected = false
        isBroadcastConnected = false
        statusText = "연결 해제됨"
        statusLevel = "info"
        onStatusUpdate?(statusText, statusLevel)
    }

    func testServerHealth(urlString: String, token: String) async -> (Bool, String) {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var comps = URLComponents(string: trimmed), let scheme = comps.scheme?.lowercased() else {
            return (false, "올바른 서버 주소(wss://...)를 입력하세요.")
        }
        comps.scheme = scheme == "wss" ? "https" : (scheme == "ws" ? "http" : scheme)
        comps.path = "/health"
        comps.query = nil
        guard let healthURL = comps.url else {
            return (false, "헬스체크 URL을 만들 수 없습니다.")
        }

        var request = URLRequest(url: healthURL)
        request.timeoutInterval = 6
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanToken.isEmpty {
            request.setValue(cleanToken, forHTTPHeaderField: "X-Caption-Token")
        }

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return (false, "서버 응답을 해석할 수 없습니다.")
            }
            if http.statusCode == 401 {
                return (false, "비밀번호(토큰)가 일치하지 않습니다. (HTTP 401)")
            }
            guard (200...299).contains(http.statusCode) else {
                return (false, "서버 오류 (HTTP \(http.statusCode))")
            }
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let whisper = (json["whisperModel"] as? String ?? "whisper").split(separator: "/").last.map(String.init) ?? "whisper"
                let ollamaOk = (json["ollamaConnected"] as? Bool) ?? false
                let ollamaModel = (json["ollamaModel"] as? String ?? "")
                let ollamaSummary = ollamaOk && !ollamaModel.isEmpty ? ollamaModel : "미연결(원문 모드)"
                return (true, "연결 성공 · 음성: \(whisper) · 번역: \(ollamaSummary)")
            }
            return (true, "연결 성공 (HTTP \(http.statusCode))")
        } catch {
            return (false, "연결 실패: \(error.localizedDescription)")
        }
    }

    private func openSocket() {
        pingTask?.cancel()
        pingTask = nil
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

        startPingLoop(for: task)
        listen(on: task)
    }

    private func startPingLoop(for task: URLSessionWebSocketTask) {
        pingTask?.cancel()
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                guard !Task.isCancelled else { break }
                let stillSameTask = await MainActor.run { [weak self] in
                    self?.webSocketTask === task && task.state == .running
                }
                guard stillSameTask else { break }
                task.sendPing { [weak self] error in
                    if let error {
                        Task { @MainActor in
                            guard let self, self.webSocketTask === task else { return }
                            self.handleSocketFailure("연결 유지 실패: \(error.localizedDescription)", code: nil)
                        }
                    }
                }
            }
        }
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
            let originalText = ((json["original"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let shouldShift = !curLine.isEmpty && (
                lastWasFinal || (curLine.count >= 10 && Double(text.count) < Double(curLine.count) * 0.6)
            )
            if shouldShift {
                prevLine = curLine
            }
            curLine = text
            curOriginal = originalText
            isFinal = finalFlag
            lastWasFinal = finalFlag

            if finalFlag {
                let item = CaptionHistoryItem(
                    timestamp: Self.timeFormatter.string(from: Date()),
                    original: originalText,
                    translated: text
                )
                if history.first?.translated != text || history.first?.original != originalText {
                    history.insert(item, at: 0)
                    if history.count > 50 {
                        history.removeLast(history.count - 50)
                    }
                }
            }
            onSubtitleUpdate?(prevLine, curLine, curOriginal, isFinal)
        } else if type == "status", let message = json["message"] as? String {
            statusText = message
            statusLevel = (json["level"] as? String) ?? "info"
            if message.contains("화면 방송이 연결") || message.contains("화면 방송 시작") || message.contains("앱 오디오 수신") {
                isBroadcastConnected = true
            } else if message.contains("화면 방송이 종료") {
                isBroadcastConnected = false
            }
            onStatusUpdate?(message, statusLevel)
        }
    }

    private func handleSocketFailure(_ message: String, code: Int?) {
        pingTask?.cancel()
        pingTask = nil
        isConnected = false
        isBroadcastConnected = false
        if manualDisconnect { return }

        if code == 4401 {
            manualDisconnect = true
            statusText = "접속 비밀번호가 올바르지 않습니다."
            statusLevel = "error"
            onStatusUpdate?(statusText, statusLevel)
            return
        }

        statusText = "연결 끊김(\(message)) - 2초 후 재시도..."
        statusLevel = "warn"
        onStatusUpdate?(statusText, statusLevel)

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
