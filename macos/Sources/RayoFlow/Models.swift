import Foundation

enum RecordingMode: String, Codable {
    case pushToTalk   // Hold Fn or Ctrl+1
    case handsFree    // Double-tap Fn, Fn+Space, or Ctrl+2
}

enum RecordingStatus: String, Codable {
    case recorded
    case transcribing
    case completed
    case failed
    case empty
}

struct RecordingRecord: Codable, Identifiable {
    let id: UUID
    let createdAt: Date
    var durationSec: Double
    let audioRelativePath: String
    var status: RecordingStatus
    var rawText: String?
    var finalText: String?
    var targetAppName: String?
    var targetAppBundleID: String?
    var errorMessage: String?
    var latencyMs: Int?
    var model: String?
    var language: String

    var displayText: String {
        if let t = finalText, !t.isEmpty { return t }
        if let r = rawText, !r.isEmpty { return r }
        return ""
    }
}

struct LocalModelOption: Equatable {
    let filename: String
    let displayName: String
    let subtitle: String
}

struct AppSettings: Codable {
    var language: String = "auto"                              // "auto", "es", "en"
    var modelFilename: String = "ggml-large-v3-turbo-q8_0.bin" // local ggml model in models/
    var cleanupMode: String = "smart"                          // "smart", "raw"
    var muteWhileRecording: Bool = true
    var enableSounds: Bool = true
    var restoreClipboardAfterPaste: Bool = true
    var preferredInputDeviceUID: String? = nil
    var hidePillWhenIdle: Bool = true

    static let knownModels: [LocalModelOption] = [
        LocalModelOption(
            filename: "ggml-large-v3-turbo-q8_0.bin",
            displayName: "Large v3 Turbo Q8",
            subtitle: "Recommended · Fast & accurate"
        ),
        LocalModelOption(
            filename: "ggml-large-v3-q5_0.bin",
            displayName: "Large v3 Q5 (Full 32-layer)",
            subtitle: "Maximum multilingual depth"
        )
    ]

    static var supportDirectory: URL {
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("RayoFlow", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var modelsDirectory: URL {
        let dir = supportDirectory.appendingPathComponent("models", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var dictionaryURL: URL {
        supportDirectory.appendingPathComponent("dictionary.json")
    }

    static var settingsURL: URL {
        supportDirectory.appendingPathComponent("settings.json")
    }

    static func modelPath(for filename: String) -> URL {
        modelsDirectory.appendingPathComponent(filename)
    }

    static func installedModelFilenames() -> [String] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(atPath: modelsDirectory.path) else {
            return []
        }
        return items.filter { $0.hasPrefix("ggml-") && $0.hasSuffix(".bin") }.sorted()
    }

    static func load() -> AppSettings {
        if let data = try? Data(contentsOf: settingsURL),
           let decoded = try? JSONDecoder().decode(AppSettings.self, from: data) {
            return decoded
        }
        return AppSettings()
    }

    func save() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(self) {
            try? data.write(to: AppSettings.settingsURL, options: .atomic)
        }
    }
}

struct TranscribeResponse: Codable {
    let ok: Bool
    let recordingId: String?
    let text: String?
    let rawText: String?
    let model: String?
    let language: String?
    let mode: String?
    let whisperMs: Int?
    let totalMs: Int?
    let error: String?
}

enum PillUIState: Equatable {
    case hidden
    case recording(mode: RecordingMode)
    case transcribing
    case toast(message: String, isError: Bool, recordingId: UUID?)
}
