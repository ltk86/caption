import Foundation

enum CaptionConfig {
    static var wsUrl: String {
        let raw = (Bundle.main.object(forInfoDictionaryKey: "CaptionWsUrl") as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? "wss://macbook-pro.tail0f7a48.ts.net/ws" : raw
    }

    static var token: String {
        (Bundle.main.object(forInfoDictionaryKey: "CaptionToken") as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static var srcLang: String {
        let raw = (Bundle.main.object(forInfoDictionaryKey: "CaptionSrcLang") as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? "en-US" : raw
    }

    static var extensionBundleIdentifier: String {
        let base = Bundle.main.bundleIdentifier ?? "com.ltk86.livecaption"
        return "\(base).BroadcastExtension"
    }
}
