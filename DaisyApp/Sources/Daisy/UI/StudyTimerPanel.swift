import AppKit
import Combine
import SwiftUI

/// Independent floating, freely draggable upper-right obsidian-gold Study Timer widget.
/// Stays visible on screen even when the main Daisy voice overlay is dismissed.
@MainActor
final class StudyTimerPanelController {
    private var panel: NSPanel?
    private var hostingView: NSHostingView<StudyTimerView>?
    private var cancellable: AnyCancellable?
    private var hasBeenDragged = false

    func setup(store: DaisyStore) {
        let p = StudyTimerPanel(
            contentRect: NSRect(x: 0, y: 0, width: 244, height: 108),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.isMovableByWindowBackground = true
        p.hidesOnDeactivate = false

        let root = StudyTimerView(store: store, onDragged: { [weak self] in
            self?.hasBeenDragged = true
        })
        let hv = NSHostingView(rootView: root)
        hv.frame = NSRect(origin: .zero, size: p.frame.size)
        p.contentView = hv

        self.panel = p
        self.hostingView = hv

        cancellable = Publishers.CombineLatest(
            store.$activeWorkflowMode,
            store.$workflowNeedsDurationPicker
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] mode, needsPicker in
            self?.syncVisibility(isStudy: mode == "study", needsPicker: needsPicker)
        }
    }

    private func syncVisibility(isStudy: Bool, needsPicker: Bool) {
        guard let panel else { return }
        guard isStudy else {
            if panel.isVisible {
                panel.orderOut(nil)
            }
            hasBeenDragged = false
            return
        }

        let targetSize = needsPicker
            ? NSSize(width: 282, height: 176)
            : NSSize(width: 244, height: 108)

        let wasVisible = panel.isVisible
        if !wasVisible || !hasBeenDragged {
            let screen = NSScreen.main ?? NSScreen.screens.first
            let vf = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            let origin = NSPoint(
                x: vf.maxX - targetSize.width - 20,
                y: vf.maxY - targetSize.height - 16
            )
            panel.setFrame(NSRect(origin: origin, size: targetSize), display: true, animate: wasVisible)
        } else {
            // Keep upper-right anchor consistent when transitioning Picker -> Countdown
            let current = panel.frame
            let origin = NSPoint(
                x: current.maxX - targetSize.width,
                y: current.maxY - targetSize.height
            )
            panel.setFrame(NSRect(origin: origin, size: targetSize), display: true, animate: true)
        }

        hostingView?.frame = NSRect(origin: .zero, size: targetSize)
        if !wasVisible {
            panel.orderFrontRegardless()
        }
    }
}

private final class StudyTimerPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class StudyTimerUIState: ObservableObject {
    @Published var isHovering: Bool = false
    @Published var customMinutes: String = "30"
}

private struct StudyTimerView: View {
    @ObservedObject var store: DaisyStore
    @ObservedObject private var uiState = StudyTimerUIState()
    let onDragged: () -> Void

    private let presets: [(label: String, mins: Int)] = [
        ("25m", 25),
        ("45m", 45),
        ("1h", 60),
        ("1.5h", 90),
        ("2h", 120),
    ]

