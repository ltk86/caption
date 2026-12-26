import SwiftUI
import UIKit

enum AppPalette {
    static let bg = Color(red: 9/255, green: 10/255, blue: 15/255)
    static let card = Color(red: 20/255, green: 22/255, blue: 30/255)
    static let cardStroke = Color.white.opacity(0.08)
    static let accent = Color(red: 0.22, green: 0.58, blue: 1.0)
    static let cyan = Color(red: 0.20, green: 0.80, blue: 0.98)
    static let green = Color(red: 0.29, green: 0.87, blue: 0.50)
    static let amber = Color(red: 0.98, green: 0.75, blue: 0.14)
    static let red = Color(red: 1.0, green: 0.42, blue: 0.42)
    static let subtext = Color.white.opacity(0.55)
}

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var wsClient = CaptionWebSocketClient()
    @StateObject private var pipManager = SubtitlePiPManager()

    @AppStorage("caption_ws_url") private var wsUrl: String = CaptionConfig.wsUrl
    @AppStorage("caption_token") private var token: String = CaptionConfig.token
    @AppStorage("caption_src_lang") private var srcLang: String = CaptionConfig.srcLang
    @AppStorage("pip_font_size") private var pipFontSizeRaw: String = PiPFontSize.medium.rawValue
    @AppStorage("pip_show_original") private var pipShowOriginal: Bool = false
    @AppStorage("overlay_bg_opacity") private var overlayBgOpacity: Double = 0.55
    @AppStorage("overlay_text_opacity") private var overlayTextOpacity: Double = 1.0
    @AppStorage("overlay_bottom_padding") private var overlayBottomPadding: Double = 28.0

    @State private var showSettings: Bool = false
    @State private var showHistory: Bool = false
    @State private var showBrowser: Bool = false
    @State private var copiedToast: Bool = false

    private var selectedFontSize: PiPFontSize {
        PiPFontSize(rawValue: pipFontSizeRaw) ?? .medium
    }

    private let quickLanguageOptions: [(label: String, native: String, code: String)] = [
        ("일본어", "日本語", "ja-JP"),
        ("영어", "English", "en-US"),
        ("한국어", "한국어", "ko-KR")
    ]

    private let languageOptions: [(label: String, code: String)] = [
        ("영어 (en-US)", "en-US"),
        ("한국어 (ko-KR)", "ko-KR"),
        ("일본어 (ja-JP)", "ja-JP"),
        ("중국어 (zh-CN)", "zh-CN"),
        ("스페인어 (es-ES)", "es-ES"),
        ("프랑스어 (fr-FR)", "fr-FR"),
        ("독일어 (de-DE)", "de-DE")
    ]

    var body: some View {
        ZStack {
            backgroundLayer

            ScrollView(showsIndicators: false) {
                VStack(spacing: 22) {
                    headerBar
                    subtitleStage
                    languageSection
                    actionSection
                }
                .padding(.horizontal, 20)
                .padding(.top, 14)
                .padding(.bottom, 28)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: wsClient.isBroadcastConnected)
        .animation(.easeInOut(duration: 0.2), value: pipManager.isPiPActive)
        .onAppear {
            if wsUrl.isEmpty { wsUrl = CaptionConfig.wsUrl }
            if token.isEmpty { token = CaptionConfig.token }
            if srcLang.isEmpty { srcLang = CaptionConfig.srcLang }
            pipManager.applyStyle(fontSize: selectedFontSize, showOriginal: pipShowOriginal)
            wsClient.onSubtitleUpdate = { prev, cur, orig, final in
                pipManager.updateSubtitle(prevLine: prev, curLine: cur, original: orig, isFinal: final)
            }
            wsClient.onStatusUpdate = { msg, _ in
                pipManager.updateStatusHint(msg)
            }
            wsClient.connect(urlString: wsUrl, token: token, srcLang: srcLang)
            UIApplication.shared.isIdleTimerDisabled = true
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
        }
        .onChange(of: scenePhase) { newPhase in
            switch newPhase {
            case .active:
                wsClient.ensureConnected()
                UIApplication.shared.isIdleTimerDisabled = true
            case .inactive, .background:
                UIApplication.shared.isIdleTimerDisabled = false
            @unknown default:
                break
            }
        }
        .onChange(of: srcLang) { newLang in
            wsClient.updateLanguage(newLang)
        }
        .onChange(of: pipFontSizeRaw) { _ in
            pipManager.applyStyle(fontSize: selectedFontSize, showOriginal: pipShowOriginal)
        }
        .onChange(of: pipShowOriginal) { newVal in
            pipManager.applyStyle(fontSize: selectedFontSize, showOriginal: newVal)
        }
        .sheet(isPresented: $showSettings) {
            SettingsSheet(
                wsUrl: $wsUrl,
                token: $token,
                srcLang: $srcLang,
                pipFontSizeRaw: $pipFontSizeRaw,
                pipShowOriginal: $pipShowOriginal,
                overlayBgOpacity: $overlayBgOpacity,
                overlayTextOpacity: $overlayTextOpacity,
                overlayBottomPadding: $overlayBottomPadding,
                languageOptions: languageOptions,
                wsClient: wsClient
            )
            .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showHistory) {
            CaptionHistorySheet(wsClient: wsClient)
                .preferredColorScheme(.dark)
        }
        .fullScreenCover(isPresented: $showBrowser) {
            BrowserPlayerView(
                wsClient: wsClient,
                wsUrl: $wsUrl,
                token: $token,
                srcLang: $srcLang,
                pipFontSizeRaw: $pipFontSizeRaw,
                pipShowOriginal: $pipShowOriginal,
                overlayBgOpacity: $overlayBgOpacity,
                overlayTextOpacity: $overlayTextOpacity,
                overlayBottomPadding: $overlayBottomPadding,
                languageOptions: languageOptions
            )
            .preferredColorScheme(.dark)
        }
    }

    // MARK: - Background

    private var backgroundLayer: some View {
        ZStack {
            AppPalette.bg
            RadialGradient(
                colors: [AppPalette.cyan.opacity(0.14), .clear],
                center: .topLeading,
                startRadius: 20,
                endRadius: 380
            )
            RadialGradient(
                colors: [AppPalette.accent.opacity(0.10), .clear],
                center: .topTrailing,
                startRadius: 20,
                endRadius: 340
            )
        }
        .ignoresSafeArea()
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 8) {
                Text("실시간 자막")
                    .font(.system(size: 28, weight: .bold, design: .rounded))
                    .foregroundColor(.white)

                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    wsClient.connect(urlString: wsUrl, token: token, srcLang: srcLang)
                } label: {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(statusColor)
                            .frame(width: 7, height: 7)
                            .shadow(color: statusColor.opacity(0.75), radius: 4)
                        Text(pipManager.pipError ?? wsClient.statusText)
                            .font(.caption.weight(.medium))
                            .foregroundColor(statusColor)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(statusColor.opacity(0.12))
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("연결 상태, 누르면 다시 연결")
            }

            Spacer(minLength: 8)

            headerIconButton(
                systemName: "clock.arrow.circlepath",
                label: "자막 기록",
                showBadge: !wsClient.history.isEmpty
            ) {
                showHistory = true
            }

            headerIconButton(
                systemName: "gearshape.fill",
                label: "설정",
                showBadge: false
            ) {
                showSettings = true
            }
        }
    }

    private func headerIconButton(
        systemName: String,
        label: String,
        showBadge: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            ZStack(alignment: .topTrailing) {
                Image(systemName: systemName)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 42, height: 42)
                    .background(Color.white.opacity(0.08))
                    .clipShape(Circle())
                    .overlay(Circle().stroke(AppPalette.cardStroke, lineWidth: 1))

                if showBadge {
                    Circle()
                        .fill(AppPalette.cyan)
                        .frame(width: 8, height: 8)
                        .offset(x: -2, y: 2)
                }
            }
        }
        .accessibilityLabel(label)
    }

    // MARK: - Single Subtitle Stage

    private var subtitleStage: some View {
        ZStack {
            PiPLayerRepresentable(pipManager: pipManager)
                .aspectRatio(960.0 / 300.0, contentMode: .fit)

            VStack {
                HStack {
                    if wsClient.isBroadcastConnected {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(AppPalette.red)
                                .frame(width: 6, height: 6)
                            Text("LIVE")
                                .font(.system(size: 10, weight: .bold, design: .rounded))
                                .foregroundColor(.white)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.black.opacity(0.45))
                        .clipShape(Capsule())
                    }
                    Spacer()
                }
                Spacer()
                HStack {
                    Spacer()
                    if copiedToast {
                        Label("복사됨", systemImage: "checkmark")
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(AppPalette.green.opacity(0.85))
                            .clipShape(Capsule())
                            .transition(.opacity)
                    }
                }
            }
            .padding(10)
            .allowsHitTesting(false)
        }
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(
                    wsClient.isBroadcastConnected
                    ? AppPalette.cyan.opacity(0.32)
                    : AppPalette.cardStroke,
                    lineWidth: 1
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .onTapGesture {
            let target = wsClient.curLine
            guard !target.isEmpty else { return }
            UIPasteboard.general.string = target
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            withAnimation(.easeInOut(duration: 0.15)) {
                copiedToast = true
            }
            Task {
                try? await Task.sleep(nanoseconds: 1_400_000_000)
                withAnimation(.easeInOut(duration: 0.15)) {
                    copiedToast = false
                }
            }
        }
    }

    // MARK: - Language

    private var languageSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                ForEach(quickLanguageOptions, id: \.code) { item in
                    let selected = srcLang == item.code
                    Button {
                        guard srcLang != item.code else { return }
                        UISelectionFeedbackGenerator().selectionChanged()
                        srcLang = item.code
                    } label: {
                        VStack(spacing: 2) {
                            Text(item.label)
                                .font(.subheadline.weight(.semibold))
                                .foregroundColor(selected ? .white : .white.opacity(0.72))
                            Text(item.native)
                                .font(.caption2)
                                .foregroundColor(selected ? AppPalette.cyan : AppPalette.subtext)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(selected ? AppPalette.accent.opacity(0.18) : AppPalette.card)
                        .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 15, style: .continuous)
                                .stroke(selected ? AppPalette.accent.opacity(0.7) : AppPalette.cardStroke, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }

            if !quickLanguageOptions.contains(where: { $0.code == srcLang }) {
                Text("선택된 언어: \(srcLang)")
                    .font(.caption)
                    .foregroundColor(AppPalette.subtext)
                    .padding(.leading, 4)
            }
        }
    }

    // MARK: - 2-Step Actions

    private var actionSection: some View {
        VStack(spacing: 12) {
            ZStack {
                HStack(spacing: 14) {
                    ZStack {
                        Circle()
                            .fill(wsClient.isBroadcastConnected ? AppPalette.green.opacity(0.18) : Color.white.opacity(0.08))
                        if wsClient.isBroadcastConnected {
                            Image(systemName: "checkmark")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundColor(AppPalette.green)
                        } else {
                            Text("1")
                                .font(.system(size: 15, weight: .bold, design: .rounded))
                                .foregroundColor(.white)
                        }
                    }
                    .frame(width: 36, height: 36)

                    VStack(alignment: .leading, spacing: 3) {
                        Text("1단계 · 화면 방송")
                            .font(.body.weight(.semibold))
                            .foregroundColor(.white)
                        Text(wsClient.isBroadcastConnected ? "방송 중 · 눌러서 중지" : "눌러서 '자막 방송' 시작")
                            .font(.footnote)
                            .foregroundColor(AppPalette.subtext)
                    }

                    Spacer(minLength: 8)

                    Text(wsClient.isBroadcastConnected ? "방송 중" : "시작")
                        .font(.footnote.weight(.bold))
                        .foregroundColor(wsClient.isBroadcastConnected ? AppPalette.green : .white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(wsClient.isBroadcastConnected ? AppPalette.green.opacity(0.15) : AppPalette.accent)
                        .clipShape(Capsule())
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 16)
                .allowsHitTesting(false)

                BroadcastPickerRepresentable(transparentOverlay: true)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(AppPalette.card)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(
                        wsClient.isBroadcastConnected
                        ? AppPalette.green.opacity(0.45)
                        : AppPalette.cardStroke,
                        lineWidth: 1
                    )
            )

            Button {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                if pipManager.isPiPActive {
                    pipManager.stopPiP()
                }
                showBrowser = true
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "safari.fill")
                        .font(.system(size: 16, weight: .semibold))
                    Text("2단계 · 내장 브라우저로 보기")
                        .font(.headline)
                }
                .foregroundColor(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
                .background(AppPalette.accent)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
            .buttonStyle(.plain)

            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                pipManager.togglePiP()
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: pipManager.isPiPActive ? "pip.exit" : "pip.enter")
                        .font(.system(size: 14, weight: .semibold))
                    Text(pipManager.isPiPActive ? "PIP 닫기" : "외부 앱용 PIP 띄우기")
                        .font(.subheadline.weight(.semibold))
                }
                .foregroundColor(pipManager.isPiPActive ? AppPalette.green : .white.opacity(0.85))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 13)
                .background(pipManager.isPiPActive ? AppPalette.green.opacity(0.14) : AppPalette.card)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(
                            pipManager.isPiPActive ? AppPalette.green.opacity(0.45) : AppPalette.cardStroke,
                            lineWidth: 1
                        )
                )
            }
            .buttonStyle(.plain)
        }
    }

    private var statusColor: Color {
        if pipManager.pipError != nil || wsClient.statusLevel == "error" {
            return AppPalette.red
        }
        if wsClient.statusLevel == "warn" {
            return AppPalette.amber
        }
        if wsClient.statusLevel == "ok" {
            return AppPalette.green
        }
        return Color.white.opacity(0.6)
    }
}

