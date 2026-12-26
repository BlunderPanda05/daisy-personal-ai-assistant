import AppKit
import SwiftUI

/// Minimal glowing Daisy Flower Menu Bar controller.
@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    private let store: DaisyStore
    private let settingsController: SettingsWindowController

    init(store: DaisyStore, settingsController: SettingsWindowController) {
        self.store = store
        self.settingsController = settingsController
        super.init()
    }

    func setup() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = makeDaisyMenuIcon(muted: store.isMicMuted)
            button.image?.isTemplate = false
            button.imagePosition = .imageLeading
            button.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
            button.toolTip = "Daisy • Personal AI (⌥D)"
        }

        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        self.statusItem = item
        refreshTimerDisplay()
    }

    func refreshIcon() {
        statusItem?.button?.image = makeDaisyMenuIcon(muted: store.isMicMuted)
    }

    func refreshTimerDisplay() {
        guard let button = statusItem?.button else { return }
        if store.workflowRemainingSeconds > 0 {
            button.title = " \(store.formattedWorkflowTimer)"
            button.imagePosition = .imageLeft
        } else if let mode = store.activeWorkflowMode, mode == "research" {
            button.title = " Research"
            button.imagePosition = .imageLeft
        } else if store.isMicMuted {
            button.title = " Muted"
            button.imagePosition = .imageLeft
        } else {
            button.title = ""
            button.imagePosition = .imageOnly
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let header = NSMenuItem(title: "Daisy  •  \(store.phase.displayName)", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        let toggleTitle = store.phase == .idle ? "Summon Daisy  (⌥D)" : "Dismiss Daisy  (⌥D)"
        let toggleItem = NSMenuItem(title: toggleTitle, action: #selector(toggleDaisy), keyEquivalent: "")
        toggleItem.target = self
        menu.addItem(toggleItem)

        let muteTitle = store.isMicMuted ? "Unmute Microphone (Turn Mic On)" : "Mute Microphone (Turn Mic Off)"
        let muteItem = NSMenuItem(title: muteTitle, action: #selector(toggleMute), keyEquivalent: "m")
        muteItem.keyEquivalentModifierMask = [.command, .option]
        muteItem.target = self
        menu.addItem(muteItem)

        let wakeTitle = store.wakeWordEnabled ? "Wake Word (\"Hey Daisy\"): ON — Click to Disable Mic" : "Wake Word (\"Hey Daisy\"): OFF — Click to Enable"
        let wakeItem = NSMenuItem(title: wakeTitle, action: #selector(toggleWakeWord), keyEquivalent: "")
        wakeItem.target = self
        menu.addItem(wakeItem)

        menu.addItem(.separator())

        let previewRoot = NSMenuItem(title: "Preview Stage States", action: nil, keyEquivalent: "")
        let previewMenu = NSMenu()
        for phase in AssistantPhase.allCases {
            let item = NSMenuItem(title: phase.displayName, action: #selector(previewPhaseAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = phase.rawValue
            if store.phase == phase { item.state = .on }
            previewMenu.addItem(item)
        }
        previewRoot.submenu = previewMenu
        menu.addItem(previewRoot)

        let workflowsRoot = NSMenuItem(title: "Workflow Modes", action: nil, keyEquivalent: "")
        let workflowsMenu = NSMenu()
        let studyItem = NSMenuItem(
            title: "Start Study Mode (\(store.workflowConfig.studyDurationMinutes)m)",
            action: #selector(startStudyModeAction),
            keyEquivalent: ""
        )
        studyItem.target = self
        if store.activeWorkflowMode == "study" { studyItem.state = .on }
        workflowsMenu.addItem(studyItem)

        let researchItem = NSMenuItem(title: "Start Research Mode", action: #selector(startResearchModeAction), keyEquivalent: "")
        researchItem.target = self
        if store.activeWorkflowMode == "research" { researchItem.state = .on }
        workflowsMenu.addItem(researchItem)

        let breakItem = NSMenuItem(title: "Break / End Active Workflow", action: #selector(endWorkflowAction), keyEquivalent: "")
        breakItem.target = self
        breakItem.isEnabled = store.activeWorkflowMode != nil
        workflowsMenu.addItem(breakItem)

        workflowsRoot.submenu = workflowsMenu
        menu.addItem(workflowsRoot)

        let settingsItem = NSMenuItem(title: "Preferences & Diagnostics...", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit Daisy", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    @objc private func toggleDaisy() {
        store.toggleActivation()
    }

    @objc private func toggleMute() {
        store.toggleMute()
        refreshIcon()
        refreshTimerDisplay()
    }

    @objc private func toggleWakeWord() {
        store.wakeWordEnabled.toggle()
        store.onWakeWordToggle?(store.wakeWordEnabled)
    }

    @objc private func previewPhaseAction(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let phase = AssistantPhase(rawValue: raw) else { return }
        store.previewPhase(phase)
    }

    @objc private func startStudyModeAction() {
        store.onWorkflowActivate?("study", nil)
    }

    @objc private func startResearchModeAction() {
        store.onWorkflowActivate?("research", nil)
    }

    @objc private func endWorkflowAction() {
        store.onWorkflowEnd?()
    }

    @objc private func openSettings() {
        settingsController.show(store: store)
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    /// Draws a crisp 18x18 8-petal detached luxury Daisy emblem with a floating center dot for the macOS Menu Bar.
    private func makeDaisyMenuIcon(muted: Bool) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { rect in
            let center = NSPoint(x: rect.midX, y: rect.midY)
            let fillCol = muted
                ? NSColor.systemRed.withAlphaComponent(0.82)
                : NSColor(red: 0.94, green: 0.80, blue: 0.56, alpha: 0.96)

            let d0: CGFloat = 2.4
            let d1: CGFloat = 7.8
            let w: CGFloat = 1.35

            for i in 0..<8 {
                let angle = CGFloat(i) * (.pi / 4.0)
                let ctx = NSGraphicsContext.current?.cgContext
                ctx?.saveGState()
                ctx?.translateBy(x: center.x, y: center.y)
                ctx?.rotate(by: angle)

                let petal = NSBezierPath()
                petal.move(to: NSPoint(x: d0, y: 0))
                petal.curve(
                    to: NSPoint(x: d1, y: 0),
                    controlPoint1: NSPoint(x: d0 + (d1 - d0) * 0.35, y: w),
                    controlPoint2: NSPoint(x: d0 + (d1 - d0) * 0.68, y: w)
                )
                petal.curve(
                    to: NSPoint(x: d0, y: 0),
                    controlPoint1: NSPoint(x: d0 + (d1 - d0) * 0.68, y: -w),
                    controlPoint2: NSPoint(x: d0 + (d1 - d0) * 0.35, y: -w)
                )
                petal.close()
                fillCol.setFill()
                petal.fill()

                ctx?.restoreGState()
            }

            let dotR: CGFloat = 1.15
            let dot = NSBezierPath(ovalIn: NSRect(x: center.x - dotR, y: center.y - dotR, width: dotR * 2, height: dotR * 2))
            fillCol.setFill()
            dot.fill()

            return true
        }
        image.isTemplate = false
        return image
    }
}
