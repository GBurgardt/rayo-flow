import Foundation
import AppKit
import Carbon

protocol HotkeyManagerDelegate: AnyObject {
    func hotkeyStartRecording(mode: RecordingMode)
    func hotkeyUpgradeToHandsFree()
    func hotkeyStopAndTranscribe()
    func hotkeyCancelRecording(silent: Bool)
    func hotkeyPasteLast()
    func hotkeyCopyLast()
    func hotkeyIsRecording() -> Bool
    func hotkeyCurrentRecordingMode() -> RecordingMode?
}

final class HotkeyManager {
    weak var delegate: HotkeyManagerDelegate?
    var onTapStateChanged: ((Bool) -> Void)?

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var retryTimer: Timer?

    // Carbon fallback hotkeys (ensures Ctrl+2 works even if WindowServer intercepts cgSessionEventTap)
    private var carbonHandlerRef: EventHandlerRef?
    private var carbonHotKeyRefs: [EventHotKeyRef] = []
    private var lastCtrl2HandledAt: TimeInterval = 0

    // Track key state for exact Push-to-Talk, Fn Double-Tap Hands-Free, and Fn+Space disambiguation
    private var fnDown = false
    private var fnDownAt: TimeInterval = 0
    private var fnUsedAsModifier = false
    private var fnStartedPTT = false
    private var fnEnteredHandsFreeThisHold = false
    private var fnWasHandsFreeOnDown = false
    private var fnHandsFreeToggledThisHold = false
    private var lastFnQuickTapUpAt: TimeInterval = 0

    private var ctrl1Down = false
    private var pendingStartWork: DispatchWorkItem?
    private var pendingCancelWork: DispatchWorkItem?

    var isTapActive: Bool { eventTap != nil }