struct SettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var wsUrl: String
    @Binding var token: String
    @Binding var srcLang: String
    @Binding var pipFontSizeRaw: String
    @Binding var pipShowOriginal: Bool
    @Binding var overlayBgOpacity: Double
    @Binding var overlayTextOpacity: Double
    @Binding var overlayBottomPadding: Double
    let languageOptions: [(label: String, code: String)]
    @ObservedObject var wsClient: CaptionWebSocketClient

    @State private var isTesting: Bool = false
    @State private var testResult: (ok: Bool, message: String)?

    var body: some View {
        NavigationStack {
            Form {
                Section("자막 표시") {
                    Picker("글자 크기", selection: $pipFontSizeRaw) {
                        ForEach(PiPFontSize.allCases) { size in
                            Text(size.label).tag(size.rawValue)
                        }
                    }
                    .pickerStyle(.segmented)

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("배경 투명도")
                            Spacer()
                            Text(overlayBgOpacity <= 0.01 ? "투명" : "\(Int((overlayBgOpacity * 100).rounded()))%")
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.gray)
                        }
                        Slider(value: $overlayBgOpacity, in: 0.0...0.90, step: 0.05)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("글자 투명도")
                            Spacer()
                            Text("\(Int((overlayTextOpacity * 100).rounded()))%")
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.gray)
                        }
                        Slider(value: $overlayTextOpacity, in: 0.40...1.0, step: 0.05)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("하단 위치")
                            Spacer()
                            Text("\(Int(overlayBottomPadding.rounded()))pt")
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.gray)
                        }
                        Slider(value: $overlayBottomPadding, in: 8.0...140.0, step: 4.0)
                    }

                    Toggle("원문 함께 보기", isOn: $pipShowOriginal)
                }

                Section("언어") {
                    Picker("원본 언어", selection: $srcLang) {
                        ForEach(languageOptions, id: \.code) { item in
                            Text(item.label).tag(item.code)
                        }
                    }
                }

                Section("서버 연결") {
                    TextField("서버 주소 (wss://...)", text: $wsUrl)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("접속 비밀번호", text: $token)

                    Button {
                        isTesting = true
                        testResult = nil
                        Task {
                            let res = await wsClient.testServerHealth(urlString: wsUrl, token: token)
                            testResult = res
                            isTesting = false
                        }
                    } label: {
                        HStack {
                            Text(isTesting ? "연결 확인 중..." : "서버 연결 테스트")
                            Spacer()
                            if isTesting {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(isTesting)

                    if let testResult {
                        Text(testResult.message)
                            .font(.caption)
                            .foregroundColor(testResult.ok ? AppPalette.green : AppPalette.red)
                    }

                    Button("저장 및 다시 연결") {
                        wsClient.connect(urlString: wsUrl, token: token, srcLang: srcLang)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }

                Section("서명 정보") {
                    Text("무료 Apple Personal Team 서명은 7일마다 만료됩니다. 실행되지 않으면 맥에서 다시 설치해 주세요.")
                        .font(.caption)
                        .foregroundColor(.gray)
                }
            }
            .navigationTitle("설정")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("닫기") { dismiss() }
                }
            }
        }
    }
}

