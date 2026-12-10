import Foundation
import AppKit
import AVFoundation
import CoreAudio
import AudioToolbox
import os

struct AudioInputDevice: Identifiable, Equatable {
    let deviceID: AudioDeviceID
    let uid: String
    let name: String
    let isBuiltIn: Bool
    var id: String { uid }
}

extension DispatchGroup {
    func waitAsync() async {
        await withCheckedContinuation { cont in
            self.notify(queue: DispatchQueue.global(qos: .utility)) {
                cont.resume()
            }
        }
    }
}

struct RecordingStopResult {
    let fileURL: URL?
    let durationSec: Double
    let tailChunkIndex: Int
    let tailPCM: Data?
    let totalChunksEmitted: Int
    let matchedSpecSeq: UInt64
    let abortSpecSeq: UInt64
    let lastChunkWasForcedSplit: Bool
    let wavFlushGroup: DispatchGroup
}

final class AudioManager {
    private var engine: AVAudioEngine?
    private var engineDeviceUID: String?
    private var engineIsRunning = false
    private var needsEngineRebuildAfterStop = false
    private var engineConfigObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var idleTeardownTimer: DispatchWorkItem?
    private var muteDelayWorkItem: DispatchWorkItem?

    // Dedicated serial disk queue for all AVAudioFile open/write/close -> writeQueue never touches disk
    private let wavDiskQueue = DispatchQueue(label: "com.rayoflow.app.audio.wavdisk", qos: .utility)
    private var diskOutputFile: AVAudioFile?

    private var converter: AVAudioConverter?
    private var reusableConvertedBuffer: AVAudioPCMBuffer?
    private var targetFormat16k: AVAudioFormat?
    private var recordingStartDate: Date?
    private var currentFileURL: URL?
    private var currentRecordingID: UUID?

    private let writeQueue = DispatchQueue(label: "com.rayoflow.app.audio.write", qos: .userInteractive)
    private let bgAudioOpsQueue = DispatchQueue(label: "com.rayoflow.app.audio.ops", qos: .userInitiated)

    // Priority-inheriting unfair locks (zero priority inversion on CoreAudio realtime thread)
    private let recordingFlag = OSAllocatedUnfairLock(initialState: false)
    private let stoppingTailFlag = OSAllocatedUnfairLock(initialState: false)
    private let specEnabledFlag = OSAllocatedUnfairLock(initialState: true)

    private var isRecordingActive: Bool {
        get { recordingFlag.withLock { $0 } }
        set { recordingFlag.withLock { $0 = newValue } }
    }
    private var isStoppingTail: Bool {
        get { stoppingTailFlag.withLock { $0 } }
        set { stoppingTailFlag.withLock { $0 = newValue } }
    }
    var speculativeEnabled: Bool {
        get { specEnabledFlag.withLock { $0 } }
        set { specEnabledFlag.withLock { $0 = newValue } }
    }

    // Event-driven tail completion (fired directly on writeQueue at 50ms silence or 80ms cap)
    private var tailDeadlineWorkItem: DispatchWorkItem?
    private var tailCompletion: ((RecordingStopResult) -> Void)?
    private var tailPlaySound: Bool = false

    // Rolling 16kHz Int16 PCM buffer + persistent adaptive noise-floor VAD
    private var chunkSamples: [Int16] = []
    private var nextChunkIndex: Int = 0
    private var silenceSamplesCount: Int = 0
    private var hadSpeechInChunk: Bool = false
    private var lastChunkWasForcedSplit: Bool = false
    private var noiseFloorRMS: Float = 0.0012
    private var noiseFloorByDeviceUID: [String: Float] = [:]
    private var visualMeterCounter: Int = 0

    // S1 Speculative End-of-Speech state (serialized on writeQueue)
    private var specSeqCounter: UInt64 = UInt64(Date().timeIntervalSince1970 * 1000) << 16
    private var specActive: Bool = false
    private var specValid: Bool = false
    private var specSeq: UInt64 = 0
    private var specEndSampleIndex: Int = 0
    private var specLoudConsecutiveFrames: Int = 0
    private var lastInvalidatedSpecSeq: UInt64 = 0
    private var speechSamplesSinceInvalidated: Int = 16_000

    // Cached CoreAudio device list (invalidated via hardware listener)
    private static let deviceCacheLock = NSLock()
    private static var cachedDevices: [AudioInputDevice]? = nil
    private static var deviceListenerInstalled = false
    private static var onDevicesChangedHooks: [() -> Void] = []

    // Saved output audio state for mute-while-recording
    private var didMuteOutput = false
    private var savedOutputDeviceID: AudioDeviceID = kAudioObjectUnknown
    private var savedMuteState: UInt32 = 0
    private var savedVolumeScalar: Float32? = nil
    private var usedVolumeFallback = false

    // Pre-allocated UI sound players
    private var startPlayer: AVAudioPlayer?
    private var stopPlayer: AVAudioPlayer?
    private var cancelPlayer: AVAudioPlayer?

    var onAudioLevel: ((Float) -> Void)?
    /// Emitted synchronously on writeQueue: (recordingId, chunkIdx, rawPCM, durSec, wasForcedMidPhraseSplit)
    var onChunkReady: ((UUID, Int, Data, Double, Bool) -> Void)?
    /// S1 Speculative callbacks (synchronous on writeQueue):
    var onSpeculativeReady: ((UUID, Int, UInt64, Data, Double, Bool) -> Void)?
    var onSpeculativeInvalidated: ((UInt64) -> Void)?
    var onSpeculativePromoted: ((UUID, Int, UInt64) -> Bool)?

