import Foundation
import AppKit
import AVFoundation
import os

final class FlowController: HotkeyManagerDelegate {
    var settings: AppSettings
    let audio = AudioManager()
    let store = RecordingStore.shared
    let pill = FloatingPillController()
    let hotkeys = HotkeyManager()
    let client: TranscriptionClient

    private var activeRecordingID: UUID?
    private var activeRecordingRelPath: String?
    private var activeRecordingMode: RecordingMode?
    private var activeTargetAppName: String?
    private var activeTargetAppBundleID: String?
    private var isRecording = false
    private var isStoppingTail = false
    private var micAuthorizedCached = false
    private var transcribingPillDelayItem: DispatchWorkItem?

    private struct RecordingMeta {
        var language: String = "auto"
        var cleanupMode: String = "smart"
        var targetAppName: String? = nil
        var sessionGen: UInt64 = 0
    }
    private let metaLock = OSAllocatedUnfairLock(initialState: RecordingMeta())

    private struct SpecEntry {
        let task: Task<String, Error>
        let fallbackPCM: Data
    }

    // Live background streaming chunks + S1 speculative tasks (synchronized via chunkLock)
    private let chunkLock = NSLock()
    private var activeChunkTasks: [Int: Task<String, Error>] = [:]
    private var speculativeEntries: [UInt64: SpecEntry] = [:]
    private var lastCompletedChunkText: String? = nil

    private(set) var engineOnline = false
    private(set) var activeModelFilename: String = "ggml-large-v3-turbo-q8_0.bin"
    private(set) var engineStatusLabel: String = "Connecting..."
    private var healthTimer: Timer?

    var onStateUpdated: (() -> Void)?

