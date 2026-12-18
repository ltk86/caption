import Foundation

struct LanguageOption: Equatable {
    let code: String
    let label: String
}

final class AppSettings {
    static let shared = AppSettings()

    static let defaultServerURL = "ws://127.0.0.1:8765/ws"
    static let defaultTokenFilePath = "~/VibeCoding/caption/local-server/.access-token"
    static let defaultSrcLang = "en-US"
    static let defaultFontSize: Double = 28.0
    static let minFontSize: Double = 14.0
    static let maxFontSize: Double = 72.0
    static let defaultBackgroundOpacity: Double = 0.35

    static let supportedLanguages: [LanguageOption] = [
        LanguageOption(code: "en-US", label: "영어 (en-US)"),
        LanguageOption(code: "ko-KR", label: "한국어 · 받아쓰기 (ko-KR)"),
        LanguageOption(code: "ja-JP", label: "일본어 (ja-JP)"),
        LanguageOption(code: "zh-CN", label: "중국어 · 普通话 (zh-CN)"),
        LanguageOption(code: "es-ES", label: "스페인어 (es-ES)"),
        LanguageOption(code: "fr-FR", label: "프랑스어 (fr-FR)"),
        LanguageOption(code: "de-DE", label: "독일어 (de-DE)"),
        LanguageOption(code: "it-IT", label: "이탈리아어 (it-IT)"),
        LanguageOption(code: "pt-BR", label: "포르투갈어 · 브라질 (pt-BR)"),
        LanguageOption(code: "ru-RU", label: "러시아어 (ru-RU)"),
        LanguageOption(code: "vi-VN", label: "베트남어 (vi-VN)"),
        LanguageOption(code: "th-TH", label: "태국어 (th-TH)"),
        LanguageOption(code: "id-ID", label: "인도네시아어 (id-ID)"),
        LanguageOption(code: "hi-IN", label: "힌디어 (hi-IN)"),
        LanguageOption(code: "ar-SA", label: "아랍어 (ar-SA)"),
    ]

    private enum Keys {
        static let serverURL = "serverURL"
        static let token = "accessToken"
        static let tokenFilePath = "tokenFilePath"
        static let srcLang = "srcLang"
        static let fontSize = "fontSize"
        static let backgroundOpacity = "backgroundOpacity"
        static let showOriginal = "showOriginal"
        static let clickThrough = "clickThrough"
        static let autoStart = "autoStart"
    }

    private let defaults: UserDefaults

    private init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var serverURL: String {
        get {
            let value = defaults.string(forKey: Keys.serverURL)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return value.isEmpty ? Self.defaultServerURL : value
        }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            defaults.set(trimmed.isEmpty ? Self.defaultServerURL : trimmed, forKey: Keys.serverURL)
        }
    }

    var savedToken: String {
        get {
            defaults.string(forKey: Keys.token) ?? ""
        }
        set {
            defaults.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Keys.token)
        }
    }

    var tokenFilePath: String {
        get {
            let value = defaults.string(forKey: Keys.tokenFilePath)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return value.isEmpty ? Self.defaultTokenFilePath : value
        }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            defaults.set(trimmed.isEmpty ? Self.defaultTokenFilePath : trimmed, forKey: Keys.tokenFilePath)
        }
    }

    var srcLang: String {
        get {
            let value = defaults.string(forKey: Keys.srcLang)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return value.isEmpty ? Self.defaultSrcLang : value
        }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            defaults.set(trimmed.isEmpty ? Self.defaultSrcLang : trimmed, forKey: Keys.srcLang)
        }
    }

    var fontSize: Double {
        get {
            guard defaults.object(forKey: Keys.fontSize) != nil else {
                return Self.defaultFontSize
            }
            return Self.clampFontSize(defaults.double(forKey: Keys.fontSize))
        }
        set {
            defaults.set(Self.clampFontSize(newValue), forKey: Keys.fontSize)
        }
    }

    var backgroundOpacity: Double {
        get {
            guard defaults.object(forKey: Keys.backgroundOpacity) != nil else {
                return Self.defaultBackgroundOpacity
            }
            return Self.clampOpacity(defaults.double(forKey: Keys.backgroundOpacity))
        }
        set {
            defaults.set(Self.clampOpacity(newValue), forKey: Keys.backgroundOpacity)
        }
    }

    var showOriginal: Bool {
        get {
            defaults.bool(forKey: Keys.showOriginal)
        }
        set {
            defaults.set(newValue, forKey: Keys.showOriginal)
        }
    }

    var clickThrough: Bool {
        get {
            defaults.bool(forKey: Keys.clickThrough)
        }
        set {
            defaults.set(newValue, forKey: Keys.clickThrough)
        }
    }

    var autoStart: Bool {
        get {
            if defaults.object(forKey: Keys.autoStart) == nil {
                return true
            }
            return defaults.bool(forKey: Keys.autoStart)
        }
        set {
            defaults.set(newValue, forKey: Keys.autoStart)
        }
    }

    func resolveAccessToken() -> String {
        let direct = savedToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if !direct.isEmpty {
            return direct
        }
        let expandedPath = (tokenFilePath as NSString).expandingTildeInPath
        guard let content = try? String(contentsOfFile: expandedPath, encoding: .utf8) else {
            return ""
        }
        return content.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func clampFontSize(_ value: Double) -> Double {
        min(max(value.rounded(), minFontSize), maxFontSize)
    }

    static func clampOpacity(_ value: Double) -> Double {
        min(max(value, 0.0), 1.0)
    }
}
