import SwiftUI
import UIKit
@preconcurrency import WebKit

private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var delegate: WKScriptMessageHandler?

    init(delegate: WKScriptMessageHandler) {
        self.delegate = delegate
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        delegate?.userContentController(userContentController, didReceive: message)
    }
}

@MainActor
final class BrowserStore: NSObject, ObservableObject {
    @Published var urlText: String
    @Published var canGoBack: Bool = false
    @Published var canGoForward: Bool = false
    @Published var isLoading: Bool = false
    @Published var isVideoFilled: Bool = false

    let webView: WKWebView
    private let onUrlChanged: (String) -> Void
    private var observations: [NSKeyValueObservation] = []

    init(initialUrl: String, onUrlChanged: @escaping (String) -> Void) {
        let trimmed = initialUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        let startUrl = trimmed.isEmpty ? "https://m.youtube.com" : trimmed
        self.urlText = startUrl
        self.onUrlChanged = onUrlChanged

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.allowsInlineMediaPlayback = true
        config.allowsPictureInPictureMediaPlayback = false
        config.mediaTypesRequiringUserActionForPlayback = []
        config.preferences.isElementFullscreenEnabled = false

        let userScript = WKUserScript(
            source: Self.injectionScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
        config.userContentController.addUserScript(userScript)

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.allowsBackForwardNavigationGestures = true
        webView.backgroundColor = UIColor(red: 9/255, green: 10/255, blue: 15/255, alpha: 1)
        webView.scrollView.backgroundColor = UIColor(red: 9/255, green: 10/255, blue: 15/255, alpha: 1)
        self.webView = webView

        super.init()

        let handler = WeakScriptMessageHandler(delegate: self)
        config.userContentController.add(handler, name: "liveCaptionFillChanged")

        webView.navigationDelegate = self
        webView.uiDelegate = self
        observeWebView()
        load(urlOrQuery: startUrl)
    }

    func load(urlOrQuery raw: String) {
        let resolved = normalizeInput(raw)
        guard let url = URL(string: resolved) else { return }
        urlText = resolved
        onUrlChanged(resolved)
        webView.load(URLRequest(url: url))
    }

    func goBack() {
        if isVideoFilled {
            exitVideoFill()
            return
        }
        webView.goBack()
    }

    func goForward() {
        webView.goForward()
    }

    func reload() {
        webView.reload()
    }

    func toggleVideoFill() {
        webView.evaluateJavaScript("window.__liveCaptionToggleFill && window.__liveCaptionToggleFill();") { _, _ in }
    }

    func exitVideoFill() {
        webView.evaluateJavaScript("window.__liveCaptionToggleFill && window.__liveCaptionToggleFill(true);") { _, _ in }
    }

    private func observeWebView() {
        observations.append(
            webView.observe(\.canGoBack, options: [.initial, .new]) { [weak self] view, _ in
                Task { @MainActor in
                    self?.canGoBack = view.canGoBack
                }
            }
        )
        observations.append(
            webView.observe(\.canGoForward, options: [.initial, .new]) { [weak self] view, _ in
                Task { @MainActor in
                    self?.canGoForward = view.canGoForward
                }
            }
        )
        observations.append(
            webView.observe(\.isLoading, options: [.initial, .new]) { [weak self] view, _ in
                Task { @MainActor in
                    self?.isLoading = view.isLoading
                }
            }
        )
        observations.append(
            webView.observe(\.url, options: [.new]) { [weak self] view, _ in
                Task { @MainActor in
                    guard let self, let abs = view.url?.absoluteString, !abs.isEmpty else { return }
                    self.urlText = abs
                    self.onUrlChanged(abs)
                }
            }
        )
    }

    private func normalizeInput(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return "https://m.youtube.com"
        }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            return trimmed
        }
        if !trimmed.contains(" "), trimmed.contains(".") {
            return "https://\(trimmed)"
        }
        let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? trimmed
        return "https://www.google.com/search?q=\(encoded)"
    }

    private static let injectionScript = #"""
    (function() {
      if (window.__liveCaptionHooked) return;
      window.__liveCaptionHooked = true;

      var STYLE_ID = '__livecaption_fill_style';
      function ensureStyle() {
        if (document.getElementById(STYLE_ID)) return;
        var st = document.createElement('style');
        st.id = STYLE_ID;
        st.textContent = [
          '.__lc-filled-root {',
          '  position: fixed !important;',
          '  top: 0 !important; left: 0 !important; right: 0 !important; bottom: 0 !important;',
          '  width: 100vw !important; height: 100vh !important;',
          '  max-width: none !important; max-height: none !important;',
          '  margin: 0 !important; padding: 0 !important;',
          '  z-index: 2147483647 !important;',
          '  background: #000 !important;',
          '}',
          '.__lc-filled-root video {',
          '  width: 100% !important; height: 100% !important;',
          '  object-fit: contain !important;',
          '}'
        ].join('\n');
        (document.head || document.documentElement).appendChild(st);
      }

      function markInline(root) {
        try {
          var videos = (root || document).querySelectorAll('video');
          for (var i = 0; i < videos.length; i++) {
            var v = videos[i];
            if (!v.hasAttribute('playsinline')) v.setAttribute('playsinline', '');
            if (!v.hasAttribute('webkit-playsinline')) v.setAttribute('webkit-playsinline', '');
            v.playsInline = true;
          }
        } catch (e) {}
      }

      function pickTarget() {
        var videos = Array.prototype.slice.call(document.querySelectorAll('video'));
        if (!videos.length) return null;
        var playing = videos.find(function(v) { return !v.paused && !v.ended; });
        var targetVideo = playing || videos.sort(function(a, b) {
          var ra = a.getBoundingClientRect();
          var rb = b.getBoundingClientRect();
          return (rb.width * rb.height) - (ra.width * ra.height);
        })[0];
        if (!targetVideo) return null;
        var playerHost = targetVideo.closest('.html5-video-player, #player-container-id, #movie_player, .video-js, [data-player]');
        return playerHost || targetVideo;
      }

      function notifySwift(filled) {
        try {
          if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.liveCaptionFillChanged) {
            window.webkit.messageHandlers.liveCaptionFillChanged.postMessage(!!filled);
          }
        } catch (e) {}
      }

      window.__liveCaptionToggleFill = function(forceExit) {
        ensureStyle();
        var current = document.querySelector('.__lc-filled-root');
        if (current || forceExit === true) {
          if (current) current.classList.remove('__lc-filled-root');
          if (document.body) document.body.style.overflow = '';
          notifySwift(false);
          return false;
        }
        var target = pickTarget();
        if (!target) {
          notifySwift(false);
          return false;
        }
        target.classList.add('__lc-filled-root');
        if (document.body) document.body.style.overflow = 'hidden';
        notifySwift(true);
        return true;
      };

      try {
        var enterFS = function() {
          window.__liveCaptionToggleFill(false);
        };
        if (typeof HTMLVideoElement !== 'undefined') {
          HTMLVideoElement.prototype.webkitEnterFullscreen = enterFS;
          HTMLVideoElement.prototype.webkitEnterFullScreen = enterFS;
        }
        if (typeof Element !== 'undefined') {
          Element.prototype.webkitRequestFullscreen = function() { enterFS(); return Promise.resolve(); };
          Element.prototype.requestFullscreen = function() { enterFS(); return Promise.resolve(); };
        }
      } catch (e) {}

      if (document.readyState === 'loading') {
        document.addEventListener('DOMContentLoaded', function() {
          ensureStyle();
          markInline(document);
        });
      } else {
        ensureStyle();
        markInline(document);
      }

      var obs = new MutationObserver(function() { markInline(document); });
      obs.observe(document.documentElement, { childList: true, subtree: true });
    })();
    """#
}

extension BrowserStore: WKScriptMessageHandler {
    nonisolated func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard message.name == "liveCaptionFillChanged" else { return }
        let filled = (message.body as? Bool) ?? false
        Task { @MainActor in
            self.isVideoFilled = filled
        }
    }
}

extension BrowserStore: WKNavigationDelegate {
    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in
            self.isVideoFilled = false
        }
    }
}

extension BrowserStore: WKUIDelegate {
    nonisolated func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if navigationAction.targetFrame == nil {
            webView.load(navigationAction.request)
        }
        return nil
    }
}

private struct BrowserWebViewRepresentable: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> WKWebView {
        webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

struct BrowserPlayerView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var wsClient: CaptionWebSocketClient

    @Binding var wsUrl: String
    @Binding var token: String
    @Binding var srcLang: String
    @Binding var pipFontSizeRaw: String
    @Binding var pipShowOriginal: Bool
    @Binding var overlayBgOpacity: Double
    @Binding var overlayTextOpacity: Double
    @Binding var overlayBottomPadding: Double
    let languageOptions: [(label: String, code: String)]

    @AppStorage("browser_last_url") private var lastUrl: String = "https://m.youtube.com"
    @StateObject private var store: BrowserStore
    @State private var showSettings: Bool = false
    @State private var showLandscapeBar: Bool = false
    @FocusState private var isAddressFocused: Bool

    init(
        wsClient: CaptionWebSocketClient,
        wsUrl: Binding<String>,
        token: Binding<String>,
        srcLang: Binding<String>,
        pipFontSizeRaw: Binding<String>,
        pipShowOriginal: Binding<Bool>,
        overlayBgOpacity: Binding<Double>,
        overlayTextOpacity: Binding<Double>,
        overlayBottomPadding: Binding<Double>,
        languageOptions: [(label: String, code: String)]
    ) {
        self.wsClient = wsClient
        self._wsUrl = wsUrl
        self._token = token
        self._srcLang = srcLang
        self._pipFontSizeRaw = pipFontSizeRaw
        self._pipShowOriginal = pipShowOriginal
        self._overlayBgOpacity = overlayBgOpacity
        self._overlayTextOpacity = overlayTextOpacity
        self._overlayBottomPadding = overlayBottomPadding
        self.languageOptions = languageOptions

        let savedUrl = UserDefaults.standard.string(forKey: "browser_last_url") ?? "https://m.youtube.com"
        self._store = StateObject(wrappedValue: BrowserStore(initialUrl: savedUrl) { newUrl in
            UserDefaults.standard.set(newUrl, forKey: "browser_last_url")
        })
    }

    private var fontSizeOption: PiPFontSize {
        PiPFontSize(rawValue: pipFontSizeRaw) ?? .medium
    }

    var body: some View {
        GeometryReader { geo in
            let isLandscape = geo.size.width > geo.size.height

            ZStack {
                AppPalette.bg.ignoresSafeArea()

                VStack(spacing: 0) {
                    if !isLandscape || showLandscapeBar {
                        browserToolbar(isLandscape: isLandscape)
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }

                    ZStack(alignment: .bottom) {
                        BrowserWebViewRepresentable(webView: store.webView)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .ignoresSafeArea(.container, edges: isLandscape ? .all : .bottom)

                        if shouldShowOverlay {
                            SubtitleOverlayBanner(
                                prevLine: wsClient.prevLine,
                                curLine: wsClient.curLine,
                                original: wsClient.curOriginal,
                                statusHint: wsClient.statusText,
                                isFinal: wsClient.isFinal,
                                fontSize: fontSizeOption,
                                showOriginal: pipShowOriginal,
                                bgOpacity: overlayBgOpacity,
                                textOpacity: overlayTextOpacity
                            )
                            .frame(maxWidth: min(geo.size.width - 28, 680))
                            .padding(.horizontal, 14)
                            .padding(.bottom, overlayBottomPadding)
                            .allowsHitTesting(false)
                        }
                    }
                }

                if isLandscape && !showLandscapeBar {
                    VStack {
                        HStack {
                            Spacer()
                            Button {
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    showLandscapeBar = true
                                }
                            } label: {
                                Image(systemName: "ellipsis")
                                    .font(.system(size: 14, weight: .bold))
                                    .foregroundColor(.white.opacity(0.9))
                                    .frame(width: 34, height: 34)
                                    .background(Color.black.opacity(0.45))
                                    .clipShape(Circle())
                                    .overlay(Circle().stroke(Color.white.opacity(0.18), lineWidth: 1))
                            }
                            .accessibilityLabel("브라우저 메뉴 열기")
                        }
                        .padding(.top, 10)
                        .padding(.trailing, 14)
                        Spacer()
                    }
                }
            }
            .statusBarHidden(isLandscape && !showLandscapeBar)
            .onChange(of: isLandscape) { landscape in
                if !landscape {
                    showLandscapeBar = false
                }
            }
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
            .presentationDetents([.medium, .large])
            .preferredColorScheme(.dark)
        }
    }

    private var shouldShowOverlay: Bool {
        wsClient.isBroadcastConnected || !wsClient.curLine.isEmpty
    }

    private func browserToolbar(isLandscape: Bool) -> some View {
        HStack(spacing: 8) {
            Button {
                store.exitVideoFill()
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(.white)
                    .frame(width: 32, height: 32)
                    .background(Color.white.opacity(0.1))
                    .clipShape(Circle())
            }
            .accessibilityLabel("닫기")

            Button {
                store.goBack()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(store.canGoBack || store.isVideoFilled ? .white : .white.opacity(0.3))
                    .frame(width: 28, height: 32)
            }
            .disabled(!store.canGoBack && !store.isVideoFilled)
            .accessibilityLabel("뒤로")

            HStack(spacing: 6) {
                TextField("주소 또는 검색어", text: $store.urlText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .submitLabel(.go)
                    .focused($isAddressFocused)
                    .font(.subheadline)
                    .foregroundColor(.white)
                    .onSubmit {
                        store.load(urlOrQuery: store.urlText)
                    }

                if store.isLoading {
                    ProgressView()
                        .scaleEffect(0.75)
                } else {
                    Button {
                        store.reload()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.white.opacity(0.65))
                    }
                    .accessibilityLabel("새로고침")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.white.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            Button {
                store.toggleVideoFill()
            } label: {
                Image(systemName: store.isVideoFilled ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(store.isVideoFilled ? AppPalette.cyan : .white)
                    .frame(width: 32, height: 32)
                    .background(Color.white.opacity(0.1))
                    .clipShape(Circle())
            }
            .accessibilityLabel(store.isVideoFilled ? "영상 채우기 해제" : "영상 꽉 채우기")

            ZStack {
                Circle()
                    .fill(wsClient.isBroadcastConnected ? AppPalette.green.opacity(0.22) : Color.white.opacity(0.1))
                Image(systemName: wsClient.isBroadcastConnected ? "record.circle.fill" : "record.circle")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(wsClient.isBroadcastConnected ? AppPalette.green : .white)
                BroadcastPickerRepresentable(transparentOverlay: true)
                    .frame(width: 32, height: 32)
            }
            .frame(width: 32, height: 32)
            .accessibilityLabel("화면 오디오 방송")

            Button {
                showSettings = true
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 32, height: 32)
                    .background(Color.white.opacity(0.1))
                    .clipShape(Circle())
            }
            .accessibilityLabel("자막·서버 설정")

            if isLandscape {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showLandscapeBar = false
                    }
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(.white.opacity(0.8))
                        .frame(width: 28, height: 32)
                }
                .accessibilityLabel("툴바 숨기기")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(AppPalette.card)
        .overlay(
            Rectangle()
                .fill(AppPalette.cardStroke)
                .frame(height: 1),
            alignment: .bottom
        )
    }
}

private struct SubtitleOverlayBanner: View {
    let prevLine: String
    let curLine: String
    let original: String
    let statusHint: String
    let isFinal: Bool
    let fontSize: PiPFontSize
    let showOriginal: Bool
    let bgOpacity: Double
    let textOpacity: Double

    private var mainFontSize: CGFloat {
        switch fontSize {
        case .small: return 17
        case .medium: return 21
        case .large: return 26
        }
    }

    private var secondaryFontSize: CGFloat {
        switch fontSize {
        case .small: return 12
        case .medium: return 14
        case .large: return 16
        }
    }

    var body: some View {
        let secondaryText = (showOriginal && !original.isEmpty) ? original : prevLine
        let displayText = curLine.isEmpty ? statusHint : curLine
        let shadowRadius: CGFloat = bgOpacity < 0.15 ? 4 : 2

        VStack(spacing: 4) {
            if !secondaryText.isEmpty && !curLine.isEmpty {
                Text(secondaryText)
                    .font(.system(size: secondaryFontSize, weight: .medium))
                    .foregroundColor(
                        (showOriginal && !original.isEmpty)
                        ? Color(red: 0.52, green: 0.82, blue: 1.0).opacity(textOpacity)
                        : Color.white.opacity(0.70 * textOpacity)
                    )
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .shadow(color: .black.opacity(0.9), radius: shadowRadius, x: 0, y: 1)
            }

            Text(displayText)
                .font(.system(size: mainFontSize, weight: .bold))
                .foregroundColor(
                    curLine.isEmpty
                    ? Color.white.opacity(0.72 * textOpacity)
                    : Color.white.opacity((isFinal ? 1.0 : 0.86) * textOpacity)
                )
                .multilineTextAlignment(.center)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
                .shadow(color: .black.opacity(0.95), radius: shadowRadius, x: 0, y: 1)
                .shadow(color: .black.opacity(bgOpacity < 0.15 ? 0.7 : 0.0), radius: 1, x: 0, y: 0)
        }
        .padding(.horizontal, bgOpacity > 0.01 ? 16 : 8)
        .padding(.vertical, bgOpacity > 0.01 ? 10 : 4)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.black.opacity(bgOpacity))
        )
    }
}
