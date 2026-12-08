import Foundation
import AVFoundation
import AppKit

final class RecordingStore {
    static let shared = RecordingStore()

    private let fm = FileManager.default
    private let queue = DispatchQueue(label: "com.rayoflow.app.store", qos: .userInitiated)
    private let diskQueue = DispatchQueue(label: "com.rayoflow.app.store.disk", qos: .utility)
    private var pendingDiskWriteWorkItem: DispatchWorkItem?
    private let recordingsDir: URL
    private let indexURL: URL
    private var records: [RecordingRecord] = []
    private var player: AVAudioPlayer?

    var onChange: (() -> Void)?

    private init() {
        recordingsDir = AppSettings.supportDirectory.appendingPathComponent("recordings", isDirectory: true)
        indexURL = recordingsDir.appendingPathComponent("index.json")
        try? fm.createDirectory(at: recordingsDir, withIntermediateDirectories: true)
        loadSync()
        recoverInterruptedAndOrphansSync()
    }

    var recordingsDirectoryURL: URL { recordingsDir }

    private func loadSync() {
        guard let data = try? Data(contentsOf: indexURL) else {
            records = []
            return
        }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        if let decoded = try? dec.decode([RecordingRecord].self, from: data) {
            records = decoded.sorted { $0.createdAt > $1.createdAt }
        }
    }