    init() {
        let loaded = AppSettings.load()
        self.settings = loaded
        self.activeModelFilename = loaded.modelFilename
        self.client = TranscriptionClient(settings: loaded)
        self.audio.speculativeEnabled = true
        self.metaLock.withLock {
            $0.language = loaded.language
            $0.cleanupMode = loaded.cleanupMode
        }

        audio.onAudioLevel = { [weak self] lvl in
            self?.pill.updateAudioLevel(lvl)
        }

        // S2 Progressive Streaming Chunk (for long dictations > 22s)
        audio.onChunkReady = { [weak self] recId, chunkIdx, pcmData, _, wasForcedSplit in
            guard let self else { return }
            let meta = self.metaLock.withLock { $0 }
            let lang = meta.language

            let prevText = self.readLastCompletedChunkText()
            let promptRaw = LocalPostProcessor.shared.rawContinuationPrompt(
                previousChunkText: prevText,
                wasForcedMidPhraseSplit: wasForcedSplit
            )

            let task = Task<String, Error>(priority: .userInitiated) {
                let resp = try await self.client.transcribeLocal(
                    pcmData,
                    isRawPCM: true,
                    recordingId: recId,
                    language: lang,
                    cleanupMode: "raw",
                    isChunk: true,
                    rawPromptOverride: promptRaw
                )
                let piece = (resp.rawText ?? resp.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !piece.isEmpty {
                    self.recordCompletedChunkText(piece)
                }
                return piece
            }
            self.registerChunkTask(idx: chunkIdx, task: task)
        }

        // S1 Speculative End-of-Speech Pre-Transcription (fires at >= 260ms silence while Fn is held)
        audio.onSpeculativeReady = { [weak self] recId, _, specSeq, pcmData, _, wasForcedPriorSplit in
            guard let self else { return }
            let meta = self.metaLock.withLock { $0 }
            let lang = meta.language
            let prevText = self.readLastCompletedChunkText()
            let promptRaw = LocalPostProcessor.shared.rawContinuationPrompt(
                previousChunkText: prevText,
                wasForcedMidPhraseSplit: wasForcedPriorSplit
            )

            let task = Task<String, Error>(priority: .userInitiated) {
                let resp = try await self.client.transcribeLocal(
                    pcmData,
                    isRawPCM: true,
                    recordingId: recId,
                    language: lang,
                    cleanupMode: "raw",
                    isChunk: true,
                    rawPromptOverride: promptRaw,
                    specId: specSeq
                )
                return (resp.rawText ?? resp.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            }
            self.registerSpeculativeEntry(seq: specSeq, entry: SpecEntry(task: task, fallbackPCM: pcmData))
        }

        // S1 Invalidation: debounced resumed speech -> cancel Task + <50us AF_UNIX datagram abort
        audio.onSpeculativeInvalidated = { [weak self] deadSeq in
            guard let self else { return }
            self.cancelSpeculativeEntry(seq: deadSeq)
            self.client.abortSpeculativeLocal(specId: deadSeq)
        }

        // S1 -> S2 zero-waste promotion
        audio.onSpeculativePromoted = { [weak self] _, chunkIdx, promotedSeq in
            guard let self, let existing = self.takeSpeculativeEntry(seq: promotedSeq) else {
                return false
            }
            let wrapped = Task<String, Error>(priority: .userInitiated) {
                let piece = try await existing.task.value
                if !piece.isEmpty {
                    self.recordCompletedChunkText(piece)
                }
                return piece
            }
            self.registerChunkTask(idx: chunkIdx, task: wrapped)
            return true
        }

        pill.onCancel = { [weak self] in
            self?.cancelRecording(silent: false)
        }
        pill.onConfirm = { [weak self] in
            self?.stopAndTranscribe()
        }
        pill.onRetry = { [weak self] recId in
            self?.retryTranscription(recordingId: recId, pasteWhenDone: true)
        }

        store.onChange = { [weak self] in
            self?.onStateUpdated?()
        }

        hotkeys.delegate = self
        hotkeys.onTapStateChanged = { [weak self] _ in
            self?.onStateUpdated?()
        }
    }

    func start() {
        hotkeys.start()
        refreshHealth()
        healthTimer = Timer.scheduledTimer(withTimeInterval: 15.0, repeats: true) { [weak self] _ in
            self?.refreshHealth()
        }
    }

    func shutdown() {
        healthTimer?.invalidate()
        hotkeys.stop()
        cancelAllBackgroundTasks()
        if isRecording {
            _ = audio.stopRecordingImmediate(playSound: false, isCancel: true)
            isRecording = false
        }
        audio.shutdownEngine()
        audio.restoreSystemOutputSync()
        store.flushPendingDiskWrites()
    }

    // MARK: - Synchronized Chunk & Speculative Task Helpers

    private func readLastCompletedChunkText() -> String? {
        chunkLock.lock()
        defer { chunkLock.unlock() }
        return lastCompletedChunkText
    }

    private func recordCompletedChunkText(_ text: String) {
        chunkLock.lock()
        lastCompletedChunkText = text
        chunkLock.unlock()
    }

    private func registerChunkTask(idx: Int, task: Task<String, Error>) {
        chunkLock.lock()
        activeChunkTasks[idx] = task
        chunkLock.unlock()
    }

    private func registerSpeculativeEntry(seq: UInt64, entry: SpecEntry) {
        chunkLock.lock()
        speculativeEntries[seq] = entry
        chunkLock.unlock()
    }

    private func takeSpeculativeEntry(seq: UInt64) -> SpecEntry? {
        chunkLock.lock()
        defer { chunkLock.unlock() }
        return speculativeEntries.removeValue(forKey: seq)
    }

    private func cancelSpeculativeEntry(seq: UInt64) {
        chunkLock.lock()
        let entry = speculativeEntries.removeValue(forKey: seq)
        chunkLock.unlock()
        entry?.task.cancel()
    }

    private func cancelAllBackgroundTasks() {
        chunkLock.lock()
        let cTasks = activeChunkTasks.values
        let sEntries = speculativeEntries
        activeChunkTasks.removeAll()
        speculativeEntries.removeAll()
        lastCompletedChunkText = nil
        chunkLock.unlock()
        for t in cTasks { t.cancel() }
        for (seq, entry) in sEntries {
            entry.task.cancel()
            client.abortSpeculativeLocal(specId: seq)
        }
    }

    private func takeAllForFinalize(matchedSpecSeq: UInt64) -> (chunks: [Int: Task<String, Error>], matchedSpec: SpecEntry?, lastText: String?) {
        chunkLock.lock()
        let chunks = activeChunkTasks
        let matched = matchedSpecSeq != 0 ? speculativeEntries.removeValue(forKey: matchedSpecSeq) : nil
        let staleEntries = speculativeEntries
        let lastText = lastCompletedChunkText
        activeChunkTasks.removeAll()
        speculativeEntries.removeAll()
        lastCompletedChunkText = nil
        chunkLock.unlock()
        for (_, e) in staleEntries { e.task.cancel() }
        return (chunks, matched, lastText)
    }

    func updateSettings(_ mutate: (inout AppSettings) -> Void) {
        mutate(&settings)
        settings.save()
        client.updateSettings(settings)
        let s = settings
        metaLock.withLock {
            $0.language = s.language
            $0.cleanupMode = s.cleanupMode
        }
        onStateUpdated?()
    }

    func refreshHealth() {
        Task {
            let status = await client.checkLocalHealth()
            await MainActor.run {
                self.engineOnline = status.online
                self.audio.speculativeEnabled = status.online
                if let m = status.modelFilename, !m.isEmpty {
                    self.activeModelFilename = m
                }
                self.engineStatusLabel = self.client.currentStatusLabel
                self.onStateUpdated?()
            }
        }
    }

    func switchLocalModel(_ filename: String) {
        Task {
            await MainActor.run {
                self.pill.show(state: .toast(message: "Loading model…", isError: false, recordingId: nil))
            }
            do {
                try await client.loadLocalModel(filename: filename)
                await MainActor.run {
                    self.activeModelFilename = filename
                    self.updateSettings { $0.modelFilename = filename }
                    self.engineOnline = true
                    self.engineStatusLabel = self.client.currentStatusLabel
                    self.onStateUpdated?()
                    self.pill.show(
                        state: .toast(message: "Active: \(self.engineStatusLabel)", isError: false, recordingId: nil),
                        autoHideAfter: 2.0
                    )
                }
            } catch {
                await MainActor.run {
                    self.pill.show(
                        state: .toast(message: "Failed to load model", isError: true, recordingId: nil),
                        autoHideAfter: 3.0
                    )
                }
            }
        }
    }

    func openDictionaryInEditor() {
        let url = LocalPostProcessor.shared.ensureDictionaryFileExists()
        NSWorkspace.shared.open(url)
    }

    func openModelsFolder() {
        NSWorkspace.shared.open(AppSettings.modelsDirectory)
    }

    // MARK: - Core Dictation Flow

    func startRecording(mode: RecordingMode) {
        guard !isRecording && !isStoppingTail else { return }
        let tKeyDown = ProcessInfo.processInfo.systemUptime

        // Fire <50us Key-Down Metal GPU Pre-Wake Ping immediately so GPU clocks boost while speaking begins
        client.wakeLocalGPU()

        if !micAuthorizedCached {
            let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
            if micStatus == .notDetermined {
                AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                    if granted {
                        DispatchQueue.main.async {
                            self?.micAuthorizedCached = true
                            self?.startRecording(mode: mode)
                        }
                    }
                }
                return
            } else if micStatus != .authorized {
                pill.show(state: .toast(message: "Enable Microphone permission in System Settings", isError: true, recordingId: nil), autoHideAfter: 3.5)
                return
            }
            micAuthorizedCached = true
        }

        cancelAllBackgroundTasks()
        audio.speculativeEnabled = client.localWhisperOnline

        let frontApp = NSWorkspace.shared.frontmostApplication
        let appName = frontApp?.localizedName
        let appBundleID = frontApp?.bundleIdentifier
        let s = settings
        metaLock.withLock {
            $0.sessionGen &+= 1
            $0.language = s.language
            $0.cleanupMode = s.cleanupMode
            $0.targetAppName = appName
        }

        let recId = UUID()
        let (fileURL, relPath) = store.prepareNewRecordingURL(id: recId)

        do {
            try audio.startRecording(
                recordingId: recId,
                to: fileURL,
                preferredDeviceUID: settings.preferredInputDeviceUID,
                muteOutput: settings.muteWhileRecording,
                playSound: settings.enableSounds
            )
            activeRecordingID = recId
            activeRecordingRelPath = relPath
            activeRecordingMode = mode
            activeTargetAppName = appName
            activeTargetAppBundleID = appBundleID
            isRecording = true
            isStoppingTail = false

            if settings.restoreClipboardAfterPaste {
                PasteInjector.schedulePreSnapshotDuringRecording()
            }

            pill.show(state: .recording(mode: mode))
            onStateUpdated?()

            let startMs = Int((ProcessInfo.processInfo.systemUptime - tKeyDown) * 1000)
            NSLog("[RayoFlow:Timing] keyDown->recStart=%dms mode=%@", startMs, "\(mode)")
        } catch {
            NSLog("[RayoFlow] startRecording failed: %@", error.localizedDescription)
            pill.show(state: .toast(message: "Microphone error: \(error.localizedDescription)", isError: true, recordingId: nil), autoHideAfter: 3.0)
        }
    }

    func upgradeToHandsFree() {
        guard isRecording else { return }
        activeRecordingMode = .handsFree
        pill.show(state: .recording(mode: .handsFree))
    }

    func cancelRecording(silent: Bool) {
        guard isRecording || isStoppingTail else { return }
        metaLock.withLock { $0.sessionGen &+= 1 }
        transcribingPillDelayItem?.cancel()
        transcribingPillDelayItem = nil
        cancelAllBackgroundTasks()
        let res = audio.stopRecordingImmediate(playSound: !silent && settings.enableSounds, isCancel: true)
        if res.abortSpecSeq != 0 {
            client.abortSpeculativeLocal(specId: res.abortSpecSeq)
        }
        isRecording = false
        isStoppingTail = false
        activeRecordingID = nil
        activeRecordingRelPath = nil
        activeRecordingMode = nil
        if let url = res.fileURL {
            DispatchQueue.global(qos: .utility).async {
                res.wavFlushGroup.wait()
                try? FileManager.default.removeItem(at: url)
            }
        }
        pill.show(state: .hidden)
        onStateUpdated?()
    }

    func stopAndTranscribe() {
        guard isRecording, !isStoppingTail,
              let recId = activeRecordingID,
              let relPath = activeRecordingRelPath else { return }

        let tKeyUp = ProcessInfo.processInfo.systemUptime
        let targetAppName = activeTargetAppName
        let targetAppBundleID = activeTargetAppBundleID
        let capturedGen = metaLock.withLock { $0.sessionGen }

        isRecording = false
        isStoppingTail = true
        activeRecordingMode = nil

        transcribingPillDelayItem?.cancel()
        let pillWork = DispatchWorkItem { [weak self] in
            guard let self, self.metaLock.withLock({ $0.sessionGen }) == capturedGen else { return }
            self.pill.show(state: .transcribing)
        }
        transcribingPillDelayItem = pillWork
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.035, execute: pillWork)

        // 50ms adaptive silence exit / 80ms hard cap (C++ v9 appends 160ms zero-padding cushion)
        audio.stopRecordingWithTail(tailMs: 80, playSound: settings.enableSounds) { [weak self] res in
            guard let self else { return }
            if self.metaLock.withLock({ $0.sessionGen }) != capturedGen {
                if let url = res.fileURL {
                    DispatchQueue.global(qos: .utility).async {
                        res.wavFlushGroup.wait()
                        try? FileManager.default.removeItem(at: url)
                    }
                }
                return
            }
            let tTailDone = ProcessInfo.processInfo.systemUptime
            let tailWaitMs = Int((tTailDone - tKeyUp) * 1000)

            let (chunkTasks, matchedSpecEntry, lastPrefixText) = self.takeAllForFinalize(matchedSpecSeq: res.matchedSpecSeq)

            DispatchQueue.main.async {
                self.isStoppingTail = false
                self.activeRecordingID = nil
                self.activeRecordingRelPath = nil
            }

            guard let fileURL = res.fileURL else {
                for t in chunkTasks.values { t.cancel() }
                matchedSpecEntry?.task.cancel()
                DispatchQueue.main.async {
                    self.transcribingPillDelayItem?.cancel()
                    self.pill.show(state: .hidden)
                    self.onStateUpdated?()
                }
                return
            }

            if res.durationSec < 0.35 && res.totalChunksEmitted == 0 && matchedSpecEntry == nil {
                for t in chunkTasks.values { t.cancel() }
                DispatchQueue.global(qos: .utility).async {
                    res.wavFlushGroup.wait()
                    try? FileManager.default.removeItem(at: fileURL)
                }
                DispatchQueue.main.async {
                    self.transcribingPillDelayItem?.cancel()
                    self.pill.show(state: .hidden)
                    self.onStateUpdated?()
                }
                return
            }

            let record = RecordingRecord(
                id: recId,
                createdAt: Date(),
                durationSec: res.durationSec,
                audioRelativePath: relPath,
                status: .transcribing,
                rawText: nil,
                finalText: nil,
                targetAppName: targetAppName,
                targetAppBundleID: targetAppBundleID,
                errorMessage: nil,
                latencyMs: nil,
                model: nil,
                language: self.settings.language
            )
            self.store.addAsync(record)

            if res.totalChunksEmitted > 0 || matchedSpecEntry != nil {
                Task(priority: .userInitiated) {
                    await self.finalizeStreamingRecording(
                        recordingId: recId,
                        wavFlushGroup: res.wavFlushGroup,
                        durationSec: res.durationSec,
                        targetAppBundleID: targetAppBundleID,
                        chunkTasks: chunkTasks,
                        lastPrefixText: lastPrefixText,
                        lastChunkWasForcedSplit: res.lastChunkWasForcedSplit,
                        matchedSpecEntry: matchedSpecEntry,
                        tailPCM: res.tailPCM,
                        abortSpecId: res.abortSpecSeq,
                        tKeyUp: tKeyUp,
                        tailWaitMs: tailWaitMs,
                        pasteWhenDone: true
                    )
                }
            } else if let ramPCM = res.tailPCM, ramPCM.count >= 3200 {
                Task(priority: .userInitiated) {
                    await self.transcribeInMemoryRecordAsync(
                        recordingId: recId,
                        pcmData: ramPCM,
                        abortSpecId: res.abortSpecSeq,
                        durationSec: res.durationSec,
                        targetAppBundleID: targetAppBundleID,
                        tKeyUp: tKeyUp,
                        tailWaitMs: tailWaitMs,
                        pasteWhenDone: true
                    )
                }
            } else {
                Task(priority: .userInitiated) {
                    await res.wavFlushGroup.waitAsync()
                    await self.transcribeSavedRecordAsync(recId, pasteWhenDone: true)
                }
            }
        }
    }

