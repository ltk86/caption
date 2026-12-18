import Foundation

enum StatusLevel: String {
    case ok
    case warn
    case error
    case info
}

struct StatusMessage: Equatable {
    let level: StatusLevel
    let text: String
}

struct CaptionEntry: Equatable {
    let text: String
    let original: String?
    let isFinal: Bool
}

final class CaptionStore {
    static let maxHistoryCount = 50
    static let maxDisplayCount = 2

    private(set) var history: [CaptionEntry] = []
    private(set) var interim: CaptionEntry?
    private(set) var primaryStatus: StatusMessage?
    private(set) var silenceWarningActive: Bool = false

    var onChange: (() -> Void)?

    var displayEntries: [CaptionEntry] {
        if let interim = interim {
            if let previous = history.last {
                return [previous, interim]
            }
            return [interim]
        }
        return Array(history.suffix(Self.maxDisplayCount))
    }

    var effectiveStatus: StatusMessage? {
        if let status = primaryStatus, status.level == .error {
            return status
        }
        if silenceWarningActive {
            return StatusMessage(level: .warn, text: "시스템 소리가 들리지 않습니다")
        }
        return primaryStatus
    }

    func receiveCaption(text: String, original: String?, isFinal: Bool) {
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else { return }

        let trimmedOriginal = original?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedOriginal: String? = (trimmedOriginal?.isEmpty == false) ? trimmedOriginal : nil

        if isFinal {
            interim = nil
            history.append(CaptionEntry(text: trimmedText, original: normalizedOriginal, isFinal: true))
            if history.count > Self.maxHistoryCount {
                history.removeFirst(history.count - Self.maxHistoryCount)
            }
        } else {
            interim = CaptionEntry(text: trimmedText, original: normalizedOriginal, isFinal: false)
        }
        onChange?()
    }

    func setPrimaryStatus(level: StatusLevel, message: String) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let next = trimmed.isEmpty ? nil : StatusMessage(level: level, text: trimmed)
        guard next != primaryStatus else { return }
        primaryStatus = next
        onChange?()
    }

    func setSilenceWarning(_ active: Bool) {
        guard silenceWarningActive != active else { return }
        silenceWarningActive = active
        onChange?()
    }

    func clearCaptions() {
        history.removeAll()
        interim = nil
        onChange?()
    }
}