    /// Crash-safety guarantee:
    /// 1) Any record left in .transcribing or .recorded from a previous crash/restart becomes .failed (recoverable).
    /// 2) Any orphan .wav file on disk is automatically indexed as .failed so dictations are never lost.
    private func recoverInterruptedAndOrphansSync() {
        var dirty = false
        for i in 0..<records.count {
            if records[i].status == .transcribing || records[i].status == .recorded {
                records[i].status = .failed
                if records[i].errorMessage == nil {
                    records[i].errorMessage = "Interrupted — ready to retry"
                }
                dirty = true
            }
        }

        let knownPaths = Set(records.map { $0.audioRelativePath })
        if let enumerator = fm.enumerator(at: recordingsDir, includingPropertiesForKeys: [.fileSizeKey, .creationDateKey], options: [.skipsHiddenFiles]) {
            for case let fileURL as URL in enumerator {
                guard fileURL.pathExtension.lowercased() == "wav" else { continue }
                let rel = fileURL.path.replacingOccurrences(of: recordingsDir.path + "/", with: "")
                if knownPaths.contains(rel) { continue }
                let vals = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .creationDateKey])
                let size = vals?.fileSize ?? 0
                guard size > 8000 else { continue } // ignore empty/header-only files (< 0.25s)
                let estDuration = Double(max(0, size - 44)) / 32_000.0
                let rec = RecordingRecord(
                    id: UUID(uuidString: fileURL.deletingPathExtension().lastPathComponent) ?? UUID(),
                    createdAt: vals?.creationDate ?? Date(),
                    durationSec: estDuration,
                    audioRelativePath: rel,
                    status: .failed,
                    rawText: nil,
                    finalText: nil,
                    targetAppName: "Recovered",
                    targetAppBundleID: nil,
                    errorMessage: "Audio recovered after unexpected quit",
                    latencyMs: nil,
                    model: nil,
                    language: "auto"
                )
                records.insert(rec, at: 0)
                dirty = true
            }
        }

        if dirty {
            records.sort { $0.createdAt > $1.createdAt }
            saveSync()
        }
    }

    private func saveSync() {
        let snapshot = records
        diskQueue.async { [weak self, indexURL] in
            guard let self else { return }
            self.pendingDiskWriteWorkItem?.cancel()
            let work = DispatchWorkItem {
                let enc = JSONEncoder()
                enc.dateEncodingStrategy = .iso8601
                if let data = try? enc.encode(snapshot) {
                    try? data.write(to: indexURL, options: .atomic)
                }
            }
            self.pendingDiskWriteWorkItem = work
            self.diskQueue.asyncAfter(deadline: .now() + 0.5, execute: work)
        }
        DispatchQueue.main.async { [weak self] in
            self?.onChange?()
        }
    }

    func flushPendingDiskWrites() {
        let snapshot = queue.sync { records }
        diskQueue.sync {
            pendingDiskWriteWorkItem?.cancel()
            pendingDiskWriteWorkItem = nil
            let enc = JSONEncoder()
            enc.dateEncodingStrategy = .iso8601
            if let data = try? enc.encode(snapshot) {
                try? data.write(to: indexURL, options: .atomic)
            }
        }
    }

    private static let dayFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        return df
    }()
    private let dayFolderLock = NSLock()
    private var createdDayFolders: Set<String> = []

    func prepareNewRecordingURL(id: UUID, date: Date = Date()) -> (absoluteURL: URL, relativePath: String) {
        dayFolderLock.lock()
        let dayFolder = Self.dayFormatter.string(from: date)
        let alreadyCreated = createdDayFolders.contains(dayFolder)
        if !alreadyCreated { createdDayFolders.insert(dayFolder) }
        dayFolderLock.unlock()

        if !alreadyCreated {
            let dir = recordingsDir.appendingPathComponent(dayFolder, isDirectory: true)
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let rel = "\(dayFolder)/\(id.uuidString).wav"
        return (recordingsDir.appendingPathComponent(rel), rel)
    }

    func audioURL(for record: RecordingRecord) -> URL {
        recordingsDir.appendingPathComponent(record.audioRelativePath)
    }

    func add(_ record: RecordingRecord) {
        queue.sync {
            records.insert(record, at: 0)
            pruneOldCompletedSync()
            saveSync()
        }
    }

    /// FIFO-ordered non-blocking add on the same serial queue as update(id:) for zero hot-path stall.
    func addAsync(_ record: RecordingRecord) {
        queue.async {
            self.records.insert(record, at: 0)
            self.pruneOldCompletedSync()
            self.saveSync()
        }
    }

    func update(id: UUID, mutate: (inout RecordingRecord) -> Void) {
        queue.sync {
            guard let idx = records.firstIndex(where: { $0.id == id }) else { return }
            mutate(&records[idx])
            saveSync()
        }
    }

    func delete(id: UUID) {
        queue.sync {
            guard let idx = records.firstIndex(where: { $0.id == id }) else { return }
            let rec = records.remove(at: idx)
            try? fm.removeItem(at: audioURL(for: rec))
            saveSync()
        }
    }

    func allRecords() -> [RecordingRecord] {
        queue.sync { records }
    }

    func record(id: UUID) -> RecordingRecord? {
        queue.sync { records.first(where: { $0.id == id }) }
    }

    func lastCompletedText() -> String? {
        queue.sync {
            records.first(where: { $0.status == .completed && !$0.displayText.isEmpty })?.displayText
        }
    }

    func failedRecords() -> [RecordingRecord] {
        queue.sync {
            records.filter { $0.status == .failed || $0.status == .recorded }
        }
    }

    // Keep up to 500 completed/empty recordings or 30 days; never delete failed/pending recordings
    private func pruneOldCompletedSync() {
        let cutoff = Date().addingTimeInterval(-30 * 24 * 3600)
        var keptCompleted = 0
        var kept: [RecordingRecord] = []
        for rec in records {
            if rec.status == .failed || rec.status == .recorded || rec.status == .transcribing {
                kept.append(rec)
                continue
            }
            keptCompleted += 1
            if keptCompleted <= 500 && rec.createdAt >= cutoff {
                kept.append(rec)
            } else {
                try? fm.removeItem(at: audioURL(for: rec))
            }
        }
        records = kept
    }

    func playAudio(for record: RecordingRecord) {
        let url = audioURL(for: record)
        guard fm.fileExists(atPath: url.path) else { return }
        DispatchQueue.main.async { [weak self] in
            self?.player?.stop()
            do {
                let p = try AVAudioPlayer(contentsOf: url)
                p.volume = 1.0
                p.play()
                self?.player = p
            } catch {
                NSLog("[RayoFlow] Failed to play audio: %@", error.localizedDescription)
            }
        }
    }

    func revealInFinder(_ record: RecordingRecord) {
        let url = audioURL(for: record)
        if fm.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(recordingsDir)
        }
    }

    func openRecordingsFolder() {
        NSWorkspace.shared.open(recordingsDir)
    }
}