    private func finalizeStreamingRecording(
        recordingId: UUID,
        wavFlushGroup: DispatchGroup,
        durationSec: Double,
        targetAppBundleID: String?,
        chunkTasks: [Int: Task<String, Error>],
        lastPrefixText: String?,
        lastChunkWasForcedSplit: Bool,
        matchedSpecEntry: SpecEntry?,
        tailPCM: Data?,
        abortSpecId: UInt64,
        tKeyUp: TimeInterval,
        tailWaitMs: Int,
        pasteWhenDone: Bool
    ) async {
        let tInferStart = ProcessInfo.processInfo.systemUptime
        do {
            let resp = try await client.finalizeStreamLocal(
                prefixChunkTasks: chunkTasks,
                lastCompletedPrefixText: lastPrefixText,
                lastChunkWasForcedSplit: lastChunkWasForcedSplit,
                matchedSpecTask: matchedSpecEntry?.task,
                matchedSpecFallbackPCM: matchedSpecEntry?.fallbackPCM,
                tailPCM: tailPCM,
                abortSpecId: abortSpecId,
                recordingId: recordingId,
                language: settings.language,
                cleanupMode: settings.cleanupMode
            )

            let tInferEnd = ProcessInfo.processInfo.systemUptime
            let finalText = (resp.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

            await MainActor.run {
                self.transcribingPillDelayItem?.cancel()
                self.transcribingPillDelayItem = nil

                if !finalText.isEmpty && pasteWhenDone {
                    PasteInjector.pasteText(
                        finalText,
                        targetBundleID: targetAppBundleID,
                        restoreClipboard: self.settings.restoreClipboardAfterPaste
                    )
                }
                let tPaste = ProcessInfo.processInfo.systemUptime
                let totalMs = Int((tPaste - tKeyUp) * 1000)
                let inferMs = Int((tInferEnd - tInferStart) * 1000)
                let tag = matchedSpecEntry != nil ? "SPEC_HIT" : "STREAM"
                NSLog("[RayoFlow:Timing] %@ dur=%.1fs chunks=%d tail=%dms wait=%dms TOTAL=%dms model=%@",
                      tag, durationSec, chunkTasks.count, tailWaitMs, inferMs, totalMs, resp.model ?? "?")

                self.engineOnline = true
                self.engineStatusLabel = self.client.currentStatusLabel
                if !self.isRecording && !self.isStoppingTail {
                    self.pill.show(state: .hidden)
                }
            }

            let totalEndMs = Int((ProcessInfo.processInfo.systemUptime - tKeyUp) * 1000)
            store.update(id: recordingId) {
                $0.rawText = resp.rawText
                $0.finalText = finalText
                $0.latencyMs = totalEndMs
                $0.model = resp.model ?? activeModelFilename
                $0.status = finalText.isEmpty ? .empty : .completed
                $0.errorMessage = nil
            }
            await MainActor.run { self.onStateUpdated?() }
        } catch {
            NSLog("[RayoFlow] finalizeStream failed (%@), falling back to full master WAV", error.localizedDescription)
            await wavFlushGroup.waitAsync()
            await transcribeSavedRecordAsync(recordingId, pasteWhenDone: pasteWhenDone)
        }
    }

    private func transcribeInMemoryRecordAsync(
        recordingId: UUID,
        pcmData: Data,
        abortSpecId: UInt64,
        durationSec: Double,
        targetAppBundleID: String?,
        tKeyUp: TimeInterval,
        tailWaitMs: Int,
        pasteWhenDone: Bool
    ) async {
        let tInferStart = ProcessInfo.processInfo.systemUptime
        do {
            let resp = try await client.transcribeLocal(
                pcmData,
                isRawPCM: true,
                recordingId: recordingId,
                language: settings.language,
                cleanupMode: settings.cleanupMode,
                isChunk: false,
                abortSpecId: abortSpecId
            )

            let tInferEnd = ProcessInfo.processInfo.systemUptime
            let finalText = (resp.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

            await MainActor.run {
                self.transcribingPillDelayItem?.cancel()
                self.transcribingPillDelayItem = nil

                if !finalText.isEmpty && pasteWhenDone {
                    PasteInjector.pasteText(
                        finalText,
                        targetBundleID: targetAppBundleID,
                        restoreClipboard: self.settings.restoreClipboardAfterPaste
                    )
                }
                let tPaste = ProcessInfo.processInfo.systemUptime
                let totalMs = Int((tPaste - tKeyUp) * 1000)
                let inferMs = Int((tInferEnd - tInferStart) * 1000)
                NSLog("[RayoFlow:Timing] SINGLE dur=%.1fs tail=%dms infer=%dms(w=%dms) TOTAL=%dms model=%@",
                      durationSec, tailWaitMs, inferMs, resp.whisperMs ?? -1, totalMs, resp.model ?? "?")

                self.engineOnline = true
                self.engineStatusLabel = self.client.currentStatusLabel
                if !self.isRecording && !self.isStoppingTail {
                    self.pill.show(state: .hidden)
                }
            }

            let totalEndMs = Int((ProcessInfo.processInfo.systemUptime - tKeyUp) * 1000)
            store.update(id: recordingId) {
                $0.rawText = resp.rawText
                $0.finalText = finalText
                $0.latencyMs = totalEndMs
                $0.model = resp.model
                $0.status = finalText.isEmpty ? .empty : .completed
                $0.errorMessage = nil
            }
            await MainActor.run { self.onStateUpdated?() }
        } catch {
            let errMsg = error.localizedDescription
            NSLog("[RayoFlow] In-memory transcription failed for %@: %@", recordingId.uuidString, errMsg)
            store.update(id: recordingId) {
                $0.status = .failed
                $0.errorMessage = errMsg
            }
            await MainActor.run {
                self.transcribingPillDelayItem?.cancel()
                self.transcribingPillDelayItem = nil
                self.engineOnline = false
                self.engineStatusLabel = "Engine offline"
                self.onStateUpdated?()
                self.pill.show(
                    state: .toast(message: "Audio saved · Engine offline", isError: true, recordingId: recordingId),
                    autoHideAfter: 6.5
                )
            }
        }
    }

    func retryTranscription(recordingId: UUID, pasteWhenDone: Bool) {
        transcribeSavedRecord(recordingId, pasteWhenDone: pasteWhenDone)
    }

    func retryAllFailed() {
        let failed = store.failedRecords()
        guard !failed.isEmpty else { return }
        Task {
            for rec in failed {
                await transcribeSavedRecordAsync(rec.id, pasteWhenDone: false)
            }
            await MainActor.run {
                self.pill.show(state: .toast(message: "Retries complete", isError: false, recordingId: nil), autoHideAfter: 2.0)
            }
        }
    }

    private func transcribeSavedRecord(_ recordingId: UUID, pasteWhenDone: Bool) {
        Task {
            await transcribeSavedRecordAsync(recordingId, pasteWhenDone: pasteWhenDone)
        }
    }

    private func transcribeSavedRecordAsync(_ recordingId: UUID, pasteWhenDone: Bool) async {
        guard let rec = store.record(id: recordingId) else { return }
        let audioURL = store.audioURL(for: rec)
        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            store.update(id: recordingId) {
                $0.status = .failed
                $0.errorMessage = "WAV file not found"
            }
            return
        }

        store.update(id: recordingId) {
            $0.status = .transcribing
            $0.errorMessage = nil
        }

        await MainActor.run {
            self.pill.show(state: .transcribing)
        }

        do {
            let resp = try await client.transcribe(
                audioURL: audioURL,
                recordingId: recordingId,
                language: settings.language,
                cleanupMode: settings.cleanupMode
            )

            let finalText = (resp.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

            await MainActor.run {
                self.transcribingPillDelayItem?.cancel()
                self.transcribingPillDelayItem = nil

                if !finalText.isEmpty && pasteWhenDone {
                    PasteInjector.pasteText(
                        finalText,
                        targetBundleID: rec.targetAppBundleID,
                        restoreClipboard: self.settings.restoreClipboardAfterPaste
                    )
                }
                self.engineOnline = true
                self.engineStatusLabel = self.client.currentStatusLabel
                if !self.isRecording && !self.isStoppingTail {
                    self.pill.show(state: .hidden)
                }
            }

            store.update(id: recordingId) {
                $0.rawText = resp.rawText
                $0.finalText = finalText
                $0.latencyMs = resp.totalMs
                $0.model = resp.model
                $0.status = finalText.isEmpty ? .empty : .completed
                $0.errorMessage = nil
            }
            await MainActor.run { self.onStateUpdated?() }
        } catch {
            let errMsg = error.localizedDescription
            NSLog("[RayoFlow] Transcription failed for %@: %@", recordingId.uuidString, errMsg)
            store.update(id: recordingId) {
                $0.status = .failed
                $0.errorMessage = errMsg
            }
            await MainActor.run {
                self.transcribingPillDelayItem?.cancel()
                self.transcribingPillDelayItem = nil
                self.engineOnline = false
                self.engineStatusLabel = "Engine offline"
                self.onStateUpdated?()
                self.pill.show(
                    state: .toast(message: "Audio saved · Transcription failed", isError: true, recordingId: recordingId),
                    autoHideAfter: 6.5
                )
            }
        }
    }

    func pasteLastTranscription() {
        guard let text = store.lastCompletedText() else {
            pill.show(state: .toast(message: "No previous dictation", isError: false, recordingId: nil), autoHideAfter: 1.5)
            return
        }
        PasteInjector.pasteText(text, targetBundleID: NSWorkspace.shared.frontmostApplication?.bundleIdentifier, restoreClipboard: settings.restoreClipboardAfterPaste)
        pill.show(state: .toast(message: "Last dictation pasted", isError: false, recordingId: nil), autoHideAfter: 1.2)
    }

    func copyLastTranscription() {
        guard let text = store.lastCompletedText() else {
            pill.show(state: .toast(message: "No previous dictation", isError: false, recordingId: nil), autoHideAfter: 1.5)
            return
        }
        PasteInjector.copyToClipboard(text)
        pill.show(state: .toast(message: "Copied to clipboard", isError: false, recordingId: nil), autoHideAfter: 1.4)
    }

    // MARK: - HotkeyManagerDelegate

    func hotkeyStartRecording(mode: RecordingMode) {
        startRecording(mode: mode)
    }

    func hotkeyUpgradeToHandsFree() {
        upgradeToHandsFree()
    }

    func hotkeyStopAndTranscribe() {
        stopAndTranscribe()
    }

    func hotkeyCancelRecording(silent: Bool) {
        cancelRecording(silent: silent)
    }

    func hotkeyPasteLast() {
        pasteLastTranscription()
    }

    func hotkeyCopyLast() {
        copyLastTranscription()
    }

    func hotkeyIsRecording() -> Bool {
        isRecording
    }

    func hotkeyCurrentRecordingMode() -> RecordingMode? {
        activeRecordingMode
    }
}
