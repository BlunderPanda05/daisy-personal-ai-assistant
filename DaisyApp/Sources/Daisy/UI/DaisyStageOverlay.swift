import AppKit
import Combine
import SwiftUI

@MainActor
final class StageVisibilityState: ObservableObject {
    @Published var isRevealed: Bool = false
}

/// Manages Daisy's active overlay using strictly independent layers so:
/// 1. The full-screen mist + edge-glow panel is ALWAYS 100% click-through.
/// 2. The Daisy Flower is strictly locked to exact screen center across all 4 states (zero jumping).
/// 3. The optional status pill renders in its own independent panel below center so it never shifts the flower.
@MainActor
final class DaisyStageOverlayController {
    private var backdropPanel: NSPanel?
    private var flowerPanel: NSPanel?
    private var pillPanel: NSPanel?
    private var confirmPanel: NSPanel?

    private let visibility = StageVisibilityState()
    private var phaseCancellable: AnyCancellable?
    private var pillCancellable: AnyCancellable?
    private var defaultsCancellable: AnyCancellable?
    private var lastCornerMode: Bool = false
    private var lastFlowerSize: Double = 180.0
    private var escMonitor: Any?
    private var hideWorkItem: DispatchWorkItem?
    private var hasCustomDraggedPosition = false

    func setup(store: DaisyStore) {
        let screenFrame = (NSScreen.main ?? NSScreen.screens.first)?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        // 1. 100% Click-Through Full-Screen Subtle Mist + Prominent Harmonized Edge Glow
        let bgPanel = ClickThroughPanel(
            contentRect: screenFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        bgPanel.level = .floating
        bgPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        bgPanel.isOpaque = false
        bgPanel.backgroundColor = .clear
        bgPanel.hasShadow = false
        bgPanel.hidesOnDeactivate = false
        bgPanel.ignoresMouseEvents = true

        let bgHosting = NSHostingView(rootView: BackdropAndEdgeView(store: store, visibility: visibility))
        bgHosting.frame = NSRect(origin: .zero, size: screenFrame.size)
        bgHosting.autoresizingMask = [.width, .height]
        bgHosting.wantsLayer = true
        bgHosting.layer?.backgroundColor = NSColor.clear.cgColor
        bgPanel.contentView = bgHosting
        bgPanel.orderOut(nil)
        self.backdropPanel = bgPanel

        // 2. Center-Locked Draggable Flower Panel (contains ONLY the flower — zero layout shifts!)
        let fPanel = DraggableHUDPanel(
            contentRect: NSRect(x: 0, y: 0, width: 224, height: 224),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        fPanel.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue)
        fPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        fPanel.isOpaque = false
        fPanel.backgroundColor = .clear
        fPanel.hasShadow = false
        fPanel.hidesOnDeactivate = false
        fPanel.isMovableByWindowBackground = true

        let fHosting = NSHostingView(rootView: FlowerCenterpieceView(store: store, visibility: visibility))
        fHosting.frame = NSRect(origin: .zero, size: NSSize(width: 224, height: 224))
        fHosting.autoresizingMask = [.width, .height]
        fHosting.wantsLayer = true
        fHosting.layer?.backgroundColor = NSColor.clear.cgColor
        fPanel.contentView = fHosting
        fPanel.orderOut(nil)
        self.flowerPanel = fPanel

        // 3. Independent Status Pill Panel (positioned cleanly below flower; never pushes flower!)
        let pPanel = ClickThroughPanel(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 52),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        pPanel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 2)
        pPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        pPanel.isOpaque = false
        pPanel.backgroundColor = .clear
        pPanel.hasShadow = false
        pPanel.hidesOnDeactivate = false
        pPanel.ignoresMouseEvents = false

        let pHosting = NSHostingView(rootView: StatusPillOverlayView(store: store, visibility: visibility))
        pHosting.wantsLayer = true
        pHosting.layer?.backgroundColor = NSColor.clear.cgColor
        pPanel.contentView = pHosting
        pPanel.orderOut(nil)
        self.pillPanel = pPanel

        // 4. Dedicated Confirmation Gate Panel (shown ONLY during .confirming)
        let cPanel = InteractiveGatePanel(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 320),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        cPanel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 3)
        cPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        cPanel.isOpaque = false
        cPanel.backgroundColor = .clear
        cPanel.hasShadow = false
        cPanel.hidesOnDeactivate = false