    init() {
        let startData = Self.makeSoftToneWAV(freqStart: 540, freqEnd: 720, durationSec: 0.045, gain: 0.13)
        let stopData = Self.makeSoftToneWAV(freqStart: 640, freqEnd: 480, durationSec: 0.045, gain: 0.12)
        let cancelData = Self.makeSoftToneWAV(freqStart: 360, freqEnd: 240, durationSec: 0.055, gain: 0.11)

        startPlayer = try? AVAudioPlayer(data: startData)
        startPlayer?.volume = 0.62
        startPlayer?.prepareToPlay()

        stopPlayer = try? AVAudioPlayer(data: stopData)
        stopPlayer?.volume = 0.62
        stopPlayer?.prepareToPlay()

        cancelPlayer = try? AVAudioPlayer(data: cancelData)
        cancelPlayer?.volume = 0.62
        cancelPlayer?.prepareToPlay()

        Self.installDeviceListenerIfNeeded()
        Self.deviceCacheLock.lock()
        Self.onDevicesChangedHooks.append { [weak self] in
            // Only tear down AVAudioEngine if the bound input device actually vanished
            let currentDevices = Self.listInputDevices()
            DispatchQueue.main.async {
                guard let self else { return }
                if let boundUID = self.engineDeviceUID,
                   boundUID != "__default__",
                   currentDevices.contains(where: { $0.uid == boundUID }) {
                    return
                }
                if self.isRecordingActive {
                    self.needsEngineRebuildAfterStop = true
                } else {
                    self.teardownEngineCompletely()
                }
            }
        }
        Self.deviceCacheLock.unlock()

        // Tear down stale AVAudioEngine after Mac lid-sleep/wake
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            if self.isRecordingActive {
                self.needsEngineRebuildAfterStop = true
            } else {
                self.teardownEngineCompletely()
            }
        }

