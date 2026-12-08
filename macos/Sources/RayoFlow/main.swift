import Foundation
import AppKit
import AVFoundation
import ApplicationServices

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let controller = FlowController()
    private let menu = NSMenu()
    private var actionRegistry: [Int: () -> Void] = [:]
    private var nextTag = 100

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        menu.delegate = self
        statusItem.menu = menu

        controller.onStateUpdated = { [weak self] in
            DispatchQueue.main.async {
                self?.updateStatusIcon()
            }
        }

        // Request mic permission proactively if undetermined (non-blocking)
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
        }

        // Register RayoFlow in macOS Accessibility list if not yet trusted
        if !AXIsProcessTrusted() {
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
        }

        controller.start()
        updateStatusIcon()
        NSLog("[RayoFlow] Started cleanly (Accessibility=%@, Mic=%d)",
              AXIsProcessTrusted() ? "YES" : "NO",
              AVCaptureDevice.authorizationStatus(for: .audio).rawValue)
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller.shutdown()
    }

    private func updateStatusIcon() {
        guard let btn = statusItem.button else { return }
        let failedCount = controller.store.failedRecords().count
        let symbolName: String
        if controller.hotkeyIsRecording() {
            symbolName = "waveform.circle.fill"
        } else if failedCount > 0 {
            symbolName = "waveform.badge.exclamationmark"
        } else if !controller.hotkeys.isTapActive {
            symbolName = "waveform.badge.minus"
        } else {
            symbolName = "waveform"
        }

        let cfg = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: "RayoFlow")?.withSymbolConfiguration(cfg) {
            img.isTemplate = true
            btn.image = img
        }
        btn.title = failedCount > 0 ? " \(failedCount)" : ""
    }

    // MARK: - Dynamic Menu Construction

    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuildMenu()
    }

    private func addActionItem(to targetMenu: NSMenu, title: String, keyEquivalent: String = "", state: NSControl.StateValue = .off, enabled: Bool = true, action: @escaping () -> Void) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(handleMenuAction(_:)), keyEquivalent: keyEquivalent)
        item.target = self
        item.state = state
        item.isEnabled = enabled
        let tag = nextTag
        nextTag += 1
        item.tag = tag
        actionRegistry[tag] = action
        targetMenu.addItem(item)
        return item
    }

    @objc private func handleMenuAction(_ sender: NSMenuItem) {
        actionRegistry[sender.tag]?()
    }

    private func rebuildMenu() {
        menu.removeAllItems()
        actionRegistry.removeAll()
        nextTag = 100

        // 1. Local Engine Status Header
        let statusTitle = controller.engineOnline
            ? "● Ready (\(controller.engineStatusLabel))"
            : "○ Local engine offline (audio still saved locally)"
        let statusRow = NSMenuItem(title: statusTitle, action: nil, keyEquivalent: "")
        statusRow.isEnabled = false
        menu.addItem(statusRow)

        // Permissions warning if needed
        let axOK = AXIsProcessTrusted()
        let micOK = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        if !axOK || !micOK {
            menu.addItem(.separator())
            if !axOK {
                _ = addActionItem(to: menu, title: "⚠️ Enable Accessibility (for Fn & auto-paste)") {
                    let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                    _ = AXIsProcessTrustedWithOptions(opts)
                    self.openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
                }
            }
            if !micOK {
                _ = addActionItem(to: menu, title: "⚠️ Enable Microphone Permission") {
                    self.openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
                }
            }
        }

        menu.addItem(.separator())

        // 2. Quick Dictation & Last Transcription Actions
        if controller.hotkeyIsRecording() {
            _ = addActionItem(to: menu, title: "Stop & Transcribe (✓)") { [weak self] in
                self?.controller.stopAndTranscribe()
            }
            _ = addActionItem(to: menu, title: "Cancel Recording (Esc)") { [weak self] in
                self?.controller.cancelRecording(silent: false)
            }
        } else {
            _ = addActionItem(to: menu, title: "Dictate Now (Fn / Fn×2 / Fn+Space)") { [weak self] in
                self?.controller.startRecording(mode: .handsFree)
            }
        }

        let hasLast = controller.store.lastCompletedText() != nil
        _ = addActionItem(to: menu, title: "Paste Last Dictation (⌃⌘V)", enabled: hasLast) { [weak self] in
            self?.controller.pasteLastTranscription()
        }
        _ = addActionItem(to: menu, title: "Copy Last Dictation (⌃⌘C)", enabled: hasLast) { [weak self] in
            self?.controller.copyLastTranscription()
        }

        menu.addItem(.separator())

        // 3. Recoverable History Submenu
        let allRecs = controller.store.allRecords()
        let failed = controller.store.failedRecords()
        let histTitle = failed.isEmpty
            ? "History (\(allRecs.count))"
            : "History & Recovery (\(failed.count) pending)"
        let histItem = NSMenuItem(title: histTitle, action: nil, keyEquivalent: "")
        let histMenu = NSMenu()

        if !failed.isEmpty {
            _ = addActionItem(to: histMenu, title: "↻ Retry All Pending (\(failed.count))") { [weak self] in
                self?.controller.retryAllFailed()
            }
            histMenu.addItem(.separator())
        }

        if allRecs.isEmpty {
            let empty = NSMenuItem(title: "No recordings yet", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            histMenu.addItem(empty)
        } else {
            let df = DateFormatter()
            df.dateFormat = "HH:mm"
            for rec in allRecs.prefix(20) {
                let badge: String
                switch rec.status {
                case .completed: badge = "✓"
                case .failed, .recorded: badge = "⚠️"
                case .transcribing: badge = "⏳"
                case .empty: badge = "·"
                }
                let timeStr = df.string(from: rec.createdAt)
                let durStr = String(format: "%.1fs", rec.durationSec)
                let preview: String
                if !rec.displayText.isEmpty {
                    let clean = rec.displayText.replacingOccurrences(of: "\n", with: " ")
                    preview = clean.count > 44 ? String(clean.prefix(44)) + "…" : clean
                } else if rec.status == .failed {
                    preview = "Failed — click to retry"
                } else if rec.status == .empty {
                    preview = "(no speech detected)"
                } else {
                    preview = "Audio saved"
                }

                let recItem = NSMenuItem(title: "\(badge) \(timeStr) (\(durStr)) · \(preview)", action: nil, keyEquivalent: "")
                let sub = NSMenu()
                if !rec.displayText.isEmpty {
                    _ = addActionItem(to: sub, title: "Copy Text") {
                        PasteInjector.copyToClipboard(rec.displayText)
                    }
                    _ = addActionItem(to: sub, title: "Paste Now") { [weak self] in
                        PasteInjector.pasteText(rec.displayText, restoreClipboard: self?.controller.settings.restoreClipboardAfterPaste ?? true)
                    }
                }
                _ = addActionItem(to: sub, title: "↻ Retry Transcription") { [weak self] in
                    self?.controller.retryTranscription(recordingId: rec.id, pasteWhenDone: false)
                }
                _ = addActionItem(to: sub, title: "↻ Retry & Paste") { [weak self] in
                    self?.controller.retryTranscription(recordingId: rec.id, pasteWhenDone: true)
                }
                _ = addActionItem(to: sub, title: "▶ Play Audio") { [weak self] in
                    self?.controller.store.playAudio(for: rec)
                }
                _ = addActionItem(to: sub, title: "Reveal WAV in Finder") { [weak self] in
                    self?.controller.store.revealInFinder(rec)
                }
                recItem.submenu = sub
                histMenu.addItem(recItem)
            }
        }

        histMenu.addItem(.separator())
        _ = addActionItem(to: histMenu, title: "Open Recordings Folder…") { [weak self] in
            self?.controller.store.openRecordingsFolder()
        }
        histItem.submenu = histMenu
        menu.addItem(histItem)

        menu.addItem(.separator())

        // 4. Local Whisper Model Selector
        let modelMenuItem = NSMenuItem(title: "Local Model", action: nil, keyEquivalent: "")
        let modelSub = NSMenu()
        let installed = Set(AppSettings.installedModelFilenames())
        let knownNames = Set(AppSettings.knownModels.map { $0.filename })

        for opt in AppSettings.knownModels {
            let isInstalled = installed.contains(opt.filename)
            let isSelected = controller.activeModelFilename == opt.filename
            let label = isInstalled
                ? "\(opt.displayName) — \(opt.subtitle)"
                : "\(opt.displayName) (not downloaded)"
            _ = addActionItem(to: modelSub, title: label, state: isSelected ? .on : .off, enabled: isInstalled) { [weak self] in
                self?.controller.switchLocalModel(opt.filename)
            }
        }

        let extraModels = installed.subtracting(knownNames).sorted()
        if !extraModels.isEmpty {
            modelSub.addItem(.separator())
            for file in extraModels {
                let isSelected = controller.activeModelFilename == file
                _ = addActionItem(to: modelSub, title: file, state: isSelected ? .on : .off) { [weak self] in
                    self?.controller.switchLocalModel(file)
                }
            }
        }

        modelSub.addItem(.separator())
        _ = addActionItem(to: modelSub, title: "Open Models Folder…") { [weak self] in
            self?.controller.openModelsFolder()
        }
        modelMenuItem.submenu = modelSub
        menu.addItem(modelMenuItem)

        // 5. Language
        let langItem = NSMenuItem(title: "Language", action: nil, keyEquivalent: "")
        let langSub = NSMenu()
        for (code, label) in [
            ("auto", "Auto-detect (99 languages)"),
            ("en", "English"),
            ("es", "Spanish (Español)")
        ] {
            _ = addActionItem(to: langSub, title: label, state: controller.settings.language == code ? .on : .off) { [weak self] in
                self?.controller.updateSettings { $0.language = code }
            }
        }
        langItem.submenu = langSub
        menu.addItem(langItem)

        // 6. Cleanup mode
        let cleanItem = NSMenuItem(title: "Formatting", action: nil, keyEquivalent: "")
        let cleanSub = NSMenu()
        _ = addActionItem(to: cleanSub, title: "Smart (punctuation + cleanup + snippets)", state: controller.settings.cleanupMode == "smart" ? .on : .off) { [weak self] in
            self?.controller.updateSettings { $0.cleanupMode = "smart" }
        }
        _ = addActionItem(to: cleanSub, title: "Raw (Whisper output + snippets)", state: controller.settings.cleanupMode == "raw" ? .on : .off) { [weak self] in
            self?.controller.updateSettings { $0.cleanupMode = "raw" }
        }
        cleanSub.addItem(.separator())
        _ = addActionItem(to: cleanSub, title: "Edit Personal Dictionary (dictionary.json)…") { [weak self] in
            self?.controller.openDictionaryInEditor()
        }
        cleanItem.submenu = cleanSub
        menu.addItem(cleanItem)

        // 7. Microphone selector
        let micItem = NSMenuItem(title: "Microphone", action: nil, keyEquivalent: "")
        let micSub = NSMenu()
        let selectedUID = controller.settings.preferredInputDeviceUID
        _ = addActionItem(to: micSub, title: "Automatic (Built-in Microphone)", state: selectedUID == nil ? .on : .off) { [weak self] in
            self?.controller.updateSettings { $0.preferredInputDeviceUID = nil }
        }
        micSub.addItem(.separator())
        for dev in AudioManager.listInputDevices() {
            let suffix = dev.isBuiltIn ? " (Built-in)" : ""
            _ = addActionItem(to: micSub, title: dev.name + suffix, state: selectedUID == dev.uid ? .on : .off) { [weak self] in
                self?.controller.updateSettings { $0.preferredInputDeviceUID = dev.uid }
            }
        }
        micItem.submenu = micSub
        menu.addItem(micItem)

        // 8. Preferences toggles
        let prefsItem = NSMenuItem(title: "Preferences", action: nil, keyEquivalent: "")
        let prefsSub = NSMenu()
        _ = addActionItem(to: prefsSub, title: "Mute System Audio While Recording", state: controller.settings.muteWhileRecording ? .on : .off) { [weak self] in
            self?.controller.updateSettings { $0.muteWhileRecording.toggle() }
        }
        _ = addActionItem(to: prefsSub, title: "Subtle Feedback Sounds", state: controller.settings.enableSounds ? .on : .off) { [weak self] in
            self?.controller.updateSettings { $0.enableSounds.toggle() }
        }
        _ = addActionItem(to: prefsSub, title: "Restore Clipboard After Paste", state: controller.settings.restoreClipboardAfterPaste ? .on : .off) { [weak self] in
            self?.controller.updateSettings { $0.restoreClipboardAfterPaste.toggle() }
        }
        prefsSub.addItem(.separator())
        _ = addActionItem(to: prefsSub, title: "Check Local Engine Status") { [weak self] in
            self?.controller.refreshHealth()
        }
        _ = addActionItem(to: prefsSub, title: "Open Accessibility Settings…") {
            self.openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        }
        _ = addActionItem(to: prefsSub, title: "Open Microphone Settings…") {
            self.openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
        }
        prefsItem.submenu = prefsSub
        menu.addItem(prefsItem)

        // 9. Shortcuts reference
        let keysItem = NSMenuItem(title: "Keyboard Shortcuts", action: nil, keyEquivalent: "")
        let keysSub = NSMenu()
        for line in [
            "Fn (hold) → Push-to-Talk",
            "Fn ×2 (double-tap) → Hands-Free",
            "Fn + Space → Hands-Free (toggle)",
            "⌃1 (hold) → Push-to-Talk (alt)",
            "⌃2 → Hands-Free (alt)",
            "Esc → Cancel recording",
            "⌃⌘V → Re-paste last dictation",
            "⌃⌘C → Copy last dictation"
        ] {
            let row = NSMenuItem(title: line, action: nil, keyEquivalent: "")
            row.isEnabled = false
            keysSub.addItem(row)
        }
        keysItem.submenu = keysSub
        menu.addItem(keysItem)

        menu.addItem(.separator())
        _ = addActionItem(to: menu, title: "Quit RayoFlow", keyEquivalent: "q") {
            NSApp.terminate(nil)
        }
    }

    private func openSystemSettings(_ urlStr: String) {
        if let url = URL(string: urlStr) {
            NSWorkspace.shared.open(url)
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
