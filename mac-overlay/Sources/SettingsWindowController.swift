import AppKit

final class SettingsWindowController: NSWindowController {
    var onSave: ((_ serverURL: String, _ token: String, _ tokenFilePath: String, _ autoStart: Bool) -> Void)?

    private let serverURLField = NSTextField(frame: .zero)
    private let tokenField = NSSecureTextField(frame: .zero)
    private let tokenFilePathField = NSTextField(frame: .zero)
    private let autoStartCheckbox: NSButton

    init() {
        self.autoStartCheckbox = NSButton(
            checkboxWithTitle: "앱 실행 시 자동으로 자막 시작",
            target: nil,
            action: nil
        )

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 270),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "CaptionOverlay 설정"
        window.isReleasedWhenClosed = false
        window.level = .floating

        super.init(window: window)
        buildUI(in: window)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func show(settings: AppSettings) {
        serverURLField.stringValue = settings.serverURL
        tokenField.stringValue = settings.savedToken
        tokenFilePathField.stringValue = settings.tokenFilePath
        autoStartCheckbox.state = settings.autoStart ? .on : .off

        guard let win = window else { return }
        win.center()
        NSApp.activate()
        win.makeKeyAndOrderFront(nil)
    }

    private func buildUI(in window: NSWindow) {
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 460, height: 270))
        window.contentView = content

        let margin: CGFloat = 20.0
        let fieldWidth: CGFloat = 420.0

        let urlLabel = NSTextField(labelWithString: "로컬 서버 WebSocket 주소")
        urlLabel.frame = NSRect(x: margin, y: 232, width: fieldWidth, height: 18)
        content.addSubview(urlLabel)

        serverURLField.frame = NSRect(x: margin, y: 204, width: fieldWidth, height: 24)
        serverURLField.placeholderString = AppSettings.defaultServerURL
        content.addSubview(serverURLField)

        let tokenLabel = NSTextField(labelWithString: "접속 비밀번호 (비워 두면 아래 토큰 파일에서 읽음)")
        tokenLabel.frame = NSRect(x: margin, y: 174, width: fieldWidth, height: 18)
        content.addSubview(tokenLabel)

        tokenField.frame = NSRect(x: margin, y: 146, width: fieldWidth, height: 24)
        tokenField.placeholderString = "비워 두면 토큰 파일 사용"
        content.addSubview(tokenField)

        let pathLabel = NSTextField(labelWithString: "토큰 파일 경로")
        pathLabel.frame = NSRect(x: margin, y: 116, width: fieldWidth, height: 18)
        content.addSubview(pathLabel)

        tokenFilePathField.frame = NSRect(x: margin, y: 88, width: fieldWidth, height: 24)
        tokenFilePathField.placeholderString = AppSettings.defaultTokenFilePath
        content.addSubview(tokenFilePathField)

        autoStartCheckbox.frame = NSRect(x: margin, y: 54, width: fieldWidth, height: 20)
        content.addSubview(autoStartCheckbox)

        let cancelButton = NSButton(title: "취소", target: self, action: #selector(handleCancel))
        cancelButton.bezelStyle = .rounded
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.frame = NSRect(x: 272, y: 14, width: 80, height: 30)
        content.addSubview(cancelButton)

        let saveButton = NSButton(title: "저장", target: self, action: #selector(handleSave))
        saveButton.bezelStyle = .rounded
        saveButton.keyEquivalent = "\r"
        saveButton.frame = NSRect(x: 360, y: 14, width: 80, height: 30)
        content.addSubview(saveButton)

        serverURLField.nextKeyView = tokenField
        tokenField.nextKeyView = tokenFilePathField
        tokenFilePathField.nextKeyView = autoStartCheckbox
    }

    @objc private func handleCancel() {
        window?.close()
    }

    @objc private func handleSave() {
        let url = serverURLField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = tokenField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let tokenPath = tokenFilePathField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let autoStart = (autoStartCheckbox.state == .on)

        window?.close()
        onSave?(url, token, tokenPath, autoStart)
    }
}
