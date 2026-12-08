import Foundation
import AppKit
import SwiftUI

final class PillViewModel: ObservableObject {
    @Published var state: PillUIState = .hidden
    @Published var barHeights: [CGFloat] = Array(repeating: 2.6, count: 10)
    @Published var pulsePhase: Double = 0
    @Published var isReceivingVoice: Bool = false

    private var smoothedLevel: Float = 0
    private var animationTimer: Timer?

    // Symmetric center-weighted profile for the 10 compact bars
    private let weights: [CGFloat] = [0.46, 0.66, 0.82, 0.95, 1.0, 1.0, 0.95, 0.82, 0.66, 0.46]

    func pushAudioLevel(_ raw: Float) {
        if raw > smoothedLevel {
            smoothedLevel = smoothedLevel * 0.25 + raw * 0.75
        } else {
            smoothedLevel = smoothedLevel * 0.72 + raw * 0.28
        }
        isReceivingVoice = smoothedLevel > 0.08
    }

    func setState(_ newState: PillUIState) {
        self.state = newState
        switch newState {
        case .recording:
            smoothedLevel = 0
            isReceivingVoice = false
            startTimer(mode: .recording)
        case .transcribing:
            startTimer(mode: .transcribing)
        case .hidden, .toast:
            stopTimer()
        }
    }

    private enum AnimMode { case recording, transcribing }

    private func startTimer(mode: AnimMode) {
        animationTimer?.invalidate()
        animationTimer = Timer.scheduledTimer(withTimeInterval: 0.04, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.pulsePhase += (mode == .transcribing ? 0.34 : 0.22)
            var next: [CGFloat] = []
            next.reserveCapacity(10)

            switch mode {
            case .recording:
                let lvl = CGFloat(self.smoothedLevel)
                for i in 0..<10 {
                    let idleBreath = 2.6 + 1.1 * CGFloat((sin(self.pulsePhase * 0.85 + Double(i) * 0.65) + 1.0) * 0.5)
                    let voiceWave = 0.70 + 0.30 * CGFloat(sin(self.pulsePhase * 2.2 + Double(i) * 0.92))
                    let activeHeight = 3.2 + lvl * self.weights[i] * voiceWave * 12.2
                    let h = max(idleBreath, activeHeight)
                    next.append(min(15.0, max(2.4, h)))
                }
                self.smoothedLevel *= 0.90

            case .transcribing:
                for i in 0..<10 {
                    let s = (sin(self.pulsePhase - Double(i) * 0.55) + 1.0) * 0.5
                    next.append(2.5 + CGFloat(s) * 7.5)
                }
            }
            self.barHeights = next
        }
    }

    private func stopTimer() {
        animationTimer?.invalidate()
        animationTimer = nil
    }
}

struct PillContentView: View {
    @ObservedObject var model: PillViewModel
    let onCancel: () -> Void
    let onConfirm: () -> Void
    let onRetry: (UUID) -> Void

    @State private var hoverCancel = false
    @State private var hoverConfirm = false

    var body: some View {
        Group {
            switch model.state {
            case .hidden:
                EmptyView()

            case .recording:
                HStack(spacing: 8) {
                    Button(action: onCancel) {
                        ZStack {
                            Circle()
                                .fill(hoverCancel ? Color(white: 0.34) : Color(red: 0.25, green: 0.24, blue: 0.23))
                                .frame(width: 20, height: 20)
                            Image(systemName: "xmark")
                                .font(.system(size: 8.5, weight: .bold))
                                .foregroundColor(.white.opacity(0.92))
                        }
                    }
                    .buttonStyle(.plain)
                    .onHover { hoverCancel = $0 }
                    .help("Cancel (Esc)")

                    HStack(spacing: 2.5) {
                        ForEach(0..<10, id: \.self) { idx in
                            Capsule()
                                .fill(Color.white.opacity(model.barHeights[idx] > 4.2 ? 0.95 : 0.62))
                                .frame(width: 2.0, height: model.barHeights[idx])
                        }
                    }
                    .frame(width: 44, height: 16)

                    Button(action: onConfirm) {
                        ZStack {
                            Circle()
                                .fill(hoverConfirm ? Color.white : Color(white: 0.93))
                                .frame(width: 20, height: 20)
                            Image(systemName: "checkmark")
                                .font(.system(size: 9.0, weight: .bold))
                                .foregroundColor(Color(white: 0.08))
                        }
                    }
                    .buttonStyle(.plain)
                    .onHover { hoverConfirm = $0 }
                    .help("Transcribe & paste (Fn+Space)")
                }
                .padding(.horizontal, 5)
                .frame(height: 30)
                .background(
                    Capsule()
                        .fill(Color(red: 0.04, green: 0.04, blue: 0.045).opacity(0.96))
                )
                .overlay(
                    Capsule()
                        .strokeBorder(
                            Color.white.opacity(model.isReceivingVoice ? 0.24 : 0.14),
                            lineWidth: 0.8
                        )
                )
                .shadow(color: Color.black.opacity(0.40), radius: 10, x: 0, y: 4)

            case .transcribing:
                HStack(spacing: 2.5) {
                    ForEach(0..<10, id: \.self) { idx in
                        Capsule()
                            .fill(Color.white.opacity(0.84))
                            .frame(width: 2.0, height: model.barHeights[idx])
                    }
                }
                .frame(width: 44, height: 14)
                .padding(.horizontal, 14)
                .frame(height: 28)
                .background(
                    Capsule()
                        .fill(Color(red: 0.04, green: 0.04, blue: 0.045).opacity(0.96))
                )
                .overlay(
                    Capsule()
                        .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.8)
                )
                .shadow(color: Color.black.opacity(0.38), radius: 8, x: 0, y: 3)

            case .toast(let message, let isError, let recordingId):
                HStack(spacing: 7) {
                    Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(isError ? Color(red: 1.0, green: 0.72, blue: 0.25) : Color(red: 0.35, green: 0.88, blue: 0.52))

                    Text(message)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.white.opacity(0.94))
                        .lineLimit(1)

                    if isError, let recId = recordingId {
                        Button("Retry") {
                            onRetry(recId)
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(.black)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color.white.opacity(0.94)))
                    }
                }
                .padding(.horizontal, 11)
                .frame(height: 30)
                .background(
                    Capsule()
                        .fill(Color(red: 0.04, green: 0.04, blue: 0.045).opacity(0.96))
                )
                .overlay(
                    Capsule()
                        .strokeBorder(isError ? Color.orange.opacity(0.45) : Color.white.opacity(0.16), lineWidth: 0.8)
                )
                .shadow(color: Color.black.opacity(0.40), radius: 10, x: 0, y: 4)
            }
        }
        .padding(10)
    }
}

