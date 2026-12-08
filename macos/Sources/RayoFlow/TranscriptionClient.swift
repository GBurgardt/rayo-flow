import Foundation
import os

final class TranscriptionClient {
    private struct ClientState {
        var settings: AppSettings
        var localWhisperOnline: Bool = false
        var activeModelFilename: String = "ggml-large-v3-turbo-q8_0.bin"
    }

    private let stateLock: OSAllocatedUnfairLock<ClientState>
    private let localWhisperURL = "http://127.0.0.1:8794"
    private let localSession: URLSession
    private let udsQueue = DispatchQueue(label: "com.rayoflow.app.uds", qos: .userInteractive, attributes: .concurrent)

    private var settings: AppSettings {
        get { stateLock.withLock { $0.settings } }
        set { stateLock.withLock { $0.settings = newValue } }
    }
    var localWhisperOnline: Bool {
        get { stateLock.withLock { $0.localWhisperOnline } }
        set { stateLock.withLock { $0.localWhisperOnline = newValue } }
    }
    var activeModelFilename: String {
        get { stateLock.withLock { $0.activeModelFilename } }
        set { stateLock.withLock { $0.activeModelFilename = newValue } }
    }

    private struct LocalWhisperResp: Codable {
        let ok: Bool
        let aborted: Bool?
        let whisperMs: Int?
        let audioCtx: Int?
        let durationSec: Double?
        let text: String?
        let error: String?
    }

    init(settings: AppSettings) {
        self.stateLock = OSAllocatedUnfairLock(
            initialState: ClientState(
                settings: settings,
                localWhisperOnline: false,
                activeModelFilename: settings.modelFilename
            )
        )

        let localCfg = URLSessionConfiguration.ephemeral
        localCfg.urlCache = nil
        localCfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        localCfg.httpCookieAcceptPolicy = .never
        localCfg.httpShouldSetCookies = false
        localCfg.connectionProxyDictionary = [:]
        localCfg.httpMaximumConnectionsPerHost = 6
        localCfg.timeoutIntervalForRequest = 180
        localCfg.timeoutIntervalForResource = 180
        localCfg.waitsForConnectivity = false
        self.localSession = URLSession(configuration: localCfg)
    }

    func updateSettings(_ settings: AppSettings) {
        self.settings = settings
    }

    var currentStatusLabel: String {
        guard localWhisperOnline else { return "Engine offline" }
        let model = activeModelFilename
        if model.contains("turbo") { return "Local Metal · Turbo Q8" }
        if model.contains("large-v3-q5") { return "Local Metal · Large v3 Q5" }
        let short = model
            .replacingOccurrences(of: "ggml-", with: "")
            .replacingOccurrences(of: ".bin", with: "")
        return "Local Metal · \(short)"
    }

    func checkLocalHealth() async -> (online: Bool, modelFilename: String?) {
        guard let url = URL(string: "\(localWhisperURL)/health") else { return (false, nil) }
        var req = URLRequest(url: url)
        req.timeoutInterval = 0.6
        if let (data, resp) = try? await localSession.data(for: req),
           let http = resp as? HTTPURLResponse, http.statusCode == 200,
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           (obj["ok"] as? Bool) == true {
            let modelName = obj["model"] as? String
            stateLock.withLock {
                $0.localWhisperOnline = true
                if let m = modelName, !m.isEmpty { $0.activeModelFilename = m }
            }
            return (true, modelName)
        }
        localWhisperOnline = false
        return (false, nil)
    }

    /// Key-Down Metal GPU Pre-Wake Ping (<50us AF_UNIX datagram)
    func wakeLocalGPU() {
        LocalUDSClient.shared.wakeGPU()
    }

    /// <50us AF_UNIX datagram abort with HTTP /abort fallback
    func abortSpeculativeLocal(specId: UInt64) {
        guard specId != 0 else { return }
        if !LocalUDSClient.shared.abortSpec(id: specId) {
            guard let url = URL(string: "\(localWhisperURL)/abort") else { return }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 0.5
            req.setValue(String(specId), forHTTPHeaderField: "X-Abort-Spec-Id")
            localSession.dataTask(with: req).resume()
        }
    }