private struct CaptionHistorySheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var wsClient: CaptionWebSocketClient
    @State private var copiedId: UUID?
    @State private var copiedAll: Bool = false

    var body: some View {
        NavigationStack {
            Group {
                if wsClient.history.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "captions.bubble")
                            .font(.largeTitle)
                            .foregroundColor(.gray)
                        Text("아직 기록된 확정 자막이 없습니다.")
                            .font(.subheadline)
                            .foregroundColor(.gray)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(wsClient.history) { item in
                        Button {
                            let content = item.original.isEmpty
                                ? item.translated
                                : "\(item.translated)\n(\(item.original))"
                            UIPasteboard.general.string = content
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            copiedId = item.id
                            Task {
                                try? await Task.sleep(nanoseconds: 1_200_000_000)
                                if copiedId == item.id {
                                    copiedId = nil
                                }
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    Text(item.timestamp)
                                        .font(.caption2.monospacedDigit())
                                        .foregroundColor(.gray)
                                    Spacer()
                                    if copiedId == item.id {
                                        Text("복사됨")
                                            .font(.caption2.bold())
                                            .foregroundColor(AppPalette.green)
                                    }
                                }
                                Text(item.translated)
                                    .font(.body.weight(.semibold))
                                    .foregroundColor(.white)
                                if !item.original.isEmpty {
                                    Text(item.original)
                                        .font(.caption)
                                        .foregroundColor(.gray)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }
            }
            .navigationTitle("자막 기록 (\(wsClient.history.count))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if !wsClient.history.isEmpty {
                        Button("비우기", role: .destructive) {
                            wsClient.clearHistory()
                        }
                    }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if !wsClient.history.isEmpty {
                        Button(copiedAll ? "복사됨" : "전체 복사") {
                            let allText = wsClient.history.reversed().map { item in
                                item.original.isEmpty
                                    ? "[\(item.timestamp)] \(item.translated)"
                                    : "[\(item.timestamp)] \(item.translated) (\(item.original))"
                            }.joined(separator: "\n")
                            UIPasteboard.general.string = allText
                            copiedAll = true
                            Task {
                                try? await Task.sleep(nanoseconds: 1_500_000_000)
                                copiedAll = false
                            }
                        }
                    }
                    Button("닫기") { dismiss() }
                }
            }
        }
    }
}