        let cHosting = NSHostingView(rootView: ConfirmationOverlayView(store: store))
        cHosting.wantsLayer = true
        cHosting.layer?.backgroundColor = NSColor.clear.cgColor
        cPanel.contentView = cHosting
        cPanel.orderOut(nil)
        self.confirmPanel = cPanel

        lastCornerMode = store.compactCornerMode
        lastFlowerSize = store.flowerSize
        positionFlowerPanel(store: store, force: true)
        positionPillPanel(store: store)

        phaseCancellable = store.$phase
            .receive(on: RunLoop.main)
            .sink { [weak self] newPhase in
                self?.handlePhaseChange(newPhase, store: store)
            }

        pillCancellable = store.$activeTaskPill
            .receive(on: RunLoop.main)
            .sink { [weak self] pillText in
                guard let self else { return }
                if store.phase != .idle && !(pillText ?? "").isEmpty {
                    self.positionPillPanel(store: store)
                    self.pillPanel?.orderFrontRegardless()
                } else {
                    self.pillPanel?.orderOut(nil)
                }
            }

        defaultsCancellable = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                if self.lastCornerMode != store.compactCornerMode {
                    self.lastCornerMode = store.compactCornerMode
                    self.hasCustomDraggedPosition = false
                    self.positionFlowerPanel(store: store, force: true)
                    self.positionPillPanel(store: store)
                } else if self.lastFlowerSize != store.flowerSize {
                    self.lastFlowerSize = store.flowerSize
                    self.positionFlowerPanel(store: store, force: false)
                    self.positionPillPanel(store: store)
                }
            }

        NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification,
            object: fPanel,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                if self?.visibility.isRevealed == true {
                    self?.hasCustomDraggedPosition = true
                    self?.positionPillPanel(store: DaisyStore.shared)
                }
            }
        }
    }

    func resetPosition(store: DaisyStore) {
        hasCustomDraggedPosition = false
        positionFlowerPanel(store: store, force: true)
        positionPillPanel(store: store)
    }

    func updateFrameForActiveScreen() {
        let activeScreen = NSScreen.main ?? NSScreen.screens.first
        if let backdropPanel, let screen = activeScreen {
            backdropPanel.setFrame(screen.frame, display: true)
            backdropPanel.contentView?.frame = NSRect(origin: .zero, size: screen.frame.size)
        }
        if !hasCustomDraggedPosition {
            positionFlowerPanel(store: DaisyStore.shared, force: true)
        }
        positionPillPanel(store: DaisyStore.shared)
    }

    func setHiddenForScreenCapture(_ hidden: Bool) {
        let alpha: CGFloat = hidden ? 0.0 : 1.0
        backdropPanel?.alphaValue = alpha
        flowerPanel?.alphaValue = alpha
        pillPanel?.alphaValue = alpha
        confirmPanel?.alphaValue = alpha
    }

    private func positionFlowerPanel(store: DaisyStore, force: Bool) {
        guard let flowerPanel, let screen = (NSScreen.main ?? NSScreen.screens.first)?.frame else { return }
        if hasCustomDraggedPosition && !force { return }

        let effectiveDiameter = store.compactCornerMode ? 114.0 : store.flowerSize
        let panelSide = max(160.0, effectiveDiameter + 44.0)

        let originX: CGFloat
        let originY: CGFloat
        if store.compactCornerMode {
            let vis = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? screen
            originX = vis.maxX - panelSide - 24.0
            originY = vis.minY + 34.0
        } else {
            // Exact geometric screen center (horizontal & vertical)
            originX = screen.midX - panelSide / 2.0
            originY = screen.midY - panelSide / 2.0
        }
        flowerPanel.setFrame(NSRect(x: originX, y: originY, width: panelSide, height: panelSide), display: true)
        flowerPanel.contentView?.frame = NSRect(origin: .zero, size: NSSize(width: panelSide, height: panelSide))
    }

    private func positionPillPanel(store: DaisyStore) {
        guard let pillPanel, let flowerPanel else { return }
        let w: CGFloat = 380
        let h: CGFloat = 46
        let fFrame = flowerPanel.frame
        let x = fFrame.midX - w / 2.0
        let y = fFrame.minY - h - 6.0
        pillPanel.setFrame(NSRect(x: x, y: max(16.0, y), width: w, height: h), display: true)
    }

    private func positionConfirmPanel() {
        guard let confirmPanel, let screen = NSScreen.main?.visibleFrame else { return }
        let w: CGFloat = 480
        let h: CGFloat = 310
        confirmPanel.setFrame(
            NSRect(x: screen.midX - w / 2.0, y: screen.minY + 46.0, width: w, height: h),
            display: true
        )
    }

    private func handlePhaseChange(_ phase: AssistantPhase, store: DaisyStore) {
        hideWorkItem?.cancel()

        if phase != .idle {
            updateFrameForActiveScreen()
            visibility.isRevealed = true
            backdropPanel?.alphaValue = 1.0
            flowerPanel?.alphaValue = 1.0
            pillPanel?.alphaValue = 1.0
            backdropPanel?.orderFrontRegardless()
            flowerPanel?.orderFrontRegardless()
            backdropPanel?.contentView?.needsLayout = true
            backdropPanel?.contentView?.layoutSubtreeIfNeeded()
            flowerPanel?.contentView?.needsLayout = true
            flowerPanel?.contentView?.layoutSubtreeIfNeeded()

            if !(store.activeTaskPill ?? "").isEmpty {
                positionPillPanel(store: store)
                pillPanel?.orderFrontRegardless()
            } else {
                pillPanel?.orderOut(nil)
            }

            if phase == .confirming {
                positionConfirmPanel()
                confirmPanel?.orderFrontRegardless()
            } else {
                confirmPanel?.orderOut(nil)
            }

            installEscMonitor(store: store)
            GlobalHotkeyManager.appendHotkeyLog(
                "Stage shown [phase=\(phase.rawValue)] flowerVisible=\(flowerPanel?.isVisible ?? false) frame=\(NSStringFromRect(flowerPanel?.frame ?? .zero))"
            )
        } else {
            removeEscMonitor()
            visibility.isRevealed = false
            pillPanel?.orderOut(nil)
            confirmPanel?.orderOut(nil)
            let work = DispatchWorkItem { [weak self] in
                self?.backdropPanel?.orderOut(nil)
                self?.flowerPanel?.orderOut(nil)
            }
            hideWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
            GlobalHotkeyManager.appendHotkeyLog("Stage dismissed [phase=idle]")
        }
    }

    private func installEscMonitor(store: DaisyStore) {
        removeEscMonitor()
        escMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 {
                Task { @MainActor in
                    guard !store.isSettingsOpen && store.phase != .idle else { return }
                    if store.phase == .speaking {
                        store.triggerBargeInInterrupt()
                    } else {
                        store.dismissDaisy()
                    }
                }
            }
        }
    }

    private func removeEscMonitor() {
        if let escMonitor {
            NSEvent.removeMonitor(escMonitor)
            self.escMonitor = nil
        }
    }
}

