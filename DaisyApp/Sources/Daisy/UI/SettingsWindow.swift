import AppKit
import SwiftUI

@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private var keyMonitor: Any?

    func show(store: DaisyStore) {
        store.refreshPermissions()
        store.onEnsureMicRunningForMeter?()

        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            store.isSettingsOpen = true
            store.onRefreshMemories?()
            installKeyMonitor()
            return
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 780, height: 610),
            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Daisy — Preferences"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.appearance = NSAppearance(named: .darkAqua)
        window.delegate = self
        window.center()

        let hosting = NSHostingView(
            rootView: DaisySettingsView(
                store: store,
                onClose: { [weak self] in
                    self?.closeWindow()
                }
            )
        )
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.window = window
        store.isSettingsOpen = true
        store.onRefreshMemories?()
        installKeyMonitor()
    }

    func closeWindow() {
        window?.orderOut(nil)
        DaisyStore.shared.isSettingsOpen = false
        DaisyStore.shared.onSettingsClosed?()
        removeKeyMonitor()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        true
    }

    func windowWillClose(_ notification: Notification) {
        DaisyStore.shared.isSettingsOpen = false
        DaisyStore.shared.onSettingsClosed?()
        removeKeyMonitor()
    }

    private func installKeyMonitor() {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let window = self.window, window.isKeyWindow else {
                return event
            }
            let isEscape = event.keyCode == 53
            let isCmdW = event.modifierFlags.contains(.command) && (event.charactersIgnoringModifiers?.lowercased() == "w")
            if isEscape || isCmdW {
                Task { @MainActor in
                    self.closeWindow()
                }
                return nil
            }
            return event
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }
}

private enum SettingsTab: String, CaseIterable, Identifiable {
    case appearance = "Flower Stage"
    case voice = "Voice & Hotkey"
    case security = "Security"
    case api = "Brain & API"
    case secondBrain = "Second Brain"
    case workflows = "Workflows"
    case memory = "Memory"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .appearance: return "sparkles"
        case .voice: return "waveform.circle"
        case .security: return "shield.lefthalf.filled"
        case .api: return "key.fill"
        case .secondBrain: return "books.vertical"
        case .workflows: return "timer"
        case .memory: return "brain.head.profile"
        }
    }
}

@MainActor
private final class SettingsUIState: ObservableObject {
    @Published var selectedTab: SettingsTab = .appearance
    @Published var geminiKeyInput: String = KeychainStore.load(key: "GEMINI_API_KEY") ?? ""
    @Published var keySavedBanner: Bool = false
    @Published var newMemoryText: String = ""
    @Published var newMemoryCategory: String = "PREFERENCE"
    @Published var studyMinutesInput: Int = 45
    @Published var distractionDomainsInput: String = "youtube.com, reddit.com, instagram.com, x.com, twitter.com, netflix.com"
    @Published var studyAppsInput: String = ""
    @Published var researchAppsInput: String = "Google Chrome"
    @Published var dndOnShortcutInput: String = "Focus On"
    @Published var dndOffShortcutInput: String = "Focus Off"
    @Published var workflowSavedBanner: Bool = false

    func syncWorkflowInputs(from cfg: WorkflowConfigModel) {
        studyMinutesInput = cfg.studyDurationMinutes
        distractionDomainsInput = cfg.distractionDomains.joined(separator: ", ")
        studyAppsInput = cfg.studyApps.joined(separator: ", ")
        researchAppsInput = cfg.researchApps.joined(separator: ", ")
        dndOnShortcutInput = cfg.dndOnShortcut
        dndOffShortcutInput = cfg.dndOffShortcut
    }
}