    private func scheduleStart(mode: RecordingMode) {
        pendingStartWork?.cancel()
        pendingCancelWork?.cancel()
        pendingCancelWork = nil
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingStartWork = nil
            self.delegate?.hotkeyStartRecording(mode: mode)
        }
        pendingStartWork = work
        DispatchQueue.main.async(execute: work)
    }

    private func scheduleCancel(silent: Bool) {
        if let pending = pendingStartWork {
            pending.cancel()
            pendingStartWork = nil
            return
        }
        pendingCancelWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingCancelWork = nil
            self.delegate?.hotkeyCancelRecording(silent: silent)
        }
        pendingCancelWork = work
        DispatchQueue.main.async(execute: work)
    }

    private func directStopOrCancelPendingStart() {
        if let pending = pendingStartWork {
            pending.cancel()
            pendingStartWork = nil
            return
        }
        delegate?.hotkeyStopAndTranscribe()
    }

    func start() {
        registerCarbonFallbackHotkeys()
        attemptCreateTap()
        retryTimer?.invalidate()
        retryTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.eventTap == nil {
                self.attemptCreateTap()
            } else if let tap = self.eventTap, !CGEvent.tapIsEnabled(tap: tap) {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
        }
    }

    func stop() {
        retryTimer?.invalidate()
        retryTimer = nil
        unregisterCarbonHotkeys()
        if let src = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
            runLoopSource = nil
        }
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            eventTap = nil
        }
    }

    // MARK: - Carbon System-Level Hotkey Fallback for Ctrl+2, Cmd+Ctrl+V, Cmd+Ctrl+C

    private func registerCarbonFallbackHotkeys() {
        guard carbonHandlerRef == nil else { return }
        var eventSpec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData -> OSStatus in
                guard let userData, let event else { return noErr }
                let mgr = Unmanaged<HotkeyManager>.fromOpaque(userData).takeUnretainedValue()
                var hkID = EventHotKeyID()
                let err = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hkID
                )
                if err == noErr {
                    mgr.handleCarbonHotKey(id: hkID.id)
                }
                return noErr
            },
            1,
            &eventSpec,
            selfPtr,
            &carbonHandlerRef
        )
        guard status == noErr else { return }

        let sig: OSType = 0x5259464C // 'RYFL'
        let bindings: [(UInt32, UInt32, UInt32)] = [
            (1, UInt32(kVK_ANSI_2), UInt32(controlKey)),
            (2, UInt32(kVK_ANSI_Keypad2), UInt32(controlKey)),
            (3, UInt32(kVK_ANSI_V), UInt32(cmdKey | controlKey)),
            (4, UInt32(kVK_ANSI_C), UInt32(cmdKey | controlKey)),
        ]
        for (id, code, mods) in bindings {
            var ref: EventHotKeyRef?
            let hkID = EventHotKeyID(signature: sig, id: id)
            if RegisterEventHotKey(code, mods, hkID, GetApplicationEventTarget(), 0, &ref) == noErr, let ref {
                carbonHotKeyRefs.append(ref)
            }
        }
    }

    private func unregisterCarbonHotkeys() {
        for ref in carbonHotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        carbonHotKeyRefs.removeAll()
        if let handler = carbonHandlerRef {
            RemoveEventHandler(handler)
            carbonHandlerRef = nil
        }
    }

    private func handleCarbonHotKey(id: UInt32) {
        let now = ProcessInfo.processInfo.systemUptime
        switch id {
        case 1, 2: // Ctrl + 2
            guard now - lastCtrl2HandledAt > 0.15 else { return }
            lastCtrl2HandledAt = now
            NSLog("[RayoFlow] Hotkey triggered via Carbon: Ctrl+2")
            toggleHandsFree()
        case 3: // Cmd + Ctrl + V
            DispatchQueue.main.async { [weak self] in self?.delegate?.hotkeyPasteLast() }
        case 4: // Cmd + Ctrl + C
            DispatchQueue.main.async { [weak self] in self?.delegate?.hotkeyCopyLast() }
        default:
            break
        }
    }

    private func toggleHandsFree() {
        let isRec = delegate?.hotkeyIsRecording() ?? false
        DispatchQueue.main.async { [weak self] in
            if isRec {
                self?.delegate?.hotkeyStopAndTranscribe()
            } else {
                self?.delegate?.hotkeyStartRecording(mode: .handsFree)
            }
        }
    }

    // MARK: - CGEventTap (Fn, Fn×2, Fn+Space, Ctrl+1, Ctrl+2, Esc, Cmd+Ctrl+V/C)

    private func attemptCreateTap() {
        guard eventTap == nil else { return }
        let mask = (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let callback: CGEventTapCallBack = { proxy, type, event, userInfo in
            guard let userInfo else { return Unmanaged.passUnretained(event) }
            let mgr = Unmanaged<HotkeyManager>.fromOpaque(userInfo).takeUnretainedValue()
            return mgr.handleEvent(proxy: proxy, type: type, event: event)
        }

        // Prefer HID-level tap (intercepts before WindowServer symbolic hotkeys), fall back to session tap
        let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: CGEventMask(mask),
            callback: callback,
            userInfo: refcon
        ) ?? CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: CGEventMask(mask),
            callback: callback,
            userInfo: refcon
        )

        guard let tap else { return }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.eventTap = tap
        self.runLoopSource = source
        NSLog("[RayoFlow] CGEventTap active — listening for Fn, Fn×2, Fn+Space, Ctrl+1, Ctrl+2, Esc, Cmd+Ctrl+V/C")
        DispatchQueue.main.async { [weak self] in
            self?.onTapStateChanged?(true)
        }
    }

    private func handleEvent(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
        let flags = event.flags
        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0

        let hasCmd = flags.contains(.maskCommand)
        let hasCtrl = flags.contains(.maskControl)
        let hasOpt = flags.contains(.maskAlternate)
        let hasShift = flags.contains(.maskShift)
        let hasFn = flags.contains(.maskSecondaryFn)

        // MARK: 1. Flags changed (Fn / Globe key = 63, or Control release during Ctrl+1 PTT)
        if type == .flagsChanged {
            if ctrl1Down && !hasCtrl {
                ctrl1Down = false
                directStopOrCancelPendingStart()
            }

            if keyCode == kVK_Function {
                let now = ProcessInfo.processInfo.systemUptime
                if hasFn && !fnDown {
                    if hasCmd || hasCtrl || hasOpt || hasShift {
                        return Unmanaged.passUnretained(event)
                    }
                    fnDown = true
                    fnDownAt = now
                    fnUsedAsModifier = false
                    fnStartedPTT = false
                    fnEnteredHandsFreeThisHold = false
                    fnHandsFreeToggledThisHold = false

                    let alreadyRecording = ((delegate?.hotkeyIsRecording() ?? false) || pendingStartWork != nil) && pendingCancelWork == nil
                    let currentMode = delegate?.hotkeyCurrentRecordingMode()
                    fnWasHandsFreeOnDown = (alreadyRecording && currentMode == .handsFree)

                    if !alreadyRecording {
                        // Second tap of a fast Fn double-tap (within 0.45s of previous quick release)
                        if now - lastFnQuickTapUpAt <= 0.45 {
                            lastFnQuickTapUpAt = 0
                            fnEnteredHandsFreeThisHold = true
                            NSLog("[RayoFlow] Fn double-tap -> Hands-Free started")
                            scheduleStart(mode: .handsFree)
                        } else {
                            // Normal Fn press -> start Push-to-Talk immediately
                            fnStartedPTT = true
                            scheduleStart(mode: .pushToTalk)
                        }
                    }
                } else if !hasFn && fnDown {
                    let heldDuration = now - fnDownAt
                    let wasPTT = fnStartedPTT
                    let enteredHF = fnEnteredHandsFreeThisHold
                    let wasHFOnDown = fnWasHandsFreeOnDown
                    let wasModifier = fnUsedAsModifier
                    let wasToggled = fnHandsFreeToggledThisHold

                    fnDown = false
                    fnStartedPTT = false
                    fnEnteredHandsFreeThisHold = false
                    fnWasHandsFreeOnDown = false
                    fnUsedAsModifier = false
                    fnHandsFreeToggledThisHold = false

                    if wasHFOnDown && !wasToggled && !wasModifier {
                        // Single Fn tap while already in Hands-Free -> direct stop
                        lastFnQuickTapUpAt = 0
                        directStopOrCancelPendingStart()
                    } else if wasPTT && !enteredHF && !wasModifier && !wasToggled {
                        if heldDuration < 0.28 {
                            // Quick tap -> silently cancel PTT and arm double-tap window (0.45s)
                            lastFnQuickTapUpAt = now
                            scheduleCancel(silent: true)
                        } else {
                            // Normal PTT hold released -> direct stop
                            lastFnQuickTapUpAt = 0
                            directStopOrCancelPendingStart()
                        }
                    }
                }
            }
            return Unmanaged.passUnretained(event)
        }

        // MARK: 2. KeyDown
        if type == .keyDown {
            // Fn + Space -> Hands-Free toggle / upgrade from Fn PTT
            if keyCode == kVK_Space && (fnDown || hasFn) && !hasCmd && !hasCtrl && !hasOpt && !hasShift {
                if isRepeat { return nil }
                fnHandsFreeToggledThisHold = true
                lastFnQuickTapUpAt = 0
                let isRec = delegate?.hotkeyIsRecording() ?? false
                let mode = delegate?.hotkeyCurrentRecordingMode()

                if isRec && mode == .pushToTalk && fnStartedPTT {
                    fnEnteredHandsFreeThisHold = true
                    DispatchQueue.main.async { [weak self] in
                        self?.delegate?.hotkeyUpgradeToHandsFree()
                    }
                } else if isRec && mode == .handsFree {
                    DispatchQueue.main.async { [weak self] in
                        self?.delegate?.hotkeyStopAndTranscribe()
                    }
                } else if !isRec {
                    fnEnteredHandsFreeThisHold = true
                    DispatchQueue.main.async { [weak self] in
                        self?.delegate?.hotkeyStartRecording(mode: .handsFree)
                    }
                }
                return nil
            }

            // Fn combined with another key (e.g. Fn+Delete, Fn+Arrow, Fn+F-key) -> treat as normal modifier
            if fnDown && fnStartedPTT && !fnEnteredHandsFreeThisHold && keyCode != kVK_Space {
                let held = ProcessInfo.processInfo.systemUptime - fnDownAt
                if held < 0.45 {
                    fnUsedAsModifier = true
                    fnStartedPTT = false
                    lastFnQuickTapUpAt = 0
                    DispatchQueue.main.async { [weak self] in
                        self?.delegate?.hotkeyCancelRecording(silent: true)
                    }
                }
            }

            // Esc (53) -> Cancel recording ONLY if currently recording
            if keyCode == kVK_Escape && !hasCmd && !hasCtrl && !hasOpt && !hasShift {
                if delegate?.hotkeyIsRecording() == true {
                    ctrl1Down = false
                    fnStartedPTT = false
                    lastFnQuickTapUpAt = 0
                    DispatchQueue.main.async { [weak self] in
                        self?.delegate?.hotkeyCancelRecording(silent: false)
                    }
                    return nil
                }
                return Unmanaged.passUnretained(event)
            }

            // Ctrl + 1 -> Push-to-Talk alternative
            if (keyCode == kVK_ANSI_1 || keyCode == kVK_ANSI_Keypad1) && hasCtrl && !hasCmd && !hasOpt && !hasShift {
                if !isRepeat && !ctrl1Down {
                    ctrl1Down = true
                    if delegate?.hotkeyIsRecording() == false && pendingStartWork == nil {
                        scheduleStart(mode: .pushToTalk)
                    }
                }
                return nil
            }

            // Ctrl + 2 -> Hands-Free alternative
            if (keyCode == kVK_ANSI_2 || keyCode == kVK_ANSI_Keypad2) && hasCtrl && !hasCmd && !hasOpt && !hasShift {
                if isRepeat { return nil }
                let now = ProcessInfo.processInfo.systemUptime
                guard now - lastCtrl2HandledAt > 0.15 else { return nil }
                lastCtrl2HandledAt = now
                NSLog("[RayoFlow] Hotkey triggered via CGEventTap: Ctrl+2")
                toggleHandsFree()
                return nil
            }

            // Cmd + Ctrl + V -> Re-paste last dictation
            if keyCode == kVK_ANSI_V && hasCmd && hasCtrl && !hasOpt && !hasShift {
                if isRepeat { return nil }
                DispatchQueue.main.async { [weak self] in
                    self?.delegate?.hotkeyPasteLast()
                }
                return nil
            }

            // Cmd + Ctrl + C -> Copy last dictation
            if keyCode == kVK_ANSI_C && hasCmd && hasCtrl && !hasOpt && !hasShift {
                if isRepeat { return nil }
                DispatchQueue.main.async { [weak self] in
                    self?.delegate?.hotkeyCopyLast()
                }
                return nil
            }
        }

        // MARK: 3. KeyUp
        if type == .keyUp {
            if (keyCode == kVK_ANSI_1 || keyCode == kVK_ANSI_Keypad1) && ctrl1Down {
                ctrl1Down = false
                directStopOrCancelPendingStart()
                return nil
            }
            if (keyCode == kVK_ANSI_2 || keyCode == kVK_ANSI_Keypad2) && hasCtrl && !hasCmd && !hasOpt && !hasShift {
                return nil
            }
            if keyCode == kVK_Space && (fnDown || hasFn || fnHandsFreeToggledThisHold) && !hasCmd && !hasCtrl && !hasOpt {
                return nil
            }
        }

        return Unmanaged.passUnretained(event)
    }
}