    var body: some View {
        Group {
            if store.workflowNeedsDurationPicker {
                pickerCard
            } else {
                countdownCard
            }
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 4)
                .onChanged { _ in onDragged() }
        )
    }

    // MARK: - Countdown Card
    private var countdownCard: some View {
        ZStack(alignment: .topTrailing) {
            HStack(spacing: 14) {
                // Animated Molten Gold Arc Ring
                ZStack {
                    Circle()
                        .stroke(Color.white.opacity(0.08), lineWidth: 2.6)

                    Circle()
                        .trim(from: 0, to: store.workflowProgress)
                        .stroke(
                            AngularGradient(
                                colors: [
                                    DaisyTheme.emberOrange.opacity(0.75),
                                    DaisyTheme.moltenGold,
                                    DaisyTheme.warmWhite.opacity(0.95)
                                ],
                                center: .center
                            ),
                            style: StrokeStyle(lineWidth: 2.8, lineCap: .round)
                        )
                        .rotationEffect(.degrees(-90))
                        .shadow(color: DaisyTheme.moltenGold.opacity(0.42), radius: 5)
                        .animation(.easeInOut(duration: 0.45), value: store.workflowProgress)

                    Image(systemName: store.workflowPaused ? "pause.fill" : "sparkles")
                        .font(.system(size: 13, weight: .light))
                        .foregroundStyle(DaisyTheme.moltenGold.opacity(0.92))
                }
                .frame(width: 54, height: 54)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(store.workflowPaused ? Color.orange : DaisyTheme.moltenGold)
                            .frame(width: 5, height: 5)
                        Text(store.workflowPaused ? "PAUSED" : "STUDY FOCUS")
                            .font(DaisyTheme.mono(9, weight: .bold))
                            .tracking(1.6)
                            .foregroundStyle(DaisyTheme.moltenGold.opacity(0.9))
                    }

                    Text(store.formattedWorkflowTimer)
                        .font(.system(size: 27, weight: .light, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(DaisyTheme.warmWhite)

                    Text("Chrome • Music & Gemini")
                        .font(DaisyTheme.ui(9.5, weight: .medium))
                        .foregroundStyle(DaisyTheme.warmMuted.opacity(0.72))
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)

            // Minimal hover-only controls
            if uiState.isHovering {
                HStack(spacing: 6) {
                    miniControlButton(
                        icon: store.workflowPaused ? "play.fill" : "pause.fill",
                        help: store.workflowPaused ? "Resume" : "Pause"
                    ) {
                        store.onWorkflowTogglePause?()
                    }

                    miniControlButton(icon: "arrow.counterclockwise", help: "Change / Reset Duration") {
                        store.applyWorkflowUpdate(
                            active: true,
                            mode: "study",
                            remainingSeconds: 0,
                            totalSeconds: 0,
                            needsDurationPicker: true,
                            paused: false
                        )
                    }

                    miniControlButton(icon: "xmark", help: "End Study Mode") {
                        store.onWorkflowEnd?()
                    }
                }
                .padding(8)
                .transition(.opacity.animation(.easeOut(duration: 0.16)))
            }
        }
        .frame(width: 244, height: 108)
        .background(cardSurface(cornerRadius: 20))
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.18)) {
                uiState.isHovering = hovering
            }
        }
    }

    // MARK: - Quick Duration Picker Card
    private var pickerCard: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                HStack(spacing: 6) {
                    Circle()
                        .fill(DaisyTheme.moltenGold)
                        .frame(width: 6, height: 6)
                        .shadow(color: DaisyTheme.moltenGold.opacity(0.6), radius: 4)
                    Text("STUDY FOCUS")
                        .font(DaisyTheme.mono(9.5, weight: .bold))
                        .tracking(1.6)
                        .foregroundStyle(DaisyTheme.moltenGold)
                }

                Spacer()

                Text("Chrome Ready")
                    .font(DaisyTheme.ui(9.5, weight: .medium))
                    .foregroundStyle(DaisyTheme.warmMuted.opacity(0.75))

                miniControlButton(icon: "xmark", help: "Close Study Widget") {
                    store.onWorkflowEnd?()
                }
            }

            // 1-click preset duration pills
            HStack(spacing: 6) {
                ForEach(presets, id: \.mins) { item in
                    Button(action: {
                        store.onWorkflowSetDuration?(item.mins)
                    }) {
                        Text(item.label)
                            .font(DaisyTheme.mono(11, weight: .semibold))
                            .foregroundStyle(DaisyTheme.warmWhite)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                            .background(
                                Color.white.opacity(0.06),
                                in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                            )
                            .overlay {
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .strokeBorder(DaisyTheme.moltenGold.opacity(0.28), lineWidth: 0.8)
                            }
                    }
                    .buttonStyle(.plain)
                }
            }

            // Custom minutes + Start
            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    TextField("30", text: $uiState.customMinutes)
                        .textFieldStyle(.plain)
                        .font(DaisyTheme.mono(12, weight: .medium))
                        .foregroundStyle(DaisyTheme.warmWhite)
                        .frame(width: 38)
                        .multilineTextAlignment(.center)
                    Text("min")
                        .font(DaisyTheme.ui(10.5))
                        .foregroundStyle(DaisyTheme.warmMuted)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.8)
                }

                Spacer()

                Button(action: {
                    let parsed = Int(uiState.customMinutes.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 30
                    store.onWorkflowSetDuration?(max(1, min(360, parsed)))
                }) {
                    Text("Start Focus")
                        .font(DaisyTheme.ui(11.5, weight: .semibold))
                        .foregroundStyle(DaisyTheme.obsidianBase)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(DaisyTheme.goldGradient, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(14)
        .frame(width: 282, height: 176)
        .background(cardSurface(cornerRadius: 20))
    }

    private func cardSurface(cornerRadius: CGFloat) -> some View {
        ZStack {
            ObsidianVibrancyView(material: .hudWindow, cornerRadius: cornerRadius)
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(Color(red: 0.035, green: 0.038, blue: 0.052).opacity(0.84))
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            DaisyTheme.moltenGold.opacity(0.46),
                            Color.white.opacity(0.08),
                            DaisyTheme.solarAmber.opacity(0.26)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1.0
                )
        }
    }

    private func miniControlButton(icon: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(DaisyTheme.warmWhite.opacity(0.88))
                .frame(width: 22, height: 22)
                .background(Color.black.opacity(0.52), in: Circle())
                .overlay {
                    Circle().strokeBorder(DaisyTheme.moltenGold.opacity(0.28), lineWidth: 0.8)
                }
        }
        .buttonStyle(.plain)
        .help(help)
    }
}