    /// Hot-swap local GGML Whisper model via POST http://127.0.0.1:8794/load
    func loadLocalModel(filename: String) async throws {
        let modelURL = AppSettings.modelPath(for: filename)
        guard FileManager.default.fileExists(atPath: modelURL.path) else {
            throw NSError(domain: "RayoFlow.Model", code: 404, userInfo: [
                NSLocalizedDescriptionKey: "Model file not found in models/: \(filename)"
            ])
        }
        guard let url = URL(string: "\(localWhisperURL)/load") else {
            throw NSError(domain: "RayoFlow.Local", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid local URL"])
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 60
        req.setValue(modelURL.path, forHTTPHeaderField: "X-Model-Path")
        req.httpBody = Data(modelURL.path.utf8)

        let (data, resp) = try await localSession.data(for: req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
            let msg = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            throw NSError(domain: "RayoFlow.Model", code: (resp as? HTTPURLResponse)?.statusCode ?? 500, userInfo: [
                NSLocalizedDescriptionKey: msg ?? "Failed to load model"
            ])
        }
        stateLock.withLock {
            $0.localWhisperOnline = true
            $0.activeModelFilename = filename
        }
    }

    /// Path 1A: Native AF_UNIX binary IPC (/tmp/rayo-whisper-fast.sock, zero TCP/HTTP/JSON overhead)
    /// Path 1B: Transparent fallback to localhost HTTP 127.0.0.1:8794
    func transcribeLocal(
        _ audioData: Data,
        isRawPCM: Bool,
        recordingId: UUID,
        language: String,
        cleanupMode: String,
        isChunk: Bool,
        rawPromptOverride: String? = nil,
        specId: UInt64 = 0,
        abortSpecId: UInt64 = 0
    ) async throws -> TranscribeResponse {
        let t0 = Date()
        let promptStr = rawPromptOverride ?? ""

        try Task.checkCancellation()

        // Path 1A: Native AF_UNIX binary IPC (<0.4ms wire overhead)
        let udsRes: LocalUDSClient.Result? = await withCheckedContinuation { cont in
            udsQueue.async {
                if Task.isCancelled {
                    cont.resume(returning: LocalUDSClient.Result(ok: false, aborted: true, whisperMs: 0, audioCtx: 0, text: ""))
                    return
                }
                let r = LocalUDSClient.shared.inferSync(
                    audioData: audioData,
                    isRawPCM: isRawPCM,
                    language: language,
                    prompt: promptStr,
                    specId: specId,
                    abortSpecId: abortSpecId
                )
                cont.resume(returning: r)
            }
        }

        if let r = udsRes {
            if r.aborted {
                throw CancellationError()
            }
            guard r.ok else {
                throw NSError(domain: "RayoFlow.LocalUDS", code: 500, userInfo: [NSLocalizedDescriptionKey: "Local UDS inference error"])
            }
            localWhisperOnline = true
            let raw = r.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let final = LocalPostProcessor.shared.process(raw, mode: isChunk ? "raw" : cleanupMode)
            let totalMs = Int(Date().timeIntervalSince(t0) * 1000)

            return TranscribeResponse(
                ok: true,
                recordingId: recordingId.uuidString,
                text: final,
                rawText: raw,
                model: "local-metal-uds",
                language: language,
                mode: cleanupMode,
                whisperMs: r.whisperMs,
                totalMs: totalMs,
                error: nil
            )
        }

        // Path 1B: HTTP fallback to 127.0.0.1:8794
        guard let url = URL(string: "\(localWhisperURL)/inference") else {
            throw NSError(domain: "RayoFlow.Local", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid local URL"])
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = isChunk ? 30 : 180
        req.httpBody = audioData
        req.setValue(isRawPCM ? "audio/pcm" : "audio/wav", forHTTPHeaderField: "Content-Type")
        req.setValue(language, forHTTPHeaderField: "X-Language")
        if !promptStr.isEmpty {
            var cs = CharacterSet.urlQueryAllowed
            cs.remove(charactersIn: "+&=%")
            if let enc = promptStr.addingPercentEncoding(withAllowedCharacters: cs) {
                req.setValue(enc, forHTTPHeaderField: "X-Prompt-URI")
            }
        }
        if specId != 0 { req.setValue(String(specId), forHTTPHeaderField: "X-Spec-Id") }
        if abortSpecId != 0 { req.setValue(String(abortSpecId), forHTTPHeaderField: "X-Abort-Spec-Id") }

        let (data, resp) = try await localSession.data(for: req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
            localWhisperOnline = false
            throw NSError(
                domain: "RayoFlow.Local",
                code: (resp as? HTTPURLResponse)?.statusCode ?? -1,
                userInfo: [NSLocalizedDescriptionKey: "Local rayo-whisper-fast engine is offline"]
            )
        }
        let decoded = try JSONDecoder().decode(LocalWhisperResp.self, from: data)
        if decoded.aborted == true { throw CancellationError() }
        guard decoded.ok else {
            throw NSError(domain: "RayoFlow.Local", code: 500, userInfo: [NSLocalizedDescriptionKey: decoded.error ?? "Local inference error"])
        }
        localWhisperOnline = true
        let raw = (decoded.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let final = LocalPostProcessor.shared.process(raw, mode: isChunk ? "raw" : cleanupMode)
        let totalMs = Int(Date().timeIntervalSince(t0) * 1000)

        return TranscribeResponse(
            ok: true,
            recordingId: recordingId.uuidString,
            text: final,
            rawText: raw,
            model: "local-metal-http",
            language: language,
            mode: cleanupMode,
            whisperMs: decoded.whisperMs ?? totalMs,
            totalMs: totalMs,
            error: nil
        )
    }

    func transcribe(
        audioURL: URL,
        recordingId: UUID,
        language: String,
        cleanupMode: String
    ) async throws -> TranscribeResponse {
        let audioData = try Data(contentsOf: audioURL)
        return try await transcribeLocal(
            audioData,
            isRawPCM: false,
            recordingId: recordingId,
            language: language,
            cleanupMode: cleanupMode,
            isChunk: false
        )
    }

    func finalizeStreamLocal(
        prefixChunkTasks: [Int: Task<String, Error>],
        lastCompletedPrefixText: String?,
        lastChunkWasForcedSplit: Bool,
        matchedSpecTask: Task<String, Error>?,
        matchedSpecFallbackPCM: Data?,
        tailPCM: Data?,
        abortSpecId: UInt64,
        recordingId: UUID,
        language: String,
        cleanupMode: String
    ) async throws -> TranscribeResponse {
        let t0 = Date()

        // Zero-wrapper fast path: pure S1 speculative hit with no prefix chunks
        if prefixChunkTasks.isEmpty, let specTask = matchedSpecTask {
            if let rawPiece = try? await specTask.value {
                let finalText = LocalPostProcessor.shared.process(rawPiece, mode: cleanupMode)
                let totalMs = Int(Date().timeIntervalSince(t0) * 1000)
                return TranscribeResponse(
                    ok: true,
                    recordingId: recordingId.uuidString,
                    text: finalText,
                    rawText: rawPiece,
                    model: "local-metal-spec",
                    language: language,
                    mode: cleanupMode,
                    whisperMs: 0,
                    totalMs: totalMs,
                    error: nil
                )
            }
            if let fbPCM = matchedSpecFallbackPCM {
                return try await transcribeLocal(
                    fbPCM,
                    isRawPCM: true,
                    recordingId: recordingId,
                    language: language,
                    cleanupMode: cleanupMode,
                    isChunk: false
                )
            }
        }

        // Streaming chunks + optional S1 spec tail or parallel tailPCM
        let promptForTail = LocalPostProcessor.shared.rawContinuationPrompt(
            previousChunkText: lastCompletedPrefixText,
            wasForcedMidPhraseSplit: lastChunkWasForcedSplit
        )

        let spawnedTailTask: Task<(String, Int), Error>? = {
            guard matchedSpecTask == nil, let tailPCM, tailPCM.count >= 3200 else { return nil }
            return Task(priority: .userInitiated) {
                let r = try await self.transcribeLocal(
                    tailPCM,
                    isRawPCM: true,
                    recordingId: recordingId,
                    language: language,
                    cleanupMode: "raw",
                    isChunk: true,
                    rawPromptOverride: promptForTail,
                    abortSpecId: abortSpecId
                )
                return ((r.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines), r.whisperMs ?? 0)
            }
        }()

        var prefixPieces: [String] = []
        for idx in prefixChunkTasks.keys.sorted() {
            guard let task = prefixChunkTasks[idx] else { continue }
            let piece = try await task.value
            if !piece.isEmpty { prefixPieces.append(piece) }
        }

        var tailPiece = ""
        var whisperMs = 0
        if let specTask = matchedSpecTask {
            if let sp = try? await specTask.value {
                tailPiece = sp
            } else if let fbPCM = matchedSpecFallbackPCM {
                let localRetry = try await transcribeLocal(
                    fbPCM,
                    isRawPCM: true,
                    recordingId: recordingId,
                    language: language,
                    cleanupMode: "raw",
                    isChunk: true,
                    rawPromptOverride: promptForTail
                )
                tailPiece = (localRetry.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                whisperMs = localRetry.whisperMs ?? 0
            } else {
                throw NSError(domain: "RayoFlow.Spec", code: -2, userInfo: [NSLocalizedDescriptionKey: "Speculative tail failed"])
            }
        } else if let spawnedTailTask {
            let (tp, wms) = try await spawnedTailTask.value
            tailPiece = tp
            whisperMs = wms
        }

        var pieces = prefixPieces
        if !tailPiece.isEmpty { pieces.append(tailPiece) }
        let stitchedRaw = pieces.joined(separator: " ")
        let finalText = LocalPostProcessor.shared.process(stitchedRaw, mode: cleanupMode)
        let totalMs = Int(Date().timeIntervalSince(t0) * 1000)

        return TranscribeResponse(
            ok: true,
            recordingId: recordingId.uuidString,
            text: finalText,
            rawText: stitchedRaw,
            model: matchedSpecTask != nil ? "local-metal-spec" : "local-metal-uds",
            language: language,
            mode: cleanupMode,
            whisperMs: whisperMs,
            totalMs: totalMs,
            error: nil
        )
    }
}