        DispatchQueue.global(qos: .utility).async { _ = Self.listInputDevices() }
    }

    deinit {
        if let o = engineConfigObserver { NotificationCenter.default.removeObserver(o) }
        if let w = wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(w) }
    }

    // MARK: - Input Device Enumeration (Cached CoreAudio + Live Hardware Listener)

    private static func installDeviceListenerIfNeeded() {
        deviceCacheLock.lock()
        let already = deviceListenerInstalled
        if !already { deviceListenerInstalled = true }
        deviceCacheLock.unlock()
        guard !already else { return }

        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            DispatchQueue.global(qos: .utility)
        ) { _, _ in
            deviceCacheLock.lock()
            cachedDevices = nil
            let hooks = onDevicesChangedHooks
            deviceCacheLock.unlock()
            for h in hooks { h() }
        }
    }

    static func listInputDevices() -> [AudioInputDevice] {
        installDeviceListenerIfNeeded()
        deviceCacheLock.lock()
        if let cached = cachedDevices {
            deviceCacheLock.unlock()
            return cached
        }
        deviceCacheLock.unlock()

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize) == noErr else {
            return []
        }
        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize, &deviceIDs) == noErr else {
            return []
        }

        var result: [AudioInputDevice] = []
        for devID in deviceIDs {
            var streamAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreamConfiguration,
                mScope: kAudioObjectPropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            )
            var streamSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(devID, &streamAddr, 0, nil, &streamSize) == noErr,
                  streamSize >= UInt32(MemoryLayout<AudioBufferList>.size) else { continue }
            let rawBuf = UnsafeMutableRawPointer.allocate(byteCount: Int(streamSize), alignment: MemoryLayout<AudioBufferList>.alignment)
            defer { rawBuf.deallocate() }
            guard AudioObjectGetPropertyData(devID, &streamAddr, 0, nil, &streamSize, rawBuf) == noErr else { continue }
            let bufList = UnsafeMutableAudioBufferListPointer(rawBuf.assumingMemoryBound(to: AudioBufferList.self))
            let inputChannels = bufList.reduce(0) { $0 + Int($1.mNumberChannels) }
            guard inputChannels > 0 else { continue }

            let name = getDeviceStringProperty(devID, selector: kAudioDevicePropertyDeviceNameCFString) ?? "Microphone"
            let uid = getDeviceStringProperty(devID, selector: kAudioDevicePropertyDeviceUID) ?? "\(devID)"

            var transport: UInt32 = 0
            var transSize = UInt32(MemoryLayout<UInt32>.size)
            var transAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyTransportType,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectGetPropertyData(devID, &transAddr, 0, nil, &transSize, &transport)
            let isBuiltIn = (transport == kAudioDeviceTransportTypeBuiltIn)

            result.append(AudioInputDevice(deviceID: devID, uid: uid, name: name, isBuiltIn: isBuiltIn))
        }

        deviceCacheLock.lock()
        cachedDevices = result
        deviceCacheLock.unlock()
        return result
    }

    private static func getDeviceStringProperty(_ deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &cfStr) == noErr,
              let unwrapped = cfStr?.takeRetainedValue() else { return nil }
        return unwrapped as String
    }

    static func resolvePreferredDevice(uid: String?) -> AudioInputDevice? {
        let devices = listInputDevices()
        if let uid, let match = devices.first(where: { $0.uid == uid }) {
            return match
        }
        return devices.first(where: { $0.isBuiltIn }) ?? devices.first
    }

    // MARK: - Recording (45s Hot-Standby + Reusable AVAudioEngine + Pure In-Memory writeQueue + S1/S2)

    func startRecording(
        recordingId: UUID,
        to fileURL: URL,
        preferredDeviceUID: String?,
        muteOutput: Bool,
        playSound: Bool
    ) throws {
        if isRecordingActive {
            _ = stopRecordingImmediate(playSound: false, isCancel: true)
        }

        idleTeardownTimer?.cancel()
        idleTeardownTimer = nil
        muteDelayWorkItem?.cancel()
        muteDelayWorkItem = nil

        if playSound {
            playPreparedPlayer(startPlayer)
        }

        if muteOutput {
            if playSound {
                let mw = DispatchWorkItem { [weak self] in
                    guard let self, self.isRecordingActive else { return }
                    self.bgAudioOpsQueue.async { self.muteSystemOutput() }
                }
                muteDelayWorkItem = mw
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.055, execute: mw)
            } else {
                bgAudioOpsQueue.async { [weak self] in self?.muteSystemOutput() }
            }
        }

        let chosen = Self.resolvePreferredDevice(uid: preferredDeviceUID)
        let targetUID = chosen?.uid ?? "__default__"

        // Open master durable WAV on dedicated wavDiskQueue (writeQueue never blocks on disk I/O)
        wavDiskQueue.async { [weak self] in
            guard let self else { return }
            self.diskOutputFile = nil
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 16_000.0,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsNonInterleaved: false
            ]
            self.diskOutputFile = try? AVAudioFile(
                forWriting: fileURL,
                settings: settings,
                commonFormat: .pcmFormatInt16,
                interleaved: true
            )
        }

        writeQueue.sync {
            self.converter?.reset()
            self.currentRecordingID = recordingId
            self.currentFileURL = fileURL
            self.recordingStartDate = Date()
            self.chunkSamples.removeAll(keepingCapacity: true)
            self.chunkSamples.reserveCapacity(16_000 * 28)
            self.nextChunkIndex = 0
            self.silenceSamplesCount = 0
            self.hadSpeechInChunk = false
            self.lastChunkWasForcedSplit = false
            self.noiseFloorRMS = min(0.0045, self.noiseFloorByDeviceUID[targetUID] ?? 0.0012)
            self.visualMeterCounter = 0

            self.specActive = false
            self.specValid = false
            self.specSeq = 0
            self.specEndSampleIndex = 0
            self.specLoudConsecutiveFrames = 0
            self.lastInvalidatedSpecSeq = 0
            self.speechSamplesSinceInvalidated = 16_000

            self.tailCompletion = nil
            self.tailDeadlineWorkItem?.cancel()
            self.tailDeadlineWorkItem = nil
            self.isStoppingTail = false
            self.isRecordingActive = true
        }

        // PATH A: 45s Hot-Standby (<1ms startup)
        if !needsEngineRebuildAfterStop, let existing = engine, engineIsRunning, engineDeviceUID == targetUID, existing.isRunning {
            return
        }

        // PATH B: Warm-restart already-prepared AVAudioEngine (~20ms vs 120ms cold creation)
        if !needsEngineRebuildAfterStop, let existing = engine, engineDeviceUID == targetUID, !existing.isRunning {
            do {
                try existing.start()
                self.engineIsRunning = true
                return
            } catch {
                NSLog("[RayoFlow] Warm engine restart failed (%@), rebuilding cleanly", error.localizedDescription)
                teardownEngineCompletely()
            }
        } else if engine != nil {
            teardownEngineCompletely()
        }
        needsEngineRebuildAfterStop = false

        // PATH C: Cold AVAudioEngine creation (first dictation, device change, or wake-from-sleep)
        // Guard against macOS CoreAudio HAL spin hang in AVAEHalUtil::GetSubDevices:
        // zero-idle-cost 3.5s watchdog self-restarts cleanly if CoreAudio wedges the main thread.
        let watchdogCanceled = OSAllocatedUnfairLock(initialState: false)
        let watchdogWork = DispatchWorkItem {
            guard !watchdogCanceled.withLock({ $0 }) else { return }
            NSLog("[RayoFlow] WATCHDOG: CoreAudio HAL wedged >3.5s in AVAudioEngine.inputNode — self-restarting cleanly")
            let appPath = Bundle.main.bundlePath
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", "sleep 0.25 && /usr/bin/open -g \"\(appPath)\""]
            try? p.run()
            _exit(75)
        }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 3.5, execute: watchdogWork)
        defer {
            watchdogCanceled.withLock { $0 = true }
            watchdogWork.cancel()
        }

        let newEngine = AVAudioEngine()
        let inputNode = newEngine.inputNode

        if let chosen, let audioUnit = inputNode.audioUnit {
            var devID = chosen.deviceID
            let status = AudioUnitSetProperty(
                audioUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &devID,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
            if status != noErr {
                NSLog("[RayoFlow] Warning: could not bind input device %@ (OSStatus %d), using default", chosen.name, status)
            }
        }

        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            isRecordingActive = false
            wavDiskQueue.async { [weak self] in self?.diskOutputFile = nil }
            bgAudioOpsQueue.async { [weak self] in self?.restoreSystemOutput() }
            throw NSError(domain: "RayoFlow.Audio", code: 1, userInfo: [NSLocalizedDescriptionKey: "No valid microphone input detected"])
        }

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 16_000,
            channels: 1,
            interleaved: true
        ) else {
            isRecordingActive = false
            wavDiskQueue.async { [weak self] in self?.diskOutputFile = nil }
            bgAudioOpsQueue.async { [weak self] in self?.restoreSystemOutput() }
            throw NSError(domain: "RayoFlow.Audio", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to initialize 16kHz WAV format"])
        }

        guard let conv = AVAudioConverter(from: hwFormat, to: targetFormat) else {
            isRecordingActive = false
            wavDiskQueue.async { [weak self] in self?.diskOutputFile = nil }
            bgAudioOpsQueue.async { [weak self] in self?.restoreSystemOutput() }
            throw NSError(domain: "RayoFlow.Audio", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to create AVAudioConverter"])
        }

        let maxCap = AVAudioFrameCount(Double(2048) * (targetFormat.sampleRate / hwFormat.sampleRate)) + 256
        let reusable = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: maxCap)

        writeQueue.sync {
            self.converter = conv
            self.targetFormat16k = targetFormat
            self.reusableConvertedBuffer = reusable
        }

        // 512-frame tap (10.6ms at 48kHz)
        inputNode.installTap(onBus: 0, bufferSize: 512, format: hwFormat) { [weak self] buffer, _ in
            guard let self else { return }
            let (rms, db) = Self.computeRMSAndDB(buffer: buffer)

            if !self.isRecordingActive {
                if rms < 0.005 {
                    let uid = targetUID
                    self.writeQueue.async {
                        self.noiseFloorRMS = min(0.0022, max(0.0008, self.noiseFloorRMS * 0.94 + rms * 0.06))
                        self.noiseFloorByDeviceUID[uid] = self.noiseFloorRMS
                    }
                }
                return
            }

            self.writeQueue.async {
                guard self.isRecordingActive, let conv = self.converter, let tgt = self.targetFormat16k else { return }

                // Throttle visual waveform meter to ~31Hz to keep SwiftUI smooth
                self.visualMeterCounter += 1
                if !self.isStoppingTail && (self.visualMeterCounter % 3 == 0) {
                    let visualLevel = Self.dbToVisualLevel(db)
                    DispatchQueue.main.async {
                        self.onAudioLevel?(visualLevel)
                    }
                }

                let ratio = tgt.sampleRate / hwFormat.sampleRate
                let neededCap = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 128
                let converted: AVAudioPCMBuffer
                if let r = self.reusableConvertedBuffer, r.frameCapacity >= neededCap {
                    r.frameLength = 0
                    converted = r
                } else if let fresh = AVAudioPCMBuffer(pcmFormat: tgt, frameCapacity: neededCap) {
                    self.reusableConvertedBuffer = fresh
                    converted = fresh
                } else {
                    return
                }

                var didSupply = false
                var err: NSError?
                let status = conv.convert(to: converted, error: &err) { _, outStatus in
                    if didSupply {
                        outStatus.pointee = .noDataNow
                        return nil
                    }
                    didSupply = true
                    outStatus.pointee = .haveData
                    return buffer
                }

                if (status == .haveData || status == .inputRanDry), converted.frameLength > 0 {
                    // 1. Async disk append onto dedicated wavDiskQueue
                    if let diskBuf = Self.copyPCMBuffer(converted, format: tgt) {
                        self.wavDiskQueue.async { [weak self] in
                            if let f = self?.diskOutputFile {
                                try? f.write(from: diskBuf)
                            }
                        }
                    }

                    // 2. Pure in-memory rolling 16kHz PCM + Adaptive VAD + Debounced S1 + Long-Dictation S2
                    if let chData = converted.int16ChannelData {
                        let count = Int(converted.frameLength)
                        let ptr = chData[0]
                        self.chunkSamples.append(contentsOf: UnsafeBufferPointer(start: ptr, count: count))

                        // v9.1 Zero-Drop S1 Invalidation:
                        //   1. Sensitive threshold (0.0018..0.0035, never poisoned by speech) catches soft resumed speech
                        //   2. Hard 0.65s staleness cap: if key stays held >0.65s after S1 fired, always invalidate
                        if self.specActive && self.specValid {
                            let specSoftThresh = max(0.0018 as Float, self.noiseFloorRMS * 1.6)
                            if rms > specSoftThresh {
                                self.specLoudConsecutiveFrames += 1
                            } else {
                                self.specLoudConsecutiveFrames = 0
                            }
                            let samplesAfterSpec = self.chunkSamples.count - self.specEndSampleIndex
                            if self.specLoudConsecutiveFrames >= 2 || samplesAfterSpec > 10_400 {
                                let deadSeq = self.specSeq
                                self.specValid = false
                                self.specActive = false
                                self.specLoudConsecutiveFrames = 0
                                self.lastInvalidatedSpecSeq = deadSeq
                                self.speechSamplesSinceInvalidated = 0
                                self.onSpeculativeInvalidated?(deadSeq)
                            }
                        }

                        // v9.1 Calibrated VAD: never drift noiseFloorRMS upward during speech
                        let speechThreshold = max(0.0020 as Float, self.noiseFloorRMS * 2.0)
                        if rms > speechThreshold {
                            self.hadSpeechInChunk = true
                            self.silenceSamplesCount = 0
                            self.speechSamplesSinceInvalidated += count
                        } else {
                            self.silenceSamplesCount += count
                            if rms < 0.0040 {
                                self.noiseFloorRMS = min(0.0022, max(0.0008, self.noiseFloorRMS * 0.94 + rms * 0.06))
                                self.noiseFloorByDeviceUID[targetUID] = self.noiseFloorRMS
                            }
                        }

                        if self.isStoppingTail {
                            // 50ms (800 samples) silence exit; engine appends 160ms zero-padding cushion
                            if self.silenceSamplesCount >= 800 {
                                self.finishTailLocked()
                            }
                        } else {
                            self.maybeSpeculateOrSplitLocked()
                        }
                    }
                }
            }
        }

        if let oldObs = engineConfigObserver {
            NotificationCenter.default.removeObserver(oldObs)
        }
        engineConfigObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: newEngine,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            if self.isRecordingActive {
                self.needsEngineRebuildAfterStop = true
            } else {
                self.teardownEngineCompletely()
            }
        }

        newEngine.prepare()
        try newEngine.start()
        self.engine = newEngine
        self.engineDeviceUID = targetUID
        self.engineIsRunning = true
    }

    /// v9.0 Quality-First Streaming & Speculative Engine:
    ///   1. Zero mid-sentence chunking for all dictations <= 22.0s (full-context Whisper accuracy)
    ///   2. Long-dictation split: >= 22.0s at a genuine >= 450ms silence pause, or 27.0s lowest-RMS valley
    ///   3. Safe S1 Speculative End-of-Speech: fires after >= 260ms true silence on <= 14s utterances
    private func maybeSpeculateOrSplitLocked() {
        let sr = 16_000
        let n = chunkSamples.count

        // Hands-Free pure-silence cap
        let silentCap = Int(12.0 * Double(sr))
        if !hadSpeechInChunk {
            if n >= silentCap {
                chunkSamples.removeFirst(n - Int(0.6 * Double(sr)))
                silenceSamplesCount = min(silenceSamplesCount, Int(0.6 * Double(sr)))
            }
            return
        }

        // STEP 1: Long-Dictation-Only Chunking (> 20s, inside Whisper's 30s native window)
        let tier1Start = Int(20.0 * Double(sr))
        let hardCap    = Int(27.0 * Double(sr))
        let pauseTier1 = Int(0.32 * Double(sr))

        if n >= tier1Start && silenceSamplesCount >= pauseTier1 {
            let splitAt = max(Int(15.0 * Double(sr)), n - silenceSamplesCount / 2)
            emitOrPromoteChunkLocked(endIndex: splitAt, wasForcedMidPhrase: false)
            return
        }

        if n >= hardCap {
            let win = Int(0.12 * Double(sr))
            let searchStart = Int(18.0 * Double(sr))
            var bestCut = n
            var bestRMS: Float = Float.greatestFiniteMagnitude
            var pos = searchStart
            while pos + win <= n {
                var sumSq: Double = 0
                var i = pos
                while i < pos + win {
                    let s = Double(chunkSamples[i]) / 32768.0
                    sumSq += s * s
                    i += 2
                }
                let wRMS = Float(sqrt(sumSq / Double(win / 2)))
                if wRMS < bestRMS {
                    bestRMS = wRMS
                    bestCut = pos + win / 2
                }
                pos += win / 2
            }
            let valleyIsClean = bestRMS < max(0.0028, noiseFloorRMS * 2.2)
            emitOrPromoteChunkLocked(endIndex: bestCut, wasForcedMidPhrase: !valleyIsClean)
            return
        }

        // STEP 2: Safe S1 Speculative End-of-Speech Trigger (whole <= 14s utterance, >= 420ms silence)
        guard speculativeEnabled else { return }

        let minSpecSamples = Int(0.50 * Double(sr))
        let maxSpecSamples = Int(14.0 * Double(sr))
        let specPauseSamples = Int(0.42 * Double(sr))
        let specCooldown = Int(1.20 * Double(sr))

        if !specActive && n >= minSpecSamples && n <= maxSpecSamples &&
           silenceSamplesCount >= specPauseSamples &&
           speechSamplesSinceInvalidated >= specCooldown,
           let recId = currentRecordingID {
            specSeqCounter += 1
            let seq = specSeqCounter
            specActive = true
            specValid = true
            specSeq = seq
            specEndSampleIndex = n
            specLoudConsecutiveFrames = 0

            let dur = Double(n) / Double(sr)
            let pcmData = Self.rawPCMDataSlice(samples: chunkSamples, endIndex: n)
            onSpeculativeReady?(recId, nextChunkIndex, seq, pcmData, dur, lastChunkWasForcedSplit)
        }
    }

    private func emitOrPromoteChunkLocked(endIndex: Int, wasForcedMidPhrase: Bool) {
        guard endIndex > 1600, endIndex <= chunkSamples.count, let recId = currentRecordingID else { return }

        let idx = nextChunkIndex
        let prevForced = lastChunkWasForcedSplit

        if !wasForcedMidPhrase && specActive && specValid && specEndSampleIndex >= endIndex - silenceSamplesCount {
            let promotedSeq = specSeq
            if onSpeculativePromoted?(recId, idx, promotedSeq) == true {
                nextChunkIndex += 1
                lastChunkWasForcedSplit = false
                specActive = false
                specValid = false
                specSeq = 0
                specEndSampleIndex = 0
                specLoudConsecutiveFrames = 0

                chunkSamples.removeFirst(endIndex)
                silenceSamplesCount = 0
                hadSpeechInChunk = false
                return
            }
        }

        if specActive {
            let dead = specSeq
            specActive = false
            specValid = false
            specSeq = 0
            specEndSampleIndex = 0
            specLoudConsecutiveFrames = 0
            lastInvalidatedSpecSeq = dead
            onSpeculativeInvalidated?(dead)
        }

        nextChunkIndex += 1
        lastChunkWasForcedSplit = wasForcedMidPhrase
        let dur = Double(endIndex) / 16_000.0
        let pcmData = Self.rawPCMDataSlice(samples: chunkSamples, endIndex: endIndex)
        chunkSamples.removeFirst(endIndex)
        silenceSamplesCount = 0
        hadSpeechInChunk = false

        onChunkReady?(recId, idx, pcmData, dur, prevForced)
    }

    /// Event-driven adaptive tail (50ms silence / 80ms hard cap) + S1 0ms handoff
    func stopRecordingWithTail(
        tailMs: Int = 80,
        playSound: Bool,
        completion: @escaping (RecordingStopResult) -> Void
    ) {
        guard isRecordingActive else {
            completion(RecordingStopResult(
                fileURL: nil, durationSec: 0, tailChunkIndex: 0, tailPCM: nil,
                totalChunksEmitted: 0, matchedSpecSeq: 0, abortSpecSeq: 0,
                lastChunkWasForcedSplit: false, wavFlushGroup: DispatchGroup()
            ))
            return
        }

        writeQueue.async { [weak self] in
            guard let self, self.isRecordingActive else {
                completion(RecordingStopResult(
                    fileURL: nil, durationSec: 0, tailChunkIndex: 0, tailPCM: nil,
                    totalChunksEmitted: 0, matchedSpecSeq: 0, abortSpecSeq: 0,
                    lastChunkWasForcedSplit: false, wavFlushGroup: DispatchGroup()
                ))
                return
            }
            self.isStoppingTail = true
            self.tailPlaySound = playSound
            self.tailCompletion = completion

            let specFresh = self.specActive && self.specValid && (self.chunkSamples.count - self.specEndSampleIndex) <= 10_400
            if specFresh ||
               self.silenceSamplesCount >= 800 ||
               tailMs <= 0 {
                self.finishTailLocked()
                return
            }

            let work = DispatchWorkItem { [weak self] in
                self?.finishTailLocked()
            }
            self.tailDeadlineWorkItem = work
            self.writeQueue.asyncAfter(deadline: .now() + .milliseconds(tailMs), execute: work)
        }
    }

    private func finishTailLocked() {
        guard isRecordingActive, let completion = tailCompletion else { return }
        tailDeadlineWorkItem?.cancel()
        tailDeadlineWorkItem = nil
        tailCompletion = nil
        let playSound = tailPlaySound

        let elapsed = recordingStartDate.map { Date().timeIntervalSince($0) } ?? 0
        let url = currentFileURL

        isRecordingActive = false
        isStoppingTail = false
        let chunksEmitted = nextChunkIndex
        let tailIdx = nextChunkIndex
        let forcedFlag = lastChunkWasForcedSplit
        let tailHasSpeech = hadSpeechInChunk

        let matchedSeq: UInt64
        let abortSeq: UInt64
        let tailPCM: Data?

        // v9.1 HARD ZERO-DROP INVARIANT: accept S1 ONLY if <= 0.65s arrived after specEndSampleIndex
        // AND every 20ms frame after specEndSampleIndex is verified silence (< 0.0022 RMS)
        let specPostLen = max(0, chunkSamples.count - specEndSampleIndex)
        let specPostSilent: Bool = {
            guard specActive && specValid && specPostLen <= 10_400 else { return false }
            if specPostLen < 320 { return true }
            return Self.maxFrameRMS(Array(chunkSamples[specEndSampleIndex..<chunkSamples.count])) < 0.0022
        }()

        if specActive && specValid && specPostSilent {
            matchedSeq = specSeq
            abortSeq = 0
            tailPCM = nil
        } else if chunksEmitted > 0 && !tailHasSpeech && Self.maxFrameRMS(chunkSamples) < 0.0020 {
            matchedSeq = 0
            abortSeq = specActive ? specSeq : lastInvalidatedSpecSeq
            tailPCM = nil
        } else {
            matchedSeq = 0
            abortSeq = specActive ? specSeq : lastInvalidatedSpecSeq
            tailPCM = chunkSamples.count >= 1600 ? Self.rawPCMDataSlice(samples: chunkSamples, endIndex: chunkSamples.count) : nil
        }

        specActive = false
        specValid = false
        specSeq = 0
        specEndSampleIndex = 0
        specLoudConsecutiveFrames = 0
        lastInvalidatedSpecSeq = 0
        chunkSamples.removeAll(keepingCapacity: true)
        currentRecordingID = nil
        recordingStartDate = nil
        currentFileURL = nil

        let flushGroup = DispatchGroup()
        flushGroup.enter()

        wavDiskQueue.async { [weak self] in
            self?.diskOutputFile = nil
            flushGroup.leave()
        }

        let result = RecordingStopResult(
            fileURL: url,
            durationSec: elapsed,
            tailChunkIndex: tailIdx,
            tailPCM: tailPCM,
            totalChunksEmitted: chunksEmitted,
            matchedSpecSeq: matchedSeq,
            abortSpecSeq: abortSeq,
            lastChunkWasForcedSplit: forcedFlag,
            wavFlushGroup: flushGroup
        )

        completion(result)

        DispatchQueue.main.async { [weak self] in
            self?.muteDelayWorkItem?.cancel()
            self?.muteDelayWorkItem = nil
        }

        bgAudioOpsQueue.async { [weak self] in
            self?.restoreSystemOutput()
            if playSound {
                self?.playPreparedPlayer(self?.stopPlayer)
            }
        }
        scheduleIdleEnginePause()
    }

    @discardableResult
    func stopRecordingImmediate(playSound: Bool, isCancel: Bool) -> RecordingStopResult {
        var result: RecordingStopResult?
        let flushGroup = DispatchGroup()
        flushGroup.enter()

        writeQueue.sync {
            tailDeadlineWorkItem?.cancel()
            tailDeadlineWorkItem = nil
            tailCompletion = nil

            let elapsed = recordingStartDate.map { Date().timeIntervalSince($0) } ?? 0
            let url = currentFileURL

            isRecordingActive = false
            isStoppingTail = false
            let chunksEmitted = nextChunkIndex
            let tailIdx = nextChunkIndex
            let forcedFlag = lastChunkWasForcedSplit
            let abortSeq: UInt64 = specActive ? specSeq : lastInvalidatedSpecSeq

            let tailPCM: Data? = (!isCancel && chunkSamples.count >= 1600)
                ? Self.rawPCMDataSlice(samples: chunkSamples, endIndex: chunkSamples.count)
                : nil

            specActive = false
            specValid = false
            specSeq = 0
            specEndSampleIndex = 0
            specLoudConsecutiveFrames = 0
            lastInvalidatedSpecSeq = 0
            chunkSamples.removeAll(keepingCapacity: true)
            currentRecordingID = nil
            recordingStartDate = nil
            currentFileURL = nil

            result = RecordingStopResult(
                fileURL: url,
                durationSec: elapsed,
                tailChunkIndex: tailIdx,
                tailPCM: tailPCM,
                totalChunksEmitted: chunksEmitted,
                matchedSpecSeq: 0,
                abortSpecSeq: abortSeq,
                lastChunkWasForcedSplit: forcedFlag,
                wavFlushGroup: flushGroup
            )
        }

        wavDiskQueue.async { [weak self] in
            self?.diskOutputFile = nil
            flushGroup.leave()
        }

        bgAudioOpsQueue.async { [weak self] in
            self?.restoreSystemOutput()
            if playSound {
                self?.playPreparedPlayer(isCancel ? self?.cancelPlayer : self?.stopPlayer)
            }
        }
        scheduleIdleEnginePause()

        return result!
    }

    func shutdownEngine() {
        idleTeardownTimer?.cancel()
        idleTeardownTimer = nil
        teardownEngineCompletely()
    }

    func restoreSystemOutputSync() {
        muteDelayWorkItem?.cancel()
        muteDelayWorkItem = nil
        bgAudioOpsQueue.sync {
            self.restoreSystemOutput()
        }
    }

    private func scheduleIdleEnginePause() {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isRecordingActive else { return }
            if self.needsEngineRebuildAfterStop {
                self.needsEngineRebuildAfterStop = false
                self.teardownEngineCompletely()
                return
            }
            self.idleTeardownTimer?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.isRecordingActive else { return }
                if let eng = self.engine, eng.isRunning {
                    eng.stop()
                }
                self.engineIsRunning = false
            }
            self.idleTeardownTimer = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 45.0, execute: work)
        }
    }

    private func teardownEngineCompletely() {
        if let eng = engine {
            eng.inputNode.removeTap(onBus: 0)
            eng.stop()
        }
        engine = nil
        engineDeviceUID = nil
        engineIsRunning = false
        writeQueue.async { [weak self] in
            self?.converter = nil
            self?.reusableConvertedBuffer = nil
            self?.targetFormat16k = nil
        }
    }

    // MARK: - System Output Mute / Restore

    private func defaultOutputDeviceID() -> AudioDeviceID {
        var devID: AudioDeviceID = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devID)
        return devID
    }

    private func muteSystemOutput() {
        guard !didMuteOutput else { return }
        let devID = defaultOutputDeviceID()
        guard devID != kAudioObjectUnknown else { return }

        var muteAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )

        if AudioObjectHasProperty(devID, &muteAddr) {
            var isSettable: DarwinBoolean = false
            AudioObjectIsPropertySettable(devID, &muteAddr, &isSettable)
            if isSettable.boolValue {
                var currentMute: UInt32 = 0
                var size = UInt32(MemoryLayout<UInt32>.size)
                if AudioObjectGetPropertyData(devID, &muteAddr, 0, nil, &size, &currentMute) == noErr {
                    savedOutputDeviceID = devID
                    savedMuteState = currentMute
                    usedVolumeFallback = false
                    if currentMute == 0 {
                        var muteOn: UInt32 = 1
                        AudioObjectSetPropertyData(devID, &muteAddr, 0, nil, size, &muteOn)
                    }
                    didMuteOutput = true
                    return
                }
            }
        }

        var volAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(devID, &volAddr) {
            var vol: Float32 = 0
            var size = UInt32(MemoryLayout<Float32>.size)
            if AudioObjectGetPropertyData(devID, &volAddr, 0, nil, &size, &vol) == noErr {
                savedOutputDeviceID = devID
                savedVolumeScalar = vol
                usedVolumeFallback = true
                var zero: Float32 = 0
                AudioObjectSetPropertyData(devID, &volAddr, 0, nil, size, &zero)
                didMuteOutput = true
            }
        }
    }

    func restoreSystemOutput() {
        guard didMuteOutput else { return }
        defer {
            didMuteOutput = false
            savedOutputDeviceID = kAudioObjectUnknown
            savedVolumeScalar = nil
            usedVolumeFallback = false
        }
        let devID = savedOutputDeviceID
        guard devID != kAudioObjectUnknown else { return }

        if usedVolumeFallback, var prevVol = savedVolumeScalar {
            var volAddr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            let size = UInt32(MemoryLayout<Float32>.size)
            AudioObjectSetPropertyData(devID, &volAddr, 0, nil, size, &prevVol)
        } else {
            var muteAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            var restoreVal = savedMuteState
            let size = UInt32(MemoryLayout<UInt32>.size)
            AudioObjectSetPropertyData(devID, &muteAddr, 0, nil, size, &restoreVal)
        }
    }

    // MARK: - Helpers

    private static func copyPCMBuffer(_ src: AVAudioPCMBuffer, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        guard let dst = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: src.frameLength),
              let srcData = src.int16ChannelData,
              let dstData = dst.int16ChannelData else { return nil }
        dst.frameLength = src.frameLength
        memcpy(dstData[0], srcData[0], Int(src.frameLength) * MemoryLayout<Int16>.size)
        return dst
    }

    private static func computeRMSAndDB(buffer: AVAudioPCMBuffer) -> (Float, Float) {
        guard let floatData = buffer.floatChannelData else { return (0, -90) }
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return (0, -90) }
        let samples = floatData[0]
        var sum: Float = 0
        for i in 0..<frames {
            let s = samples[i]
            sum += s * s
        }
        let rms = sqrt(sum / Float(frames))
        let db = 20.0 * log10(max(rms, 1e-6))
        return (rms, db)
    }

    private static func dbToVisualLevel(_ db: Float) -> Float {
        let floorDB: Float = -54.0
        let ceilDB: Float = -16.0
        let norm = min(1.0, max(0.0, (db - floorDB) / (ceilDB - floorDB)))
        return pow(norm, 0.72)
    }

    static func rawPCMDataSlice(samples: [Int16], endIndex: Int) -> Data {
        let byteLen = min(endIndex, samples.count) * MemoryLayout<Int16>.size
        return samples.withUnsafeBytes { raw in
            guard let base = raw.baseAddress, byteLen > 0 else { return Data() }
            return Data(bytes: base, count: byteLen)
        }
    }

    static func wrapRawPCMAsWAV(_ pcmData: Data) -> Data {
        let pcmByteCount = pcmData.count
        var data = Data(capacity: 44 + pcmByteCount)
        func appendLE<T: FixedWidthInteger>(_ val: T) {
            var v = val.littleEndian
            withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8)
        appendLE(UInt32(36 + pcmByteCount))
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16))
        appendLE(UInt16(1))
        appendLE(UInt16(1))
        appendLE(UInt32(16_000))
        appendLE(UInt32(32_000))
        appendLE(UInt16(2))
        appendLE(UInt16(16))
        data.append(contentsOf: "data".utf8)
        appendLE(UInt32(pcmByteCount))
        data.append(pcmData)
        return data
    }

    private static func maxFrameRMS(_ samples: [Int16]) -> Float {
        let frame = 320
        guard samples.count >= frame else { return 0 }
        var best: Float = 0
        var pos = 0
        while pos + frame <= samples.count {
            var sumSq: Double = 0
            var i = pos
            while i < pos + frame {
                let s = Double(samples[i]) / 32768.0
                sumSq += s * s
                i += 2
            }
            let r = Float(sqrt(sumSq / Double(frame / 2)))
            if r > best { best = r }
            pos += frame
        }
        return best
    }

    private func playPreparedPlayer(_ player: AVAudioPlayer?) {
        guard let player else { return }
        DispatchQueue.main.async {
            player.currentTime = 0
            player.play()
        }
    }

    private static func makeSoftToneWAV(freqStart: Double, freqEnd: Double, durationSec: Double, gain: Double) -> Data {
        let sampleRate = 22050
        let count = Int(Double(sampleRate) * durationSec)
        var pcm = Data(capacity: count * 2)
        var phase = 0.0
        for i in 0..<count {
            let t = Double(i) / Double(max(1, count - 1))
            let freq = freqStart + (freqEnd - freqStart) * t
            phase += 2.0 * Double.pi * freq / Double(sampleRate)
            let env = sin(Double.pi * t)
            let sample = sin(phase) * env * gain
            var int16Sample = Int16(max(-32767, min(32767, sample * 32767.0))).littleEndian
            withUnsafeBytes(of: &int16Sample) { pcm.append(contentsOf: $0) }
        }
        var header = Data()
        func appendLE<T: FixedWidthInteger>(_ val: T) {
            var v = val.littleEndian
            withUnsafeBytes(of: &v) { header.append(contentsOf: $0) }
        }
        header.append(contentsOf: "RIFF".utf8)
        appendLE(UInt32(36 + pcm.count))
        header.append(contentsOf: "WAVE".utf8)
        header.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16))
        appendLE(UInt16(1))
        appendLE(UInt16(1))
        appendLE(UInt32(sampleRate))
        appendLE(UInt32(sampleRate * 2))
        appendLE(UInt16(2))
        appendLE(UInt16(16))
        header.append(contentsOf: "data".utf8)
        appendLE(UInt32(pcm.count))
        header.append(pcm)
        return header
    }
}