final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class NonActivatingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class FloatingPillController {
    let viewModel = PillViewModel()
    private var panel: NonActivatingPanel?
    private var hostingView: FirstMouseHostingView<PillContentView>?
    private var hideToastWorkItem: DispatchWorkItem?
    private var monitorFollowTimer: Timer?
    private var lastScreenID: CGDirectDisplayID?

    var onCancel: (() -> Void)?
    var onConfirm: (() -> Void)?
    var onRetry: ((UUID) -> Void)?

    private func ensurePanel() {
        guard panel == nil else { return }

        let content = PillContentView(
            model: viewModel,
            onCancel: { [weak self] in self?.onCancel?() },
            onConfirm: { [weak self] in self?.onConfirm?() },
            onRetry: { [weak self] id in self?.onRetry?(id) }
        )
        let hosting = FirstMouseHostingView(rootView: content)
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor

        let p = NonActivatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: 140, height: 52),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isFloatingPanel = true
        p.level = .statusBar
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = false
        p.hidesOnDeactivate = false
        p.ignoresMouseEvents = false
        p.contentView = hosting

        self.hostingView = hosting
        self.panel = p
    }

    func show(state: PillUIState, autoHideAfter: TimeInterval? = nil) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.hideToastWorkItem?.cancel()
            self.hideToastWorkItem = nil

            if state == .hidden {
                self.stopMonitorFollow()
                self.viewModel.setState(.hidden)
                self.panel?.orderOut(nil)
                return
            }

            self.ensurePanel()
            self.viewModel.setState(state)
            self.positionOnCurrentCursorScreen(animated: false)
            self.panel?.orderFrontRegardless()
            self.startMonitorFollow()

            if let delay = autoHideAfter {
                let work = DispatchWorkItem { [weak self] in
                    self?.show(state: .hidden)
                }
                self.hideToastWorkItem = work
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            }
        }
    }

    func updateAudioLevel(_ level: Float) {
        viewModel.pushAudioLevel(level)
    }

    // Smoothly follows the cursor across multiple displays
    private func startMonitorFollow() {
        guard monitorFollowTimer == nil else { return }
        monitorFollowTimer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: true) { [weak self] _ in
            guard let self, let panel = self.panel, panel.isVisible else { return }
            let screen = self.screenUnderCursor()
            let sid = Self.displayID(for: screen)
            if sid != self.lastScreenID {
                self.positionOnCurrentCursorScreen(animated: true)
            }
        }
    }

    private func stopMonitorFollow() {
        monitorFollowTimer?.invalidate()
        monitorFollowTimer = nil
        lastScreenID = nil
    }

    private func screenUnderCursor() -> NSScreen? {
        let mouseLoc = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { NSMouseInRect(mouseLoc, $0.frame, false) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
    }

    private static func displayID(for screen: NSScreen?) -> CGDirectDisplayID? {
        guard let screen,
              let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return nil
        }
        return CGDirectDisplayID(num.uint32Value)
    }

    private func positionOnCurrentCursorScreen(animated: Bool) {
        guard let panel, let hostingView else { return }
        hostingView.layoutSubtreeIfNeeded()
        let fit = hostingView.fittingSize
        let width = max(110, fit.width)
        let height = max(48, fit.height)

        let screen = screenUnderCursor()
        lastScreenID = Self.displayID(for: screen)
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let x = visible.midX - width / 2.0
        let y = visible.minY + 8.0
        let targetFrame = NSRect(x: round(x), y: round(y), width: ceil(width), height: ceil(height))

        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.16
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().setFrame(targetFrame, display: true)
            }
        } else {
            panel.setFrame(targetFrame, display: true)
        }
    }
}