struct DaisySettingsView: View {
    @ObservedObject var store: DaisyStore
    @ObservedObject private var uiState = SettingsUIState()
    let onClose: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            // Left Sidebar
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("D A I S Y")
                        .font(DaisyTheme.serifTitle(18, weight: .semibold))
                        .tracking(5)
                        .foregroundStyle(DaisyTheme.moltenGold)
                    Text("VORMIR EDITION • M2")
                        .font(DaisyTheme.mono(9.5, weight: .medium))
                        .tracking(1.4)
                        .foregroundStyle(DaisyTheme.warmMuted)
                }
                .padding(.top, 34)
                .padding(.horizontal, 14)

                VStack(spacing: 4) {
                    ForEach(SettingsTab.allCases) { tab in
                        Button(action: { uiState.selectedTab = tab }) {
                            HStack(spacing: 10) {
                                Image(systemName: tab.icon)
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(uiState.selectedTab == tab ? DaisyTheme.moltenGold : DaisyTheme.warmMuted)
                                    .frame(width: 18)
                                Text(tab.rawValue)
                                    .font(DaisyTheme.ui(13, weight: uiState.selectedTab == tab ? .semibold : .regular))
                                    .foregroundStyle(uiState.selectedTab == tab ? DaisyTheme.warmWhite : DaisyTheme.warmMuted)
                                Spacer()
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .background {
                                if uiState.selectedTab == tab {
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .fill(DaisyTheme.moltenGold.opacity(0.14))
                                        .overlay {
                                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                .strokeBorder(DaisyTheme.moltenGold.opacity(0.32), lineWidth: 1)
                                        }
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)

                Spacer()

                // Stage State Preview
                VStack(alignment: .leading, spacing: 6) {
                    Text("STAGE STATE PREVIEW")
                        .font(DaisyTheme.mono(9, weight: .bold))
                        .tracking(1.2)
                        .foregroundStyle(DaisyTheme.moltenGold.opacity(0.85))

                    ForEach(AssistantPhase.allCases) { phase in
                        Button(action: { store.previewPhase(phase) }) {
                            HStack {
                                Circle()
                                    .fill(store.phase == phase ? DaisyTheme.moltenGold : Color.white.opacity(0.2))
                                    .frame(width: 6, height: 6)
                                Text(phase.displayName)
                                    .font(DaisyTheme.ui(11.5, weight: store.phase == phase ? .semibold : .regular))
                                    .foregroundStyle(store.phase == phase ? DaisyTheme.warmWhite : DaisyTheme.warmMuted)
                                Spacer()
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(
                                store.phase == phase ? Color.white.opacity(0.06) : Color.clear,
                                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(12)
                .background(Color.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .padding(10)
            }
            .frame(width: 220)
            .background(Color.black.opacity(0.32))

            Divider()
                .overlay(DaisyTheme.subtleBorder)

            // Right Detail Area + Live Diagnostics Strip at Top
            VStack(spacing: 0) {
                // Top Bar with Close button
                HStack {
                    Text("LIVE SYSTEM DIAGNOSTICS")
                        .font(DaisyTheme.mono(9.5, weight: .bold))
                        .tracking(1.4)
                        .foregroundStyle(DaisyTheme.moltenGold.opacity(0.88))

                    Spacer()

                    Button("Refresh") {
                        store.refreshPermissions()
                        store.onEnsureMicRunningForMeter?()
                    }
                    .buttonStyle(.plain)
                    .font(DaisyTheme.ui(11, weight: .medium))
                    .foregroundStyle(DaisyTheme.warmMuted)
                    .padding(.trailing, 8)

                    Button(action: onClose) {
                        HStack(spacing: 5) {
                            Text("Close")
                                .font(DaisyTheme.ui(12, weight: .medium))
                            Image(systemName: "xmark")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(DaisyTheme.warmWhite.opacity(0.88))
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(Color.white.opacity(0.09), in: Capsule())
                        .overlay {
                            Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
                        }
                    }
                    .buttonStyle(.plain)
                    .help("Close Preferences (⌘W or Esc)")
                }
                .padding(.top, 14)
                .padding(.horizontal, 20)

                // Live Diagnostics Strip (TCC Permissions + Live Mic Audio Meter)
                diagnosticsStrip
                    .padding(.horizontal, 20)
                    .padding(.top, 10)
                    .padding(.bottom, 10)

                Divider().overlay(Color.white.opacity(0.08))

                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        switch uiState.selectedTab {
                        case .appearance:
                            appearanceSection
                        case .voice:
                            voiceSection
                        case .security:
                            securitySection
                        case .api:
                            apiSection
                        case .secondBrain:
                            secondBrainSection
                        case .workflows:
                            workflowsSection
                        case .memory:
                            memorySection
                        }
                    }
                    .padding(.horizontal, 22)
                    .padding(.top, 16)
                    .padding(.bottom, 24)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: 800, height: 620)
        .onAppear {
            uiState.syncWorkflowInputs(from: store.workflowConfig)
        }
        .onChange(of: store.workflowConfig) { _, newCfg in
            uiState.syncWorkflowInputs(from: newCfg)
        }
        .background {
            ZStack {
                ObsidianVibrancyView(material: .hudWindow, cornerRadius: 16)
                DaisyTheme.obsidianDeep
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(DaisyTheme.subtleBorder, lineWidth: 1)
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - Live Diagnostics Strip
    private var diagnosticsStrip: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                permissionBadge(
                    label: "Mic",
                    state: store.micPermission,
                    action: { store.requestMicrophonePermission() }
                )
                permissionBadge(
                    label: "Speech (Hey Daisy)",
                    state: store.speechPermission,
                    action: { store.requestSpeechPermission() }
                )
                permissionBadge(
                    label: "Screen Vision",
                    state: store.screenPermission,
                    action: { store.requestScreenPermission() }
                )
                permissionBadge(
                    label: "Accessibility (AX)",
                    state: store.axPermission,
                    action: { store.requestAccessibilityPermission() }
                )
            }

            // Live Mic Audio Meter Bar + Test Screen Capture
            HStack(spacing: 10) {
                Image(systemName: store.isMicMuted ? "mic.slash.fill" : "mic.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(store.liveMicLevel >= 0.085 ? Color(red: 96/255, green: 165/255, blue: 250/255) : DaisyTheme.warmMuted)

                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color.black.opacity(0.45))

                        RoundedRectangle(cornerRadius: 4)
                            .fill(
                                LinearGradient(
                                    colors: [
                                        Color(red: 59/255, green: 130/255, blue: 246/255),
                                        DaisyTheme.moltenGold
                                    ],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                            )
                            .frame(width: max(4, geo.size.width * CGFloat(min(1.0, store.liveMicLevel))))
                            .animation(.linear(duration: 0.05), value: store.liveMicLevel)
                    }
                }
                .frame(height: 8)

                Text(store.liveMicLevel >= 0.085 ? "Voice (\(String(format: "%.2f", store.liveMicLevel)))" : String(format: "Level %.2f", store.liveMicLevel))
                    .font(DaisyTheme.mono(10, weight: .semibold))
                    .foregroundStyle(store.liveMicLevel >= 0.085 ? DaisyTheme.moltenGold : DaisyTheme.warmMuted)
                    .frame(width: 96, alignment: .trailing)

                Button("Test Screen") {
                    store.onTestScreenCapture?()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("Request Accessibility Access") {
                    store.requestAccessibilityPermission()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(store.axPermission.isGranted ? .green : DaisyTheme.moltenGold)
            }

            HStack(spacing: 12) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(store.hotkeyStatusText.contains("Active") ? Color.green : Color.red)
                        .frame(width: 6, height: 6)
                    Text("Hotkey: \(store.hotkeyStatusText)")
                        .font(DaisyTheme.mono(9.5, weight: .medium))
                        .foregroundStyle(DaisyTheme.warmWhite.opacity(0.85))
                }

                HStack(spacing: 5) {
                    Circle()
                        .fill(store.wakeWordStatusText.contains("Active") ? Color.green : Color.orange)
                        .frame(width: 6, height: 6)
                    Text("Wake: \(store.wakeWordStatusText)")
                        .font(DaisyTheme.mono(9.5, weight: .medium))
                        .foregroundStyle(DaisyTheme.warmWhite.opacity(0.85))
                }

                HStack(spacing: 5) {
                    Circle()
                        .fill(store.killSwitchStatusText.contains("Active") ? Color.green : Color.orange)
                        .frame(width: 6, height: 6)
                    Text("KillSwitch: \(store.killSwitchStatusText)")
                        .font(DaisyTheme.mono(9.5, weight: .medium))
                        .foregroundStyle(DaisyTheme.warmWhite.opacity(0.85))
                }

                Spacer()
            }

            if let scMsg = store.screenTestStatusMessage {
                Text(scMsg)
                    .font(DaisyTheme.ui(11, weight: .medium))
                    .foregroundStyle(scMsg.contains("OK") ? Color.green.opacity(0.9) : Color.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(10)
        .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
        }
    }

    private func permissionBadge(label: String, state: PermissionState, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Circle()
                    .fill(state.isGranted ? Color.green : Color.orange)
                    .frame(width: 7, height: 7)
                Text(label)
                    .font(DaisyTheme.ui(11, weight: .medium))
                    .foregroundStyle(DaisyTheme.warmWhite)
                Spacer(minLength: 2)
                Text(state.isGranted ? "OK" : (state == .denied ? "Open Settings" : "Grant"))
                    .font(DaisyTheme.mono(9.5, weight: .bold))
                    .foregroundStyle(state.isGranted ? Color.green.opacity(0.9) : DaisyTheme.moltenGold)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity)
            .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(state.isGranted ? Color.green.opacity(0.25) : Color.orange.opacity(0.4), lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
    }

    // MARK: - Appearance Tab
    private var appearanceSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            sectionHeader(
                "Detached Crystal-Petal Daisy",
                subtitle: "Butter-smooth 60fps Metal shader, 100% click-through overlay, and serene slow luminance waves."
            )

            settingCard {
                sliderRow(title: "Logo Size", value: $store.flowerSize, range: 120...280, unit: "pt")
                Divider().overlay(Color.white.opacity(0.07))
                sliderRow(title: "Logo Opacity (Fade)", value: $store.logoOpacity, range: 0.25...1.0, formatPercent: true)
                Divider().overlay(Color.white.opacity(0.07))
                sliderRow(title: "Edge-Glow Intensity", value: $store.edgeGlowIntensity, range: 0.0...1.0, formatPercent: true)
                Divider().overlay(Color.white.opacity(0.07))
                sliderRow(title: "Misty Backdrop Tint", value: $store.mistOpacity, range: 0.0...0.65, formatPercent: true)
            }

            settingCard {
                HStack {
                    Toggle(isOn: $store.compactCornerMode) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Compact Corner Mode")
                                .font(DaisyTheme.ui(13, weight: .medium))
                                .foregroundStyle(DaisyTheme.warmWhite)
                            Text("Dock Daisy cleanly at bottom-right (112pt) instead of center screen; you can also drag the flower anywhere.")
                                .font(DaisyTheme.ui(11))
                                .foregroundStyle(DaisyTheme.warmMuted)
                        }
                    }
                    .toggleStyle(.switch)
                    .tint(DaisyTheme.moltenGold)

                    Button("Reset Pos") {
                        store.onResetFlowerPosition?()
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
    }

    // MARK: - Voice & Hotkey Tab
    private var voiceSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            sectionHeader(
                "Voice, Kolkata Bengali & Hotkey",
                subtitle: "Tuned for fluent Kolkata Bengali + English comprehension with Leda's warm, natural cadence."
            )

            settingCard {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Global Summon / Dismiss Hotkey")
                            .font(DaisyTheme.ui(13, weight: .semibold))
                            .foregroundStyle(DaisyTheme.warmWhite)
                        Spacer()
                        Picker("", selection: $store.hotkeyPresetRaw) {
                            ForEach(HotkeyPreset.allCases) { preset in
                                Text(preset.label).tag(preset.rawValue)
                            }
                        }
                        .frame(width: 230)
                        .onChange(of: store.hotkeyPresetRaw) { _, raw in
                            if let preset = HotkeyPreset(rawValue: raw) {
                                GlobalHotkeyManager.shared.register(preset: preset)
                            }
                        }
                    }

                    Divider().overlay(Color.white.opacity(0.07))

                    Toggle(isOn: $store.wakeWordEnabled) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Offline Wake Word (\"Hey Daisy\")")
                                .font(DaisyTheme.ui(13, weight: .medium))
                                .foregroundStyle(DaisyTheme.warmWhite)
                            Text("Runs 100% locally via Apple on-device Speech Recognition; zero audio leaves your Mac until triggered.")
                                .font(DaisyTheme.ui(11))
                                .foregroundStyle(DaisyTheme.warmMuted)
                        }
                    }
                    .toggleStyle(.switch)
                    .tint(DaisyTheme.moltenGold)
                    .onChange(of: store.wakeWordEnabled) { _, enabled in
                        store.onWakeWordToggle?(enabled)
                    }
                }
            }

            settingCard {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Gemini Live Female Voice Preset")
                            .font(DaisyTheme.ui(13, weight: .semibold))
                            .foregroundStyle(DaisyTheme.warmWhite)
                        Spacer()
                        Button(action: { store.previewVoice(store.selectedVoiceId) }) {
                            HStack(spacing: 6) {
                                Image(systemName: store.isPreviewingVoice ? "waveform" : "play.fill")
                                    .font(.system(size: 10.5, weight: .semibold))
                                Text(store.isPreviewingVoice ? "Playing Preview..." : "Test / Preview Voice")
                                    .font(DaisyTheme.ui(11.5, weight: .semibold))
                            }
                            .foregroundStyle(DaisyTheme.obsidianBase)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(DaisyTheme.goldGradient, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(store.isPreviewingVoice)
                    }

                    if let msg = store.previewStatusMessage {
                        Text(msg)
                            .font(DaisyTheme.ui(11.5))
                            .foregroundStyle(DaisyTheme.moltenGold)
                    }

                    ForEach(VoicePreset.presets) { preset in
                        HStack(spacing: 10) {
                            Button(action: {
                                store.selectedVoiceId = preset.id
                                store.onConfigChanged?()
                            }) {
                                HStack(spacing: 10) {
                                    Image(systemName: store.selectedVoiceId == preset.id ? "largecircle.fill.circle" : "circle")
                                        .foregroundStyle(store.selectedVoiceId == preset.id ? DaisyTheme.moltenGold : DaisyTheme.warmMuted)

                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(preset.name)
                                                .font(DaisyTheme.ui(13, weight: .semibold))
                                                .foregroundStyle(DaisyTheme.warmWhite)
                                            Text("• \(preset.tagline)")
                                                .font(DaisyTheme.ui(11.5, weight: .medium))
                                                .foregroundStyle(DaisyTheme.moltenGold)
                                        }
                                        Text(preset.description)
                                            .font(DaisyTheme.ui(11))
                                            .foregroundStyle(DaisyTheme.warmMuted)
                                    }
                                    Spacer()
                                }
                            }
                            .buttonStyle(.plain)

                            Button(action: {
                                store.selectedVoiceId = preset.id
                                store.previewVoice(preset.id)
                            }) {
                                Image(systemName: "speaker.wave.2.fill")
                                    .font(.system(size: 11))
                                    .foregroundStyle(DaisyTheme.moltenGold)
                                    .padding(7)
                                    .background(DaisyTheme.moltenGold.opacity(0.12), in: Circle())
                            }
                            .buttonStyle(.plain)
                            .disabled(store.isPreviewingVoice)
                        }
                        .padding(8)
                        .background(
                            store.selectedVoiceId == preset.id ? DaisyTheme.moltenGold.opacity(0.10) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                        )
                    }
                }
            }
        }
    }

    // MARK: - API & Brain Tab
    private var apiSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            sectionHeader(
                "Cloud Brain & Keychain Security",
                subtitle: "Stored strictly in your macOS Keychain. Powers Voice, Web Research & On-Demand Vision."
            )

            settingCard {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Google AI Studio Gemini API Key")
                        .font(DaisyTheme.ui(13, weight: .semibold))
                        .foregroundStyle(DaisyTheme.warmWhite)

                    HStack(spacing: 8) {
                        SecureField("AIzaSy...", text: $uiState.geminiKeyInput)
                            .textFieldStyle(.plain)
                            .font(DaisyTheme.mono(12))
                            .foregroundStyle(DaisyTheme.warmWhite)
                            .padding(9)
                            .background(Color.black.opacity(0.42), in: RoundedRectangle(cornerRadius: 9))
                            .overlay {
                                RoundedRectangle(cornerRadius: 9)
                                    .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
                            }

                        Button("Save Key") {
                            let cleanKey = uiState.geminiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
                            let ok = KeychainStore.save(key: "GEMINI_API_KEY", value: cleanKey)
                            uiState.keySavedBanner = ok
                            store.onConfigChanged?()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(DaisyTheme.solarAmber)

                        Button("Import Keychain") {
                            if let imported = KeychainStore.importFromSystemKeychain(key: "GEMINI_API_KEY") {
                                uiState.geminiKeyInput = imported
                                uiState.keySavedBanner = true
                                store.onConfigChanged?()
                            }
                        }
                        .buttonStyle(.bordered)
                    }

                    if uiState.keySavedBanner {
                        Text("Saved securely (owner-only 0600) — ready for instant launch across updates.")
                            .font(DaisyTheme.ui(11.5, weight: .medium))
                            .foregroundStyle(DaisyTheme.moltenGold)
                    }

                    Divider().overlay(Color.white.opacity(0.07))

                    Picker("Gemini Live Model", selection: $store.geminiModel) {
                        Text("gemini-2.5-flash-native-audio (Recommended • Stable)").tag("gemini-2.5-flash-native-audio-preview-12-2025")
                        Text("gemini-4-live (Experimental)").tag("gemini-4-live")
                        Text("gemini-3.8-live").tag("gemini-3.8-live")
                    }
                    .pickerStyle(.menu)
                    .onChange(of: store.geminiModel) { _, _ in
                        store.onConfigChanged?()
                    }
                }
            }
        }
    }

    // MARK: - Memory Tab
    private var memorySection: some View {
        VStack(alignment: .leading, spacing: 18) {
            sectionHeader(
                "Silent Persistent Memory",
                subtitle: "Daisy remembers your study goals, preferences, and context in ~/Library/Application Support/Daisy/memory.db."
            )

            settingCard {
                HStack(spacing: 8) {
                    Picker("", selection: $uiState.newMemoryCategory) {
                        Text("PREFERENCE").tag("PREFERENCE")
                        Text("STUDY").tag("STUDY")
                        Text("WORKFLOW").tag("WORKFLOW")
                        Text("NOTE").tag("NOTE")
                    }
                    .frame(width: 120)

                    TextField("Add study goal or preference...", text: $uiState.newMemoryText)
                        .textFieldStyle(.plain)
                        .font(DaisyTheme.ui(12))
                        .foregroundStyle(DaisyTheme.warmWhite)
                        .padding(8)
                        .background(Color.black.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))

                    Button("Remember") {
                        let text = uiState.newMemoryText.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !text.isEmpty else { return }
                        store.onAddMemory?(uiState.newMemoryCategory, text)
                        uiState.newMemoryText = ""
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(DaisyTheme.solarAmber)
                }
            }

            settingCard {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("STORED MEMORIES (\(store.memories.count))")
                            .font(DaisyTheme.mono(10, weight: .bold))
                            .foregroundStyle(DaisyTheme.moltenGold)
                        Spacer()
                        Button("Refresh") {
                            store.onRefreshMemories?()
                        }
                        .buttonStyle(.plain)
                        .font(DaisyTheme.ui(11, weight: .medium))
                        .foregroundStyle(DaisyTheme.warmMuted)
                    }

                    if store.memories.isEmpty {
                        Text("No memories stored yet.")
                            .font(DaisyTheme.ui(12))
                            .foregroundStyle(DaisyTheme.warmMuted)
                            .padding(.vertical, 8)
                    } else {
                        ForEach(store.memories) { item in
                            HStack(spacing: 10) {
                                Text(item.category)
                                    .font(DaisyTheme.mono(9, weight: .bold))
                                    .foregroundStyle(DaisyTheme.obsidianBase)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 3)
                                    .background(DaisyTheme.moltenGold, in: RoundedRectangle(cornerRadius: 5))
                                Text(item.content)
                                    .font(DaisyTheme.ui(12))
                                    .foregroundStyle(DaisyTheme.warmWhite.opacity(0.92))
                                    .textSelection(.enabled)
                                Spacer()
                                Button(action: { store.onDeleteMemory?(item.id) }) {
                                    Image(systemName: "trash")
                                        .font(.system(size: 11))
                                        .foregroundStyle(Color.red.opacity(0.8))
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(8)
                            .background(Color.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
            }
        }
    }

    // MARK: - Second Brain Tab
    private var secondBrainSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            sectionHeader(
                "Second Brain • Local Knowledge Base",
                subtitle: "Index study PDFs, LaTeX, Markdown, Python, and R files locally with SQLite FTS5 + page citations."
            )

            settingCard {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("INDEXED CORPUS")
                                .font(DaisyTheme.mono(10, weight: .bold))
                                .foregroundStyle(DaisyTheme.moltenGold)
                            Text("\(store.secondBrainDocsCount) documents • \(store.secondBrainPagesCount) pages • \(String(format: "%.2f", store.secondBrainSizeMB)) MB")
                                .font(DaisyTheme.ui(12, weight: .medium))
                                .foregroundStyle(DaisyTheme.warmWhite)
                        }
                        Spacer()
                        Button(store.secondBrainSyncing ? "Syncing..." : "Sync Now") {
                            store.onSecondBrainSync?()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(DaisyTheme.solarAmber)
                        .disabled(store.secondBrainSyncing)
                    }

                    if let status = store.secondBrainStatusMessage {
                        Text(status)
                            .font(DaisyTheme.ui(11.5))
                            .foregroundStyle(DaisyTheme.moltenGold)
                    }

                    Divider().overlay(Color.white.opacity(0.08))

                    HStack {
                        Text("WATCHED FOLDERS (\(store.secondBrainFolders.count))")
                            .font(DaisyTheme.mono(10, weight: .bold))
                            .foregroundStyle(DaisyTheme.warmMuted)
                        Spacer()
                        Button("Add Folder...") {
                            pickSecondBrainFolder()
                        }
                        .buttonStyle(.bordered)
                    }

                    if store.secondBrainFolders.isEmpty {
                        Text("No folders added yet. Click Add Folder... to index your notes or textbooks.")
                            .font(DaisyTheme.ui(12))
                            .foregroundStyle(DaisyTheme.warmMuted)
                    } else {
                        ForEach(store.secondBrainFolders, id: \.self) { folder in
                            HStack(spacing: 10) {
                                Image(systemName: "folder.fill")
                                    .foregroundStyle(DaisyTheme.moltenGold)
                                Text(folder)
                                    .font(DaisyTheme.mono(11))
                                    .foregroundStyle(DaisyTheme.warmWhite.opacity(0.9))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                Button(action: {
                                    let updated = store.secondBrainFolders.filter { $0 != folder }
                                    store.onSecondBrainSaveFolders?(updated)
                                }) {
                                    Image(systemName: "trash")
                                        .font(.system(size: 11))
                                        .foregroundStyle(Color.red.opacity(0.8))
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(8)
                            .background(Color.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
            }

            settingCard {
                VStack(alignment: .leading, spacing: 8) {
                    Text("INDEXED DOCUMENTS (\(store.secondBrainDocuments.count))")
                        .font(DaisyTheme.mono(10, weight: .bold))
                        .foregroundStyle(DaisyTheme.moltenGold)

                    if store.secondBrainDocuments.isEmpty {
                        Text("Add a folder and click Sync Now to build your searchable page index.")
                            .font(DaisyTheme.ui(12))
                            .foregroundStyle(DaisyTheme.warmMuted)
                    } else {
                        ForEach(store.secondBrainDocuments.prefix(30)) { doc in
                            HStack {
                                Image(systemName: doc.filename.lowercased().hasSuffix(".pdf") ? "doc.richtext" : "doc.text")
                                    .foregroundStyle(DaisyTheme.moltenGold.opacity(0.85))
                                Text(doc.filename)
                                    .font(DaisyTheme.ui(12))
                                    .foregroundStyle(DaisyTheme.warmWhite)
                                    .lineLimit(1)
                                Spacer()
                                Text("\(doc.pageCount) \(doc.pageCount == 1 ? "page" : "pages")")
                                    .font(DaisyTheme.mono(10.5))
                                    .foregroundStyle(DaisyTheme.warmMuted)
                            }
                            .padding(.vertical, 3)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Workflows Tab
    private var workflowsSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            sectionHeader(
                "Workflow Modes & Focus Timer",
                subtitle: "Study Mode opens Amazon Music & Gemini in Google Chrome with a floating draggable upper-right timer."
            )

            settingCard {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(store.activeWorkflowMode.map { "\($0.uppercased()) MODE ACTIVE" } ?? "NO ACTIVE WORKFLOW")
                            .font(DaisyTheme.mono(10, weight: .bold))
                            .foregroundStyle(store.activeWorkflowMode != nil ? DaisyTheme.moltenGold : DaisyTheme.warmMuted)
                        if store.workflowRemainingSeconds > 0 {
                            Text("Remaining: \(store.formattedWorkflowTimer)")
                                .font(DaisyTheme.mono(15, weight: .semibold))
                                .foregroundStyle(DaisyTheme.warmWhite)
                        } else if store.activeWorkflowMode == "research" {
                            Text("Deep Research workspace active")
                                .font(DaisyTheme.ui(12))
                                .foregroundStyle(DaisyTheme.warmWhite)
                        }
                    }

                    Spacer()

                    Button("Start Study") {
                        store.onWorkflowActivate?("study", uiState.studyMinutesInput)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(DaisyTheme.solarAmber)

                    Button("Research") {
                        store.onWorkflowActivate?("research", nil)
                    }
                    .buttonStyle(.bordered)

                    Button("Break / End") {
                        store.onWorkflowEnd?()
                    }
                    .buttonStyle(.bordered)
                    .disabled(store.activeWorkflowMode == nil)
                }
            }

            settingCard {
                VStack(alignment: .leading, spacing: 12) {
                    Text("STUDY & RESEARCH CONFIGURATION")
                        .font(DaisyTheme.mono(10, weight: .bold))
                        .foregroundStyle(DaisyTheme.moltenGold)

                    HStack {
                        Text("Study Duration (minutes)")
                            .font(DaisyTheme.ui(12.5))
                            .foregroundStyle(DaisyTheme.warmWhite)
                        Spacer()
                        Stepper("\(uiState.studyMinutesInput) min", value: $uiState.studyMinutesInput, in: 5...180, step: 5)
                            .frame(width: 150)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Distraction Domains to Close (comma-separated)")
                            .font(DaisyTheme.ui(11.5))
                            .foregroundStyle(DaisyTheme.warmMuted)
                        TextField("youtube.com, reddit.com, instagram.com", text: $uiState.distractionDomainsInput)
                            .textFieldStyle(.plain)
                            .font(DaisyTheme.mono(11.5))
                            .foregroundStyle(DaisyTheme.warmWhite)
                            .padding(8)
                            .background(Color.black.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Extra Study Apps to Launch (optional, comma-separated)")
                            .font(DaisyTheme.ui(11.5))
                            .foregroundStyle(DaisyTheme.warmMuted)
                        TextField("Leave blank to open Chrome (Amazon Music + Gemini)", text: $uiState.studyAppsInput)
                            .textFieldStyle(.plain)
                            .font(DaisyTheme.mono(11.5))
                            .foregroundStyle(DaisyTheme.warmWhite)
                            .padding(8)
                            .background(Color.black.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("DND Apple Shortcut Name (optional)")
                            .font(DaisyTheme.ui(11.5))
                            .foregroundStyle(DaisyTheme.warmMuted)
                        TextField("Focus On", text: $uiState.dndOnShortcutInput)
                            .textFieldStyle(.plain)
                            .font(DaisyTheme.mono(11.5))
                            .foregroundStyle(DaisyTheme.warmWhite)
                            .padding(8)
                            .background(Color.black.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
                    }

                    HStack {
                        Button("Save Workflow Settings") {
                            let parseCSV: (String) -> [String] = { raw in
                                raw.split(separator: ",")
                                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                                    .filter { !$0.isEmpty }
                            }
                            var cfg = store.workflowConfig
                            cfg.studyDurationMinutes = uiState.studyMinutesInput
                            cfg.distractionDomains = parseCSV(uiState.distractionDomainsInput)
                            cfg.studyApps = parseCSV(uiState.studyAppsInput)
                            cfg.researchApps = parseCSV(uiState.researchAppsInput)
                            cfg.dndOnShortcut = uiState.dndOnShortcutInput.trimmingCharacters(in: .whitespacesAndNewlines)
                            cfg.dndOffShortcut = uiState.dndOffShortcutInput.trimmingCharacters(in: .whitespacesAndNewlines)
                            store.workflowConfig = cfg
                            store.onWorkflowSaveConfig?(cfg)
                            uiState.workflowSavedBanner = true
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(DaisyTheme.solarAmber)

                        if uiState.workflowSavedBanner {
                            Text("Workflow settings saved.")
                                .font(DaisyTheme.ui(11.5))
                                .foregroundStyle(DaisyTheme.moltenGold)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Biometric Security Tab
    private var securitySection: some View {
        VStack(alignment: .leading, spacing: 18) {
            sectionHeader(
                "Dual Biometric Lock (Voice + 1s Face Fallback)",
                subtitle: "100% on-device via Accelerate + Vision. Zero photos or audio clips are saved to disk."
            )

            settingCard {
                Toggle(isOn: $store.biometricLockEnabled) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Require Biometric Lock on \"Hey Daisy\"")
                            .font(DaisyTheme.ui(13.5, weight: .semibold))
                            .foregroundStyle(DaisyTheme.warmWhite)
                        Text("Checks your voiceprint first (zero camera). Only opens webcam for <= 1.0s if voice confidence is low.")
                            .font(DaisyTheme.ui(11.5))
                            .foregroundStyle(DaisyTheme.warmMuted)
                    }
                }
                .toggleStyle(.switch)
                .tint(DaisyTheme.moltenGold)

                HStack(spacing: 10) {
                    permissionBadge(
                        label: "Camera",
                        state: store.cameraPermission,
                        action: { store.requestCameraPermission() }
                    )
                    Text("Voiceprint samples: \(store.enrolledVoiceCount)/3")
                        .font(DaisyTheme.mono(10.5, weight: .medium))
                        .foregroundStyle(store.enrolledVoiceCount > 0 ? Color.green : DaisyTheme.warmMuted)
                    Text("Face prints: \(store.enrolledFaceCount)/2")
                        .font(DaisyTheme.mono(10.5, weight: .medium))
                        .foregroundStyle(store.enrolledFaceCount > 0 ? Color.green : DaisyTheme.warmMuted)
                }
            }

            settingCard {
                VStack(alignment: .leading, spacing: 10) {
                    Text("1. ENROLL VOICE (3× \"HEY DAISY\" SAMPLES)")
                        .font(DaisyTheme.mono(10, weight: .bold))
                        .foregroundStyle(DaisyTheme.moltenGold)

                    Text("Click below and say \"Hey Daisy\" clearly. Only a compact 32-dim spectral envelope vector is stored.")
                        .font(DaisyTheme.ui(11.5))
                        .foregroundStyle(DaisyTheme.warmMuted)

                    HStack(spacing: 10) {
                        Button(store.isEnrollingBiometric ? "Listening..." : "Record Voice Sample (\(min(3, store.enrolledVoiceCount + 1))/3)") {
                            guard !store.isEnrollingBiometric else { return }
                            store.isEnrollingBiometric = true
                            store.biometricStatusMessage = "Say \"Hey Daisy\" now... (capturing 1.8s)"
                            store.onEnsureMicRunningForMeter?()
                            Task { @MainActor in
                                try? await Task.sleep(for: .milliseconds(1850))
                                let ok = VoiceFaceAuthManager.shared.enrollCurrentVoiceSample()
                                store.refreshBiometricSummary()
                                store.isEnrollingBiometric = false
                                store.biometricStatusMessage = ok
                                    ? "Saved voiceprint sample (\(store.enrolledVoiceCount)/3)."
                                    : "Voice too quiet or mic inactive — check Mic Meter above and retry."
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(DaisyTheme.solarAmber)
                        .disabled(store.isEnrollingBiometric)
                    }
                }
            }

            settingCard {
                VStack(alignment: .leading, spacing: 10) {
                    Text("2. ENROLL FACE (VISION FEATURE PRINT FALLBACK)")
                        .font(DaisyTheme.mono(10, weight: .bold))
                        .foregroundStyle(DaisyTheme.moltenGold)

                    Text("Captures 1–2 quick webcam snapshots in RAM, converts them to VNFeaturePrintObservation vectors, and shuts the camera off immediately.")
                        .font(DaisyTheme.ui(11.5))
                        .foregroundStyle(DaisyTheme.warmMuted)

                    HStack(spacing: 10) {
                        Button("Enroll Face Snapshots") {
                            guard !store.isEnrollingBiometric else { return }
                            store.isEnrollingBiometric = true
                            store.biometricStatusMessage = "Opening webcam briefly to capture face feature prints..."
                            Task { @MainActor in
                                let (_, msg) = await VoiceFaceAuthManager.shared.enrollFaceSnapshots(targetCount: 2)
                                store.refreshPermissions()
                                store.isEnrollingBiometric = false
                                store.biometricStatusMessage = msg
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(DaisyTheme.moltenGold)
                        .disabled(store.isEnrollingBiometric)

                        Button("Test Unlock Check") {
                            guard !store.isEnrollingBiometric else { return }
                            store.isEnrollingBiometric = true
                            store.biometricStatusMessage = "Running two-stage verification..."
                            Task { @MainActor in
                                let res = await VoiceFaceAuthManager.shared.verifyOnWakeWord()
                                store.isEnrollingBiometric = false
                                switch res {
                                case .unlocked(let method, let score):
                                    store.biometricStatusMessage = String(format: "Unlocked via %@ (score=%.3f).", method, score)
                                case .declined(let reason):
                                    store.biometricStatusMessage = "Declined: \(reason)"
                                }
                            }
                        }
                        .buttonStyle(.bordered)
                        .disabled(store.isEnrollingBiometric)

                        Button("Clear Enrollments") {
                            VoiceFaceAuthManager.shared.clearEnrollments()
                            store.refreshBiometricSummary()
                            store.biometricStatusMessage = "Cleared all stored voice & face feature prints."
                        }
                        .buttonStyle(.bordered)
                        .tint(.red)
                    }
                }
            }

            if let msg = store.biometricStatusMessage {
                Text(msg)
                    .font(DaisyTheme.ui(12, weight: .medium))
                    .foregroundStyle(msg.contains("Declined") || msg.contains("denied") || msg.contains("quiet") ? Color.orange : DaisyTheme.moltenGold)
            }
        }
    }

    private func pickSecondBrainFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Add to Second Brain"
        if panel.runModal() == .OK, let url = panel.url {
            var folders = store.secondBrainFolders
            if !folders.contains(url.path) {
                folders.append(url.path)
                store.onSecondBrainSaveFolders?(folders)
            }
        }
    }

    // MARK: - Helpers
    private func sectionHeader(_ title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(DaisyTheme.ui(18, weight: .semibold))
                .foregroundStyle(DaisyTheme.warmWhite)
            Text(subtitle)
                .font(DaisyTheme.ui(12))
                .foregroundStyle(DaisyTheme.warmMuted)
        }
    }

    private func settingCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12, content: content)
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
            }
    }

    private func sliderRow(title: String, value: Binding<Double>, range: ClosedRange<Double>, unit: String = "", formatPercent: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                    .font(DaisyTheme.ui(12.5, weight: .medium))
                    .foregroundStyle(DaisyTheme.warmWhite)
                Spacer()
                Text(formatPercent ? "\(Int(value.wrappedValue * 100))%" : "\(Int(value.wrappedValue)) \(unit)")
                    .font(DaisyTheme.mono(11.5, weight: .semibold))
                    .foregroundStyle(DaisyTheme.moltenGold)
            }
            Slider(value: value, in: range)
                .tint(DaisyTheme.moltenGold)
        }
    }
}