private final class ClickThroughPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class DraggableHUDPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class InteractiveGatePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private struct BackdropAndEdgeView: View {
    @ObservedObject var store: DaisyStore
    @ObservedObject var visibility: StageVisibilityState

    private var isActive: Bool { store.phase != .idle && visibility.isRevealed }

    var body: some View {
        ZStack {
            if store.mistOpacity > 0.01 {
                ObsidianVibrancyView(material: .hudWindow, blendingMode: .behindWindow, cornerRadius: 0)
                    .opacity(isActive ? min(0.55, store.mistOpacity * 1.15) : 0.0)

                RadialGradient(
                    colors: [
                        Color(red: 4.0 / 255.0, green: 5.0 / 255.0, blue: 10.0 / 255.0).opacity(store.mistOpacity * 0.72),
                        Color(red: 5.0 / 255.0, green: 6.0 / 255.0, blue: 11.0 / 255.0).opacity(min(0.75, store.mistOpacity + 0.08))
                    ],
                    center: .center,
                    startRadius: 120,
                    endRadius: 960
                )
                .opacity(isActive ? 1.0 : 0.0)
            }

            EdgeGlowMetalView(
                phase: store.phase,
                audioLevel: store.audioLevel,
                intensity: store.edgeGlowIntensity
            )
            .ignoresSafeArea()
            .opacity(isActive ? 1.0 : 0.0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .animation(.easeInOut(duration: 0.32), value: isActive)
    }
}

private struct FlowerCenterpieceView: View {
    @ObservedObject var store: DaisyStore
    @ObservedObject var visibility: StageVisibilityState

    private var isActive: Bool { store.phase != .idle && visibility.isRevealed }

    private var effectiveSize: CGFloat {
        store.compactCornerMode ? 114.0 : CGFloat(store.flowerSize)
    }

    var body: some View {
        ZStack {
            DaisyFlowerMetalView(
                phase: store.phase,
                audioLevel: store.audioLevel,
                logoOpacity: store.logoOpacity,
                isActive: isActive
            )
            .frame(width: effectiveSize, height: effectiveSize)
            .scaleEffect(isActive ? 1.0 : 0.86)
            .opacity(isActive ? 1.0 : 0.0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .animation(.easeInOut(duration: 0.30), value: isActive)
    }
}

private struct StatusPillOverlayView: View {
    @ObservedObject var store: DaisyStore
    @ObservedObject var visibility: StageVisibilityState

    private var isActive: Bool { store.phase != .idle && visibility.isRevealed }

    private var accentColor: Color {
        switch store.phase {
        case .standby, .idle:
            return Color(red: 238.0 / 255.0, green: 242.0 / 255.0, blue: 247.0 / 255.0)
        case .listening:
            return Color(red: 76.0 / 255.0, green: 148.0 / 255.0, blue: 255.0 / 255.0)
        case .thinking, .confirming:
            return Color(red: 244.0 / 255.0, green: 162.0 / 255.0, blue: 184.0 / 255.0)
        case .speaking:
            return DaisyTheme.moltenGold
        }
    }

    var body: some View {
        if isActive, let pill = store.activeTaskPill, !pill.isEmpty {
            HStack {
                Spacer()
                MinimalTaskPill(
                    text: pill,
                    accentColor: accentColor,
                    onDismiss: { store.dismissDaisy() }
                )
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .transition(.opacity)
        }
    }
}

private struct ConfirmationOverlayView: View {
    @ObservedObject var store: DaisyStore

    var body: some View {
        if store.phase == .confirming, let confirmation = store.pendingConfirmation {
            StageConfirmationCard(
                confirmation: confirmation,
                onConfirm: { store.confirmPendingAction() },
                onCancel: { store.cancelPendingConfirmation() }
            )
            .padding(8)
        }
    }
}

private struct MinimalTaskPill: View {
    let text: String
    let accentColor: Color
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(accentColor)
                .frame(width: 6, height: 6)
                .shadow(color: accentColor.opacity(0.85), radius: 5)

            Text(text)
                .font(DaisyTheme.ui(11.5, weight: .medium))
                .foregroundStyle(DaisyTheme.warmWhite)
                .lineLimit(1)

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(DaisyTheme.warmMuted)
                    .frame(width: 16, height: 16)
                    .background(Color.white.opacity(0.08), in: Circle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .obsidianGlass(cornerRadius: 999, borderOpacity: 0.30)
    }
}

private struct StageConfirmationCard: View {
    let confirmation: PendingConfirmation
    let onConfirm: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "shield.lefthalf.filled")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(DaisyTheme.moltenGold)
                Text("CONFIRMATION REQUIRED")
                    .font(DaisyTheme.mono(10.5, weight: .bold))
                    .tracking(1.5)
                    .foregroundStyle(DaisyTheme.moltenGold)
            }

            Text(confirmation.title)
                .font(DaisyTheme.ui(15, weight: .semibold))
                .foregroundStyle(DaisyTheme.warmWhite)

            Text(confirmation.actionSummary)
                .font(DaisyTheme.ui(12.5))
                .foregroundStyle(DaisyTheme.warmMuted)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 4) {
                ForEach(confirmation.affectedTargets, id: \.self) { item in
                    Text("• \(item)")
                        .font(DaisyTheme.mono(11, weight: .regular))
                        .foregroundStyle(DaisyTheme.warmWhite.opacity(0.88))
                        .lineLimit(1)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.black.opacity(0.38), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            Text(confirmation.riskNote)
                .font(DaisyTheme.ui(11))
                .foregroundStyle(DaisyTheme.moltenGold.opacity(0.85))

            HStack(spacing: 10) {
                Button(action: onCancel) {
                    Text("Cancel")
                        .font(DaisyTheme.ui(12.5, weight: .medium))
                        .foregroundStyle(DaisyTheme.warmWhite)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)

                Button(action: onConfirm) {
                    Text("Confirm Action")
                        .font(DaisyTheme.ui(12.5, weight: .semibold))
                        .foregroundStyle(DaisyTheme.obsidianBase)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(DaisyTheme.goldGradient, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(16)
        .frame(maxWidth: 460, alignment: .leading)
        .obsidianGlass(cornerRadius: 20, borderOpacity: 0.58)
    }
}
