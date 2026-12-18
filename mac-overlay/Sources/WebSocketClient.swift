import Foundation

final class WebSocketClient: NSObject, URLSessionWebSocketDelegate, URLSessionTaskDelegate {
    var onCaption: ((_ text: String, _ original: String?, _ isFinal: Bool) -> Void)?
    var onStatus: ((_ level: StatusLevel, _ message: String) -> Void)?
    var onAuthFailed: (() -> Void)?
    var onConnectionStateChanged: ((_ connected: Bool) -> Void)?

    private var session: URLSession!
    private var webSocketTask: URLSessionWebSocketTask?
    private var reconnectWorkItem: DispatchWorkItem?

    private var isRunning = false
    private var isOpen = false
    private var connectionID = 0
    private var reconnectAttempt = 0

    private var serverURLString = AppSettings.defaultServerURL
    private var token = ""
    private var srcLang = AppSettings.defaultSrcLang

    override init() {
        super.init()
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = false
        self.session = URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }

    func start(urlString: String, token: String, srcLang: String) {
        stopInternal(resetCallbacks: false)
        self.serverURLString = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        self.token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        self.srcLang = srcLang
        self.isRunning = true
        self.reconnectAttempt = 0
        connectNow()
    }

    func stop() {
        stopInternal(resetCallbacks: false)
    }

    func shutdown() {
        stopInternal(resetCallbacks: true)
        session.invalidateAndCancel()
    }

    func updateLanguage(_ newLang: String) {
        self.srcLang = newLang
        if isRunning && isOpen {
            sendConfig()
        }
    }

    func sendPCM(_ data: Data) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.isRunning, self.isOpen, let task = self.webSocketTask else {
                return
            }
            task.send(.data(data)) { _ in }
        }
    }

    private func stopInternal(resetCallbacks: Bool) {
        isRunning = false
        isOpen = false
        connectionID += 1
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        if let task = webSocketTask {
            webSocketTask = nil
            task.cancel(with: .normalClosure, reason: nil)
        }
        onConnectionStateChanged?(false)
        if resetCallbacks {
            onCaption = nil
            onStatus = nil
            onAuthFailed = nil
            onConnectionStateChanged = nil
        }
    }

    private func buildConnectionURL() -> URL? {
        guard var components = URLComponents(string: serverURLString),
              let scheme = components.scheme?.lowercased(),
              (scheme == "ws" || scheme == "wss"),
              let host = components.host,
              !host.isEmpty else {
            return nil
        }
        if !token.isEmpty {
            var items = components.queryItems?.filter { $0.name != "token" } ?? []
            items.append(URLQueryItem(name: "token", value: token))
            components.queryItems = items
        }
        return components.url
    }

    private func connectNow() {
        guard isRunning else { return }

        guard let url = buildConnectionURL() else {
            isRunning = false
            onStatus?(.error, "올바른 서버 주소(ws:// 또는 wss://)를 설정해 주세요.")
            return
        }

        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil

        connectionID += 1
        let activeID = connectionID
        isOpen = false

        onStatus?(.info, "서버 연결 중...")

        let task = session.webSocketTask(with: url)
        self.webSocketTask = task
        task.resume()
        receiveNext(for: task, connectionID: activeID)
    }

    private func sendConfig() {
        guard let task = webSocketTask else { return }
        let payload: [String: String] = [
            "type": "config",
            "srcLang": srcLang,
            "token": token,
        ]
        guard let jsonData = try? JSONSerialization.data(withJSONObject: payload),
              let jsonText = String(data: jsonData, encoding: .utf8) else {
            return
        }
        task.send(.string(jsonText)) { _ in }
    }

    private func receiveNext(for task: URLSessionWebSocketTask, connectionID activeID: Int) {
        task.receive { [weak self] result in
            DispatchQueue.main.async {
                guard let self = self,
                      self.connectionID == activeID,
                      self.webSocketTask === task else {
                    return
                }
                switch result {
                case .success(let message):
                    if case .string(let text) = message {
                        self.handleIncomingText(text)
                    }
                    self.receiveNext(for: task, connectionID: activeID)
                case .failure:
                    let code = task.closeCode.rawValue
                    self.handleDisconnect(for: task, closeCode: code)
                }
            }
        }
    }

    private func handleIncomingText(_ rawText: String) {
        guard let data = rawText.data(using: .utf8),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = dict["type"] as? String else {
            return
        }

        if type == "caption" {
            let text = dict["text"] as? String ?? ""
            let original = dict["original"] as? String
            let isFinal = dict["isFinal"] as? Bool ?? false
            reconnectAttempt = 0
            onCaption?(text, original, isFinal)
        } else if type == "status" {
            let levelRaw = (dict["level"] as? String ?? "warn").lowercased()
            let level = StatusLevel(rawValue: levelRaw) ?? .warn
            let message = dict["message"] as? String ?? ""
            if level == .ok || level == .warn {
                reconnectAttempt = 0
            }
            onStatus?(level, message)
        }
    }

    private func handleDisconnect(for task: URLSessionTask, closeCode: Int) {
        guard self.webSocketTask === task else { return }
        self.webSocketTask = nil
        self.isOpen = false
        onConnectionStateChanged?(false)

        guard isRunning else { return }

        if closeCode == 4401 {
            isRunning = false
            onStatus?(.error, "비밀번호 확인 (서버 인증 실패: 4401)")
            onAuthFailed?()
            return
        }

        let delaySeconds = min(pow(2.0, Double(reconnectAttempt)), 10.0)
        reconnectAttempt += 1
        let displaySeconds = Int(delaySeconds.rounded())
        onStatus?(.warn, "서버 연결이 끊어졌습니다. \(displaySeconds)초 후 재연결합니다...")

        let workItem = DispatchWorkItem { [weak self] in
            self?.connectNow()
        }
        reconnectWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delaySeconds, execute: workItem)
    }

    // MARK: - URLSessionWebSocketDelegate

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocolName: String?
    ) {
        guard self.webSocketTask === webSocketTask, isRunning else { return }
        isOpen = true
        onConnectionStateChanged?(true)
        sendConfig()
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        handleDisconnect(for: webSocketTask, closeCode: closeCode.rawValue)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        let code = webSocketTask?.closeCode.rawValue ?? 0
        handleDisconnect(for: task, closeCode: code)
    }
}
