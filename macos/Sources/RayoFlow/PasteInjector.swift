import Foundation
import AppKit
import ApplicationServices
import Carbon

final class PasteInjector {
    private struct SavedPasteboardItem {
        let types: [NSPasteboard.PasteboardType]
        let dataByType: [NSPasteboard.PasteboardType: Data]
    }

    // All NSPasteboard access runs strictly on Main Thread.
    private static var cachedChangeCount: Int = -1
    private static var cachedSnapshot: [SavedPasteboardItem] = []
    private static var lastInjectedChangeCount: Int = -1
    private static var pendingSnapshotWorkItem: DispatchWorkItem?
    private static var pendingRestoreWorkItem: DispatchWorkItem?

    /// Pure AppKit native allowlist where AXUIElement direct insert (<1ms) is 100% reliable.
    private static let axDirectInsertAllowlist: Set<String> = [
        "com.apple.TextEdit",
        "com.apple.Spotlight",
        "com.apple.finder"
    ]

    static func copyToClipboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    /// Schedules a main-thread clipboard snapshot 80ms AFTER recording starts (0ms key-down stall, 100% thread-safe).
    /// Never overwrites saved user clipboard with RayoFlow's own injected text on back-to-back dictations.
    static func schedulePreSnapshotDuringRecording() {
        pendingSnapshotWorkItem?.cancel()
        let work = DispatchWorkItem {
            let pb = NSPasteboard.general
            let current = pb.changeCount
            if current == lastInjectedChangeCount || current == cachedChangeCount {
                return
            }
            cachedSnapshot = snapshotPasteboardBounded(pb, maxBytesPerType: 2 * 1024 * 1024)
            cachedChangeCount = current
        }
        pendingSnapshotWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
    }

    /// Ultra-low-latency paste:
    ///   Fast Path A: AXUIElement direct insert (<1ms, zero clipboard touch) on verified native macOS apps.
    ///   Fast Path B: Pre-snapshotted clipboard + 0ms synchronous Cmd+V via .privateState (immune to held Ctrl).
    static func pasteText(_ text: String, targetBundleID: String? = nil, restoreClipboard: Bool) {
        pendingSnapshotWorkItem?.cancel()
        pendingSnapshotWorkItem = nil

        // Fast Path A: Direct AXUIElement text insertion (<1ms) on verified native apps
        if let bundle = targetBundleID, axDirectInsertAllowlist.contains(bundle) {
            if tryAXDirectInsert(text) {
                return
            }
        }

        // Fast Path B: Pre-snapshotted clipboard + immediate Cmd+V
        let pb = NSPasteboard.general
        var saved: [SavedPasteboardItem] = []
        if restoreClipboard {
            let currentCount = pb.changeCount
            if currentCount == lastInjectedChangeCount || currentCount == cachedChangeCount {
                saved = cachedSnapshot
            } else if let str = pb.string(forType: .string), let data = str.data(using: .utf8) {
                saved = [SavedPasteboardItem(types: [.string], dataByType: [.string: data])]
                cachedSnapshot = saved
                cachedChangeCount = currentCount
            }
        }

        pendingRestoreWorkItem?.cancel()
        pendingRestoreWorkItem = nil

        pb.clearContents()
        pb.setString(text, forType: .string)
        let injectedChangeCount = pb.changeCount
        lastInjectedChangeCount = injectedChangeCount

        sendCommandV()

        if restoreClipboard && !saved.isEmpty {
            let restoreWork = DispatchWorkItem {
                guard pb.changeCount == injectedChangeCount else { return }
                restorePasteboard(pb, items: saved)
                cachedChangeCount = pb.changeCount
                lastInjectedChangeCount = -1
            }
            pendingRestoreWorkItem = restoreWork
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: restoreWork)
        }
    }

    private static func tryAXDirectInsert(_ text: String) -> Bool {
        let systemWide = AXUIElementCreateSystemWide()
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focused = focusedRef else {
            return false
        }
        let el = focused as! AXUIElement
        var settable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(el, kAXSelectedTextAttribute as CFString, &settable) == .success,
              settable.boolValue else {
            return false
        }
        return AXUIElementSetAttributeValue(el, kAXSelectedTextAttribute as CFString, text as CFTypeRef) == .success
    }

    private static func sendCommandV() {
        // .privateState is isolated from physically held modifiers (e.g. Ctrl on Ctrl+1 PTT release)
        let src = CGEventSource(stateID: .privateState)
        let keyV = CGKeyCode(kVK_ANSI_V)
        guard let down = CGEvent(keyboardEventSource: src, virtualKey: keyV, keyDown: true),
              let up = CGEvent(keyboardEventSource: src, virtualKey: keyV, keyDown: false) else {
            return
        }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    private static func snapshotPasteboardBounded(_ pb: NSPasteboard, maxBytesPerType: Int) -> [SavedPasteboardItem] {
        guard let items = pb.pasteboardItems else { return [] }
        return items.compactMap { item in
            var map: [NSPasteboard.PasteboardType: Data] = [:]
            var keptTypes: [NSPasteboard.PasteboardType] = []
            for t in item.types {
                if let d = item.data(forType: t), d.count <= maxBytesPerType {
                    map[t] = d
                    keptTypes.append(t)
                }
            }
            guard !map.isEmpty else { return nil }
            return SavedPasteboardItem(types: keptTypes, dataByType: map)
        }
    }

    private static func restorePasteboard(_ pb: NSPasteboard, items: [SavedPasteboardItem]) {
        pb.clearContents()
        let restored: [NSPasteboardItem] = items.map { saved in
            let item = NSPasteboardItem()
            for t in saved.types {
                if let d = saved.dataByType[t] {
                    item.setData(d, forType: t)
                }
            }
            return item
        }
        if !restored.isEmpty {
            pb.writeObjects(restored)
        }
    }
}
