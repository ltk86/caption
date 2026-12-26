import AppKit
import CoreGraphics

final class MenuSliderView: NSView {
    private let valueLabel: NSTextField
    private let slider: NSSlider
    private let formatter: (Double) -> String
    var onValueChanged: ((Double) -> Void)?

    init(
        title: String,
        minValue: Double,
        maxValue: Double,
        initialValue: Double,
        formatter: @escaping (Double) -> String
    ) {
        self.formatter = formatter
        self.valueLabel = NSTextField(labelWithString: formatter(initialValue))
        self.slider = NSSlider(
            value: initialValue,
            minValue: minValue,
            maxValue: maxValue,
            target: nil,
            action: nil
        )
        super.init(frame: NSRect(x: 0, y: 0, width: 220, height: 48))

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = NSFont.menuFont(ofSize: 12)
        titleLabel.textColor = .labelColor
        titleLabel.frame = NSRect(x: 16, y: 26, width: 120, height: 16)
        addSubview(titleLabel)

        valueLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        valueLabel.textColor = .secondaryLabelColor
        valueLabel.alignment = .right
        valueLabel.frame = NSRect(x: 138, y: 26, width: 66, height: 16)
        addSubview(valueLabel)

        slider.frame = NSRect(x: 16, y: 4, width: 188, height: 20)
        slider.isContinuous = true
        slider.target = self
        slider.action = #selector(sliderDidChange(_:))
        addSubview(slider)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setValue(_ value: Double) {
        slider.doubleValue = value
        valueLabel.stringValue = formatter(value)
    }

    @objc private func sliderDidChange(_ sender: NSSlider) {
        let value = sender.doubleValue
        valueLabel.stringValue = formatter(value)
        onValueChanged?(value)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let settings = AppSettings.shared
    private let captionStore = CaptionStore()
    private let webSocketClient = WebSocketClient()
    private let audioCapture = SystemAudioCapture()

    private var overlayPanel: OverlayPanel!
    private var settingsWindowController: SettingsWindowController?
    private var statusItem: NSStatusItem!

    private var statusInfoMenuItem: NSMenuItem!
    private var startStopMenuItem: NSMenuItem!
    private var languageSubmenu: NSMenu!
    private var fontSizeMenuItem: NSMenuItem!
    private var fontSizeSubmenu: NSMenu!
    private var fontSizeSliderView: MenuSliderView!
    private var opacityMenuItem: NSMenuItem!
    private var opacitySubmenu: NSMenu!
    private var opacitySliderView: MenuSliderView!
    private var showOriginalMenuItem: NSMenuItem!
    private var clickThroughMenuItem: NSMenuItem!
    private var autoStartMenuItem: NSMenuItem!
    private var toggleOverlayMenuItem: NSMenuItem!

    private var isRunning = false

    private let fontSizePresets: [Double] = [16, 20, 24, 28, 36, 48, 64]
    private let opacityPresets: [Int] = [0, 20, 35, 50, 70, 85, 100]

    func applicationDidFinishLaunching(_ notification: Notification) {
        overlayPanel = OverlayPanel()
        applyVisualSettingsToOverlay()

        captionStore.onChange = { [weak self] in
            self?.syncOverlayContent()
        }

        setupAudioAndWebSocketCallbacks()
        setupOverlayHoverCallbacks()
        setupStatusBarMenu()

        overlayPanel.orderFrontRegardless()
        syncMenuState()

        if settings.autoStart {
            startSession()
        } else {
            captionStore.setPrimaryStatus(level: .info, message: "대기 중 (메뉴바에서 시작을 선택하세요)")
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        audioCapture.stop()
        webSocketClient.shutdown()
    }

    // MARK: - Pipeline Wiring

    private func setupAudioAndWebSocketCallbacks() {
        audioCapture.onPCMChunk = { [weak self] chunk in
            self?.webSocketClient.sendPCM(chunk)
        }

        audioCapture.onSilenceStateChanged = { [weak self] isSilent in
            guard let self = self, self.isRunning else { return }
            self.captionStore.setSilenceWarning(isSilent)
        }

        audioCapture.onPermissionRequired = { [weak self] guideMessage in
            guard let self = self else { return }
            self.stopSession(keepStatus: true)
            self.captionStore.setPrimaryStatus(level: .error, message: guideMessage)
        }

        audioCapture.onCaptureError = { [weak self] errorMessage in
            guard let self = self else { return }
            self.stopSession(keepStatus: true)
            self.captionStore.setPrimaryStatus(level: .error, message: errorMessage)
        }

        webSocketClient.onCaption = { [weak self] text, original, isFinal in
            self?.captionStore.receiveCaption(text: text, original: original, isFinal: isFinal)
        }

        webSocketClient.onStatus = { [weak self] level, message in
            self?.captionStore.setPrimaryStatus(level: level, message: message)
        }

        webSocketClient.onAuthFailed = { [weak self] in
            guard let self = self else { return }
            self.isRunning = false
            self.audioCapture.stop()
            self.captionStore.setSilenceWarning(false)
            self.syncMenuState()
        }

        webSocketClient.onConnectionStateChanged = { [weak self] connected in
            if !connected {
                self?.captionStore.setSilenceWarning(false)
            }
        }
    }

    private func startSession() {
        overlayPanel.orderFrontRegardless()

        if !CGPreflightScreenCaptureAccess() {
            _ = CGRequestScreenCaptureAccess()
            isRunning = false
            captionStore.setSilenceWarning(false)
            captionStore.setPrimaryStatus(level: .error, message: SystemAudioCapture.permissionGuideMessage)
            syncMenuState()
            return
        }

        isRunning = true
        captionStore.setSilenceWarning(false)
        syncMenuState()

        let token = settings.resolveAccessToken()
        webSocketClient.start(
            urlString: settings.serverURL,
            token: token,
            srcLang: settings.srcLang
        )
        audioCapture.start()
    }

    private func stopSession(keepStatus: Bool) {
        isRunning = false
        audioCapture.stop()
        webSocketClient.stop()
        captionStore.setSilenceWarning(false)
        if !keepStatus {
            captionStore.setPrimaryStatus(level: .info, message: "중지됨")
        }
        syncMenuState()
    }

    // MARK: - Overlay Sync

    private func applyVisualSettingsToOverlay() {
        overlayPanel.ignoresMouseEvents = settings.clickThrough
        overlayPanel.overlayView.fontSize = CGFloat(settings.fontSize)
        overlayPanel.overlayView.backgroundOpacity = CGFloat(settings.backgroundOpacity)
        overlayPanel.overlayView.showOriginal = settings.showOriginal
        overlayPanel.overlayView.clickThrough = settings.clickThrough
        syncOverlayContent()
    }

    private func syncOverlayContent() {
        overlayPanel.overlayView.entries = captionStore.displayEntries
        overlayPanel.overlayView.statusMessage = captionStore.effectiveStatus
    }

    // MARK: - Overlay Hover Callbacks

    private func setupOverlayHoverCallbacks() {
        let overlayView = overlayPanel.overlayView

        overlayView.onToggleStartStop = { [weak self] in
            self?.handleToggleStartStop()
        }

        overlayView.onAdjustFontSize = { [weak self] delta in
            guard let self = self else { return }
            self.applyFontSize(self.settings.fontSize + delta)
        }

        overlayView.onRequestLanguageMenu = { [weak self] anchorView in
            guard let self = self else { return }
            let menu = self.buildLanguagePopupMenu()
            self.overlayPanel.overlayView.presentPopupMenu(menu, anchoredTo: anchorView)
        }

        overlayView.onBuildSettingsMenu = { [weak self] in
            guard let self = self else { return NSMenu() }
            return self.buildOverlaySettingsPopupMenu()
        }

        overlayView.onHideOverlay = { [weak self] in
            self?.handleToggleOverlayVisibility()
        }
    }

    private func shortLanguageLabel(for code: String) -> String {
        let lower = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.hasPrefix("ja") { return "일본어" }
        if lower.hasPrefix("en") { return "영어" }
        if lower.hasPrefix("ko") { return "한국어" }
        if lower.hasPrefix("zh") { return "중국어" }
        if lower.hasPrefix("es") { return "스페인어" }
        if lower.hasPrefix("fr") { return "프랑스어" }
        if lower.hasPrefix("de") { return "독일어" }
        let prefix = code.split(separator: "-").first.map(String.init) ?? code
        return prefix.isEmpty ? "언어" : prefix.uppercased()
    }

    private func buildLanguagePopupMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        populateLanguageMenu(menu)
        return menu
    }

    private func buildOverlaySettingsPopupMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        let statusTitle = isRunning ? "상태: 실행 중 (\(settings.srcLang))" : "상태: 중지됨"
        let statusItem = NSMenuItem(title: statusTitle, action: nil, keyEquivalent: "")
        statusItem.isEnabled = false
        menu.addItem(statusItem)

        menu.addItem(.separator())

        let fontSlider = MenuSliderView(
            title: "글자 크기",
            minValue: AppSettings.minFontSize,
            maxValue: AppSettings.maxFontSize,
            initialValue: settings.fontSize,
            formatter: { "\(Int($0.rounded())) pt" }
        )
        fontSlider.onValueChanged = { [weak self] newValue in
            self?.applyFontSize(newValue)
        }
        let fontSliderItem = NSMenuItem()
        fontSliderItem.view = fontSlider
        menu.addItem(fontSliderItem)

        let opacitySlider = MenuSliderView(
            title: "배경 불투명도",
            minValue: 0,
            maxValue: 100,
            initialValue: (settings.backgroundOpacity * 100.0).rounded(),
            formatter: { "\(Int($0.rounded()))%" }
        )
        opacitySlider.onValueChanged = { [weak self] percent in
            self?.applyBackgroundOpacity(percent / 100.0)
        }
        let opacitySliderItem = NSMenuItem()
        opacitySliderItem.view = opacitySlider
        menu.addItem(opacitySliderItem)

        menu.addItem(.separator())

        let showOrig = NSMenuItem(title: "원문 같이 보기", action: #selector(handleToggleShowOriginal), keyEquivalent: "")
        showOrig.target = self
        showOrig.state = settings.showOriginal ? .on : .off
        menu.addItem(showOrig)

        let clickThrough = NSMenuItem(title: "클릭 통과 (창 뒤 클릭 허용)", action: #selector(handleToggleClickThrough), keyEquivalent: "")
        clickThrough.target = self
        clickThrough.state = settings.clickThrough ? .on : .off
        menu.addItem(clickThrough)

        let clearItem = NSMenuItem(title: "자막 기록 지우기", action: #selector(handleClearCaptions), keyEquivalent: "")
        clearItem.target = self
        menu.addItem(clearItem)

        let settingsItem = NSMenuItem(title: "서버·비밀번호 설정...", action: #selector(handleOpenSettings), keyEquivalent: "")
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        let hideItem = NSMenuItem(title: "오버레이 창 숨기기", action: #selector(handleToggleOverlayVisibility), keyEquivalent: "")
        hideItem.target = self
        menu.addItem(hideItem)

        let quitItem = NSMenuItem(title: "종료", action: #selector(handleQuit), keyEquivalent: "")
        quitItem.target = self
        menu.addItem(quitItem)

        return menu
    }

    // MARK: - Status Bar Menu

    private func setupStatusBarMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        updateStatusBarIcon()

        let menu = NSMenu()
        menu.autoenablesItems = false

        statusInfoMenuItem = NSMenuItem(title: "상태: 대기 중", action: nil, keyEquivalent: "")
        statusInfoMenuItem.isEnabled = false
        menu.addItem(statusInfoMenuItem)

        startStopMenuItem = NSMenuItem(title: "시작", action: #selector(handleToggleStartStop), keyEquivalent: "")
        startStopMenuItem.target = self
        menu.addItem(startStopMenuItem)

        menu.addItem(.separator())

        let languageItem = NSMenuItem(title: "원본 언어", action: nil, keyEquivalent: "")
        languageSubmenu = NSMenu()
        languageSubmenu.autoenablesItems = false
        languageItem.submenu = languageSubmenu
        menu.addItem(languageItem)
        rebuildLanguageMenu()

        fontSizeMenuItem = NSMenuItem(title: "글자 크기", action: nil, keyEquivalent: "")
        fontSizeSubmenu = NSMenu()
        fontSizeSubmenu.autoenablesItems = false
        fontSizeMenuItem.submenu = fontSizeSubmenu
        menu.addItem(fontSizeMenuItem)
        buildFontSizeSubmenu()

        opacityMenuItem = NSMenuItem(title: "배경 불투명도", action: nil, keyEquivalent: "")
        opacitySubmenu = NSMenu()
        opacitySubmenu.autoenablesItems = false
        opacityMenuItem.submenu = opacitySubmenu
        menu.addItem(opacityMenuItem)
        buildOpacitySubmenu()

        showOriginalMenuItem = NSMenuItem(
            title: "원문 같이 보기",
            action: #selector(handleToggleShowOriginal),
            keyEquivalent: ""
        )
        showOriginalMenuItem.target = self
        menu.addItem(showOriginalMenuItem)

        clickThroughMenuItem = NSMenuItem(
            title: "클릭 통과 (창 뒤 클릭 허용)",
            action: #selector(handleToggleClickThrough),
            keyEquivalent: ""
        )
        clickThroughMenuItem.target = self
        menu.addItem(clickThroughMenuItem)

        autoStartMenuItem = NSMenuItem(
            title: "실행 시 자동 시작",
            action: #selector(handleToggleAutoStart),
            keyEquivalent: ""
        )
        autoStartMenuItem.target = self
        menu.addItem(autoStartMenuItem)

        menu.addItem(.separator())

        toggleOverlayMenuItem = NSMenuItem(
            title: "오버레이 창 표시",
            action: #selector(handleToggleOverlayVisibility),
            keyEquivalent: ""
        )
        toggleOverlayMenuItem.target = self
        menu.addItem(toggleOverlayMenuItem)

        let clearItem = NSMenuItem(title: "자막 기록 지우기", action: #selector(handleClearCaptions), keyEquivalent: "")
        clearItem.target = self
        menu.addItem(clearItem)

        let settingsItem = NSMenuItem(
            title: "서버·비밀번호 설정...",
            action: #selector(handleOpenSettings),
            keyEquivalent: ","
        )
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "종료", action: #selector(handleQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    private func updateStatusBarIcon() {
        guard let button = statusItem?.button else { return }
        let symbolName = isRunning ? "captions.bubble.fill" : "captions.bubble"
        if let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "CaptionOverlay") {
            image.isTemplate = true
            button.image = image
            button.title = ""
        } else {
            button.image = nil
            button.title = "CC"
        }
        button.toolTip = isRunning ? "CaptionOverlay (실행 중)" : "CaptionOverlay (중지됨)"
    }

    private func rebuildLanguageMenu() {
        populateLanguageMenu(languageSubmenu)
    }

    private func populateLanguageMenu(_ targetMenu: NSMenu) {
        targetMenu.removeAllItems()
        let current = settings.srcLang
        var foundCurrent = false

        for lang in AppSettings.supportedLanguages {
            let item = NSMenuItem(title: lang.label, action: #selector(handleSelectLanguage(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = lang.code
            if lang.code == current {
                item.state = .on
                foundCurrent = true
            }
            targetMenu.addItem(item)
        }

        if !foundCurrent {
            targetMenu.addItem(.separator())
            let customCurrent = NSMenuItem(
                title: "사용자 지정 (\(current))",
                action: #selector(handleSelectLanguage(_:)),
                keyEquivalent: ""
            )
            customCurrent.target = self
            customCurrent.representedObject = current
            customCurrent.state = .on
            targetMenu.addItem(customCurrent)
        }

        targetMenu.addItem(.separator())
        let customInput = NSMenuItem(
            title: "직접 입력...",
            action: #selector(handleCustomLanguageInput),
            keyEquivalent: ""
        )
        customInput.target = self
        targetMenu.addItem(customInput)
    }

    private func buildFontSizeSubmenu() {
        fontSizeSubmenu.removeAllItems()

        fontSizeSliderView = MenuSliderView(
            title: "글자 크기",
            minValue: AppSettings.minFontSize,
            maxValue: AppSettings.maxFontSize,
            initialValue: settings.fontSize,
            formatter: { "\(Int($0.rounded())) pt" }
        )
        fontSizeSliderView.onValueChanged = { [weak self] newValue in
            self?.applyFontSize(newValue)
        }

        let sliderItem = NSMenuItem()
        sliderItem.view = fontSizeSliderView
        fontSizeSubmenu.addItem(sliderItem)
        fontSizeSubmenu.addItem(.separator())

        for size in fontSizePresets {
            let intSize = Int(size)
            let title = (intSize == Int(AppSettings.defaultFontSize)) ? "\(intSize) pt (기본)" : "\(intSize) pt"
            let item = NSMenuItem(title: title, action: #selector(handleSelectFontSizePreset(_:)), keyEquivalent: "")
            item.target = self
            item.tag = intSize
            fontSizeSubmenu.addItem(item)
        }
    }

    private func buildOpacitySubmenu() {
        opacitySubmenu.removeAllItems()

        opacitySliderView = MenuSliderView(
            title: "배경 불투명도",
            minValue: 0,
            maxValue: 100,
            initialValue: (settings.backgroundOpacity * 100.0).rounded(),
            formatter: { "\(Int($0.rounded()))%" }
        )
        opacitySliderView.onValueChanged = { [weak self] percent in
            self?.applyBackgroundOpacity(percent / 100.0)
        }

        let sliderItem = NSMenuItem()
        sliderItem.view = opacitySliderView
        opacitySubmenu.addItem(sliderItem)
        opacitySubmenu.addItem(.separator())

        for percent in opacityPresets {
            let title: String
            if percent == 0 {
                title = "0% (완전 투명)"
            } else if percent == Int((AppSettings.defaultBackgroundOpacity * 100.0).rounded()) {
                title = "\(percent)% (기본)"
            } else {
                title = "\(percent)%"
            }
            let item = NSMenuItem(title: title, action: #selector(handleSelectOpacityPreset(_:)), keyEquivalent: "")
            item.target = self
            item.tag = percent
            opacitySubmenu.addItem(item)
        }
    }

    private func syncMenuState() {
        updateStatusBarIcon()

        statusInfoMenuItem.title = isRunning ? "상태: 실행 중 (\(settings.srcLang))" : "상태: 중지됨"
        startStopMenuItem.title = isRunning ? "중지" : "시작"

        let currentFontInt = Int(settings.fontSize.rounded())
        fontSizeMenuItem.title = "글자 크기 (\(currentFontInt) pt)"
        fontSizeSliderView.setValue(settings.fontSize)
        for item in fontSizeSubmenu.items where item.tag > 0 {
            item.state = (item.tag == currentFontInt) ? .on : .off
        }

        let currentOpacityPercent = Int((settings.backgroundOpacity * 100.0).rounded())
        opacityMenuItem.title = "배경 불투명도 (\(currentOpacityPercent)%)"
        opacitySliderView.setValue(Double(currentOpacityPercent))
        for item in opacitySubmenu.items where item.action == #selector(handleSelectOpacityPreset(_:)) {
            item.state = (item.tag == currentOpacityPercent) ? .on : .off
        }

        showOriginalMenuItem.state = settings.showOriginal ? .on : .off
        clickThroughMenuItem.state = settings.clickThrough ? .on : .off
        autoStartMenuItem.state = settings.autoStart ? .on : .off
        toggleOverlayMenuItem.state = overlayPanel.isVisible ? .on : .off
        overlayPanel.overlayView.updateControlState(
            isRunning: isRunning,
            shortLanguageLabel: shortLanguageLabel(for: settings.srcLang)
        )

        rebuildLanguageMenu()
    }

    private func applyFontSize(_ size: Double) {
        settings.fontSize = size
        overlayPanel.overlayView.fontSize = CGFloat(settings.fontSize)
        let currentFontInt = Int(settings.fontSize.rounded())
        fontSizeMenuItem.title = "글자 크기 (\(currentFontInt) pt)"
        fontSizeSliderView.setValue(settings.fontSize)
        for item in fontSizeSubmenu.items where item.tag > 0 {
            item.state = (item.tag == currentFontInt) ? .on : .off
        }
    }

    private func applyBackgroundOpacity(_ opacity: Double) {
        settings.backgroundOpacity = opacity
        overlayPanel.overlayView.backgroundOpacity = CGFloat(settings.backgroundOpacity)
        let percent = Int((settings.backgroundOpacity * 100.0).rounded())
        opacityMenuItem.title = "배경 불투명도 (\(percent)%)"
        opacitySliderView.setValue(Double(percent))
        for item in opacitySubmenu.items where item.action == #selector(handleSelectOpacityPreset(_:)) {
            item.state = (item.tag == percent) ? .on : .off
        }
    }

    // MARK: - Actions

    @objc private func handleToggleStartStop() {
        if isRunning {
            stopSession(keepStatus: false)
        } else {
            startSession()
        }
    }

    @objc private func handleSelectLanguage(_ sender: NSMenuItem) {
        guard let code = sender.representedObject as? String else { return }
        settings.srcLang = code
        webSocketClient.updateLanguage(code)
        syncMenuState()
    }

    @objc private func handleCustomLanguageInput() {
        let alert = NSAlert()
        alert.messageText = "원본 언어 코드 직접 입력"
        alert.informativeText = "언어 코드를 입력하세요. 예: nl-NL, en-GB, zh-TW"
        alert.addButton(withTitle: "적용")
        alert.addButton(withTitle: "취소")

        let inputField = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        inputField.stringValue = settings.srcLang
        inputField.placeholderString = "예: nl-NL"
        alert.accessoryView = inputField

        NSApp.activate()
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            let trimmed = inputField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                settings.srcLang = trimmed
                webSocketClient.updateLanguage(trimmed)
                syncMenuState()
            }
        }
    }

    @objc private func handleSelectFontSizePreset(_ sender: NSMenuItem) {
        applyFontSize(Double(sender.tag))
        fontSizeSliderView.setValue(settings.fontSize)
    }

    @objc private func handleSelectOpacityPreset(_ sender: NSMenuItem) {
        applyBackgroundOpacity(Double(sender.tag) / 100.0)
        opacitySliderView.setValue(Double(sender.tag))
    }

    @objc private func handleToggleShowOriginal() {
        settings.showOriginal.toggle()
        overlayPanel.overlayView.showOriginal = settings.showOriginal
        syncMenuState()
    }

    @objc private func handleToggleClickThrough() {
        settings.clickThrough.toggle()
        overlayPanel.ignoresMouseEvents = settings.clickThrough
        overlayPanel.overlayView.clickThrough = settings.clickThrough
        syncMenuState()
    }

    @objc private func handleToggleAutoStart() {
        settings.autoStart.toggle()
        syncMenuState()
    }

    @objc private func handleToggleOverlayVisibility() {
        if overlayPanel.isVisible {
            overlayPanel.orderOut(nil)
        } else {
            overlayPanel.orderFrontRegardless()
        }
        syncMenuState()
    }

    @objc private func handleClearCaptions() {
        captionStore.clearCaptions()
    }

    @objc private func handleOpenSettings() {
        if settingsWindowController == nil {
            let controller = SettingsWindowController()
            controller.onSave = { [weak self] url, token, tokenPath, autoStart in
                guard let self = self else { return }
                let oldURL = self.settings.serverURL
                let oldToken = self.settings.resolveAccessToken()

                self.settings.serverURL = url
                self.settings.savedToken = token
                self.settings.tokenFilePath = tokenPath
                self.settings.autoStart = autoStart

                let newToken = self.settings.resolveAccessToken()
                if self.isRunning && (oldURL != self.settings.serverURL || oldToken != newToken) {
                    self.stopSession(keepStatus: true)
                    self.startSession()
                } else {
                    self.syncMenuState()
                }
            }
            settingsWindowController = controller
        }
        settingsWindowController?.show(settings: settings)
    }

    @objc private func handleQuit() {
        NSApp.terminate(nil)
    }
}
