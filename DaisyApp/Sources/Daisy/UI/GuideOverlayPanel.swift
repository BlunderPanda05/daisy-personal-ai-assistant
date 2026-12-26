import AppKit
import SwiftUI

@MainActor
final class GuideOverlayModel: ObservableObject {
    @Published var isVisible: Bool = false
    @Published var label: String = ""
    @Published var boxSize: CGSize = CGSize(width: 64, height: 64)
}

/// Subtle click-through VORMIR molten-gold Guide Mode indicator highlighting where to click/act.
/// Completely independent of Daisy's centerpiece Metal flower and floating Study Timer.
@MainActor
final class GuideOverlayPanelController {
    private var panel: NSPanel?
    private let model = GuideOverlayModel()
    private var autoHideTask: Task<Void, Never>?

    func setup() {
        let p = GuideClickThroughPanel(
            contentRect: NSRect(x: 0, y: 0, width: 160, height: 120),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 2)
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false

        let hv = NSHostingView(rootView: GuideHighlightView(model: model))
        hv.autoresizingMask = [.width, .height]
        hv.wantsLayer = true
        hv.layer?.backgroundColor = NSColor.clear.cgColor
        p.contentView = hv
        p.orderOut(nil)
        self.panel = p
    }

    /// Quartz global rect (top-left origin) -> AppKit screen rect (bottom-left origin).
    func showHighlight(quartzRect: CGRect, label: String, duration: TimeInterval = 4.5) {
        if panel == nil { setup() }
        guard let panel else { return }

        let primaryMaxY = NSScreen.screens.first?.frame.maxY ?? 900.0
        let pad: CGFloat = 28.0
        let boxW = max(36.0, quartzRect.width)
        let boxH = max(36.0, quartzRect.height)

        let winW = max(180.0, boxW + pad * 2)
        let winH = boxH + pad * 2 + 34.0

        let cocoaYBottom = primaryMaxY - quartzRect.maxY
        let originX = quartzRect.midX - winW / 2.0
        let originY = cocoaYBottom - pad

        model.boxSize = CGSize(width: boxW, height: boxH)
        model.label = label
        model.isVisible = true

        panel.setFrame(NSRect(x: originX, y: originY, width: winW, height: winH), display: true)
        panel.orderFrontRegardless()

        autoHideTask?.cancel()
        autoHideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(duration))
            self?.clear()
        }
    }

    func clear() {
        autoHideTask?.cancel()
        autoHideTask = nil
        model.isVisible = false
        panel?.orderOut(nil)
    }
}

private final class GuideClickThroughPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private struct GuideHighlightView: View {
    @ObservedObject var model: GuideOverlayModel

    var body: some View {
        VStack(spacing: 6) {
            if !model.label.isEmpty {
                HStack(spacing: 5) {
                    Image(systemName: "arrowtriangle.down.fill")
                        .font(.system(size: 8))
                        .foregroundStyle(DaisyTheme.moltenGold)
                    Text(model.label)
                        .font(DaisyTheme.ui(11, weight: .semibold))
                        .foregroundStyle(DaisyTheme.warmWhite)
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(DaisyTheme.obsidianDeep, in: Capsule())
                .overlay {
                    Capsule().strokeBorder(DaisyTheme.moltenGold.opacity(0.65), lineWidth: 1)
                }
            }

            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [DaisyTheme.moltenGold, DaisyTheme.solarAmber, DaisyTheme.warmWhite.opacity(0.85)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 2.2
                )
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(DaisyTheme.moltenGold.opacity(0.10))
                )
                .shadow(color: DaisyTheme.moltenGold.opacity(0.55), radius: 8)
                .frame(width: model.boxSize.width, height: model.boxSize.height)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .opacity(model.isVisible ? 1.0 : 0.0)
        .animation(.easeInOut(duration: 0.22), value: model.isVisible)
    }
}
