import Foundation

final class WebSocketClient: NSObject, URLSessionWebSocketDelegate, URLSessionTaskDelegate {
    private static let maxPendingSends = 20

    var onCaption: ((_ text: String, _ original: String?, _ isFinal: Bool) -> Void)?
    var onStatus: ((_ level: StatusLevel, _ message: String) -> Void)?
    var onAuthFailed: (() -> Void)?
    var onConnectionStateChanged: ((_ connected: Bool) -> Void)?

    private let stateLock = NSLock()
    private var session: URLSession!
    private var webSocketTask: URLSessionWebSocketTask?
    private var reconnectWorkItem: DispatchWorkItem?

    private var isRunning = false
    private var isOpen = false
    private var connectionID = 0
    private var pendingSendCount = 0
    private var didLogSendDrop = false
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
        stateLock.lock()
        self.isRunning = true
        stateLock.unlock()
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
        stateLock.lock()
        let task = (isRunning && isOpen) ? webSocketTask : nil
        stateLock.unlock()
        if let task = task {
            sendConfig(on: task)
        }
    }

    func sendPCM(_ data: Data) {
        let taskToSend: URLSessionWebSocketTask
        let activeConnectionID: Int
        var shouldLogDrop = false

        stateLock.lock()
        guard isRunning, isOpen, let task = webSocketTask else {
            stateLock.unlock()
            return
        }
        if pendingSendCount >= Self.maxPendingSends {
            if !didLogSendDrop {
                didLogSendDrop = true
                shouldLogDrop = true
            }
            stateLock.unlock()
            if shouldLogDrop {
                NSLog("[WebSocketClient] 전송 대기 청크가 %d개를 넘어 새 오디오 청크를 버립니다.", Self.maxPendingSends)
            }
            return
        }
        pendingSendCount += 1
        taskToSend = task
        activeConnectionID = connectionID
        stateLock.unlock()

        taskToSend.send(.data(data)) { [weak self] _ in
            guard let self = self else { return }
            self.stateLock.lock()
            if self.connectionID == activeConnectionID && self.pendingSendCount > 0 {
                self.pendingSendCount -= 1
            }
            self.stateLock.unlock()
        }
    }

    private func stopInternal(resetCallbacks: Bool) {
        stateLock.lock()
        isRunning = false
        isOpen = false
        connectionID += 1
        pendingSendCount = 0
        didLogSendDrop = false
        let task = webSocketTask
        webSocketTask = nil
        stateLock.unlock()

        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        task?.cancel(with: .normalClosure, reason: nil)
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
        stateLock.lock()
        let running = isRunning
        stateLock.unlock()
        guard running else { return }

        guard let url = buildConnectionURL() else {
            stateLock.lock()
            isRunning = false
            isOpen = false
            pendingSendCount = 0
            didLogSendDrop = false
            stateLock.unlock()
            onStatus?(.error, "올바른 서버 주소(ws:// 또는 wss://)를 설정해 주세요.")
            return
        }

        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil

        let task = session.webSocketTask(with: url)
        stateLock.lock()
        guard isRunning else {
            stateLock.unlock()
            task.cancel()
            return
        }
        connectionID += 1
        let activeID = connectionID
        isOpen = false
        pendingSendCount = 0
        didLogSendDrop = false
        self.webSocketTask = task
        stateLock.unlock()

        onStatus?(.info, "서버 연결 중...")

        task.resume()
        receiveNext(for: task, connectionID: activeID)
    }

    private func sendConfig(on task: URLSessionWebSocketTask) {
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
                guard let self = self else { return }
                self.stateLock.lock()
                let isCurrent = (self.connectionID == activeID && self.webSocketTask === task)
                self.stateLock.unlock()
                guard isCurrent else { return }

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
        stateLock.lock()
        guard self.webSocketTask === task else {
            stateLock.unlock()
            return
        }
        self.webSocketTask = nil
        self.isOpen = false
        self.connectionID += 1
        self.pendingSendCount = 0
        self.didLogSendDrop = false
        let shouldReconnect = self.isRunning
        if shouldReconnect && closeCode == 4401 {
            self.isRunning = false
        }
        stateLock.unlock()

        onConnectionStateChanged?(false)

        guard shouldReconnect else { return }

        if closeCode == 4401 {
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
        stateLock.lock()
        let canOpen = (self.webSocketTask === webSocketTask && isRunning)
        stateLock.unlock()
        guard canOpen else { return }

        sendConfig(on: webSocketTask)

        stateLock.lock()
        guard self.webSocketTask === webSocketTask, isRunning else {
            stateLock.unlock()
            return
        }
        isOpen = true
        pendingSendCount = 0
        didLogSendDrop = false
        stateLock.unlock()

        onConnectionStateChanged?(true)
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
        let code = (task as? URLSessionWebSocketTask)?.closeCode.rawValue ?? 0
        handleDisconnect(for: task, closeCode: code)
    }
}
