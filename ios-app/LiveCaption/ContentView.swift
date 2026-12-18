import SwiftUI

struct ContentView: View {
    @StateObject private var wsClient = CaptionWebSocketClient()
    @StateObject private var pipManager = SubtitlePiPManager()

    @AppStorage("caption_ws_url") private var wsUrl: String = CaptionConfig.wsUrl
    @AppStorage("caption_token") private var token: String = CaptionConfig.token
    @AppStorage("caption_src_lang") private var srcLang: String = CaptionConfig.srcLang
    @State private var showSettings: Bool = false

    private let quickLanguageOptions: [(label: String, code: String)] = [
        ("일본어", "ja-JP"),
        ("영어", "en-US"),
        ("한국어", "ko-KR")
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
        ScrollView {
            VStack(spacing: 16) {
                headerBar
                subtitlePreviewCard
                pipHostPreview
                actionControls
                settingsDisclosure
            }
            .padding(20)
        }
        .background(Color(red: 11/255, green: 11/255, blue: 15/255).ignoresSafeArea())
        .onAppear {
            if wsUrl.isEmpty { wsUrl = CaptionConfig.wsUrl }
            if token.isEmpty { token = CaptionConfig.token }
            if srcLang.isEmpty { srcLang = CaptionConfig.srcLang }
            wsClient.connect(urlString: wsUrl, token: token, srcLang: srcLang)
        }
        .onChange(of: srcLang) { newLang in
            wsClient.updateLanguage(newLang)
        }
        .onChange(of: wsClient.prevLine) { _ in syncPiP() }
        .onChange(of: wsClient.curLine) { _ in syncPiP() }
        .onChange(of: wsClient.isFinal) { _ in syncPiP() }
    }

    private var headerBar: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text("실시간 한글 자막")
                    .font(.headline)
                    .foregroundColor(.white)
                Text(pipManager.pipError ?? wsClient.statusText)
                    .font(.caption)
                    .foregroundColor(statusColor)
            }
            Spacer()
            Button(wsClient.isConnected ? "재연결" : "연결") {
                wsClient.connect(urlString: wsUrl, token: token, srcLang: srcLang)
            }
            .buttonStyle(.bordered)
            .tint(.blue)
        }
    }

    private var subtitlePreviewCard: some View {
        VStack(spacing: 8) {
            Text(wsClient.prevLine.isEmpty ? " " : wsClient.prevLine)
                .font(.subheadline)
                .foregroundColor(.white.opacity(0.5))
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
            Text(wsClient.curLine.isEmpty ? "1단계 화면 방송 시작 후 유튜브를 재생하세요" : wsClient.curLine)
                .font(.title3.bold())
                .foregroundColor(wsClient.isFinal ? .white : .gray)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
        }
        .padding(16)
        .frame(minHeight: 110)
        .background(Color(red: 22/255, green: 22/255, blue: 28/255))
        .cornerRadius(14)
    }

    private var pipHostPreview: some View {
        PiPLayerRepresentable(pipManager: pipManager)
            .frame(height: 90)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color.white.opacity(0.12), lineWidth: 1)
            )
    }

    private var actionControls: some View {
        VStack(spacing: 12) {
            Picker("원본 언어", selection: $srcLang) {
                ForEach(quickLanguageOptions, id: \.code) { item in
                    Text(item.label).tag(item.code)
                }
            }
            .pickerStyle(.segmented)

            HStack(spacing: 12) {
                BroadcastPickerRepresentable()
                    .frame(width: 52, height: 52)
                    .background(Color(red: 36/255, green: 36/255, blue: 46/255))
                    .clipShape(RoundedRectangle(cornerRadius: 12))

                VStack(alignment: .leading, spacing: 2) {
                    Text("1단계 · 화면 방송 시작")
                        .font(.subheadline.bold())
                        .foregroundColor(.white)
                    Text("왼쪽 아이콘을 눌러 '자막 방송' 시작")
                        .font(.caption)
                        .foregroundColor(.gray)
                }
                Spacer()
            }
            .padding(12)
            .background(Color(red: 26/255, green: 26/255, blue: 32/255))
            .cornerRadius(12)

            Button {
                pipManager.togglePiP()
            } label: {
                Text(pipManager.isPiPActive ? "PIP 종료" : "2단계 · 자막 PIP 띄우기")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
            }
            .buttonStyle(.borderedProminent)
            .tint(.blue)
        }
    }

    private var settingsDisclosure: some View {
        DisclosureGroup("서버 설정", isExpanded: $showSettings) {
            VStack(alignment: .leading, spacing: 10) {
                TextField("서버 주소 (wss://...)", text: $wsUrl)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(10)
                    .background(Color(red: 26/255, green: 26/255, blue: 32/255))
                    .cornerRadius(8)

                SecureField("접속 비밀번호", text: $token)
                    .padding(10)
                    .background(Color(red: 26/255, green: 26/255, blue: 32/255))
                    .cornerRadius(8)

                Picker("원본 언어", selection: $srcLang) {
                    ForEach(languageOptions, id: \.code) { item in
                        Text(item.label).tag(item.code)
                    }
                }
                .pickerStyle(.menu)

                Button("설정 저장 및 다시 연결") {
                    wsClient.connect(urlString: wsUrl, token: token, srcLang: srcLang)
                }
                .buttonStyle(.bordered)
            }
            .padding(.top, 8)
        }
        .foregroundColor(.gray)
    }

    private var statusColor: Color {
        if pipManager.pipError != nil || wsClient.statusLevel == "error" {
            return Color(red: 1.0, green: 0.42, blue: 0.42)
        }
        if wsClient.statusLevel == "warn" {
            return Color(red: 0.98, green: 0.75, blue: 0.14)
        }
        if wsClient.statusLevel == "ok" {
            return Color(red: 0.29, green: 0.87, blue: 0.50)
        }
        return .gray
    }

    private func syncPiP() {
        pipManager.updateSubtitle(
            prevLine: wsClient.prevLine,
            curLine: wsClient.curLine,
            isFinal: wsClient.isFinal
        )
    }
}
