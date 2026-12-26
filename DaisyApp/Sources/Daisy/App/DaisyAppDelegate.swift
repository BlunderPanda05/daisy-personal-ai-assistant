import AppKit
import Combine
import SwiftUI

@MainActor
final class DaisyAppDelegate: NSObject, NSApplicationDelegate {
    private let store = DaisyStore.shared
    private let stageController = DaisyStageOverlayController()
    private let studyTimerController = StudyTimerPanelController()
    private let settingsController = SettingsWindowController()
    private lazy var menuBarController = MenuBarController(store: store, settingsController: settingsController)

    private let audioManager = AudioEngineManager()
    private let wakeWordRecognizer = WakeWordRecognizer()
    private let killSwitch = InputKillSwitch()
    private let guideOverlay = GuideOverlayPanelController()
    private lazy var automation = AXAutomationManager(killSwitch: killSwitch, guideOverlay: guideOverlay)
    private lazy var coreBridge = CoreProcessBridge(
        store: store,
        audioManager: audioManager,
        stageController: stageController,
        automation: automation
    )
    private var cancellables = Set<AnyCancellable>()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Single-instance guard: avoid duplicate Daisy.app / hotkeys / audio capture
        let currentPID = ProcessInfo.processInfo.processIdentifier
        let bundleID = Bundle.main.bundleIdentifier ?? "com.vormir.daisy"
        let duplicates = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != currentPID }
        if !duplicates.isEmpty {
            if CommandLine.arguments.contains("--open-preferences") {
                DistributedNotificationCenter.default().postNotificationName(
                    NSNotification.Name("com.vormir.daisy.openPreferences"),
                    object: nil,
                    userInfo: nil,
                    deliverImmediately: true
                )
            }
            NSApp.terminate(nil)
            return
        }

        NSApp.setActivationPolicy(.accessory)

        stageController.setup(store: store)
        studyTimerController.setup(store: store)
        guideOverlay.setup()
        menuBarController.setup()
        GlobalHotkeyManager.shared.onOpenPreferences = { [weak self] in
            guard let self else { return }
            self.settingsController.show(store: self.store)
        }
        GlobalHotkeyManager.shared.register(preset: store.hotkeyPreset)

        let tapStarted = killSwitch.start()
        store.killSwitchStatusText = tapStarted ? "Active (2×Esc + Takeover)" : "Local 2×Esc Only"

        wireAudioAndCoreHooks()
        coreBridge.start()
        store.refreshPermissions()
        coreBridge.sendRunningAppsUpdate(automation.runningAppsSnapshot())

        // Request Mic & Speech permissions cleanly on launch if needed, and open Preferences if anything needs attention
        Task { @MainActor in
            if store.micPermission == .notDetermined {
                _ = await audioManager.requestMicPermission()
                store.refreshPermissions()
            }
            if store.wakeWordEnabled && store.speechPermission == .notDetermined {
                _ = await wakeWordRecognizer.requestAuthorization()
                store.refreshPermissions()
            }

            if store.wakeWordEnabled && !store.isMicMuted && store.micPermission.isGranted {
                await startDormantWakeWord()
            }

            // Open Preferences automatically if requested via CLI flag, or if API key / required permission is missing
            if CommandLine.arguments.contains("--open-preferences") || !store.hasGeminiKey || store.missingRequiredPermissions {
                settingsController.show(store: store)
            }
            if CommandLine.arguments.contains("--prompt-ax") && !store.axPermission.isGranted {
                _ = AXAutomationManager.requestAccessibilityPrompt()
                store.refreshPermissions()
            }
        }

        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.vormir.daisy.openPreferences"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.settingsController.show(store: self.store)
            }
        }

        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.vormir.daisy.requestAccessibility"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.store.requestAccessibilityPermission()
            }
        }

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.stageController.updateFrameForActiveScreen()
            }
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.handleSystemWake()
            }
        }
    }

    private func handleSystemWake() async {
        AudioEngineManager.appendAudioLog("System woke from sleep -> refreshing hotkey, CoreAudio mic, and wake-word.")
        try? await Task.sleep(for: .milliseconds(700))
        GlobalHotkeyManager.shared.register(preset: store.hotkeyPreset)
        audioManager.clearAllGates()

        guard !store.isMicMuted else { return }
        let micOK = await audioManager.requestMicPermission()
        store.refreshPermissions()
        guard micOK else { return }

        audioManager.restartMicCapture()
        if store.phase == .idle && store.wakeWordEnabled {
            wakeWordRecognizer.stop()
            await wakeWordRecognizer.start()
        } else if store.phase != .idle && store.hasGeminiKey {
            coreBridge.startLiveSession()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        GlobalHotkeyManager.shared.unregister()
        killSwitch.stop()
        guideOverlay.clear()
        wakeWordRecognizer.stop()
        audioManager.stopAll()
        coreBridge.stop()
    }

    private func startDormantWakeWord() async {
        guard store.wakeWordEnabled && !store.isMicMuted && store.phase == .idle else { return }
        audioManager.clearAllGates()
        let micOK = await audioManager.requestMicPermission()
        store.refreshPermissions()
        guard micOK else { return }
        audioManager.startMicCapture()
        await wakeWordRecognizer.start()
        store.refreshPermissions()
    }

    private func wireAudioAndCoreHooks() {
        killSwitch.onAbort = { [weak self] reason in
            guard let self else { return }
            self.guideOverlay.clear()
            self.coreBridge.sendAutomationAborted(reason: reason)
            if self.store.phase != .idle {
                self.store.activeTaskPill = "Aborted: \(reason)"
                if self.store.phase == .thinking || self.store.phase == .listening {
                    self.store.phase = .standby
                }
            }
        }

        automation.onAppsChanged = { [weak self] snapshot in
            self?.coreBridge.sendRunningAppsUpdate(snapshot)
        }

        wakeWordRecognizer.onWakeWordDetected = { [weak self] in
            guard let self else { return }
            Task { @MainActor [weak self] in
                guard let self, self.store.phase == .idle && !self.store.isMicMuted else { return }
                if self.store.biometricLockEnabled {
                    let result = await VoiceFaceAuthManager.shared.verifyOnWakeWord()
                    switch result {
                    case .unlocked:
                        self.store.summonDaisy(fromWakeWord: true)
                    case .declined(let reason):
                        WakeWordRecognizer.appendWakeLog("Biometric wake-word unlock declined: \(reason)")
                        await self.startDormantWakeWord()
                    }
                } else {
                    self.store.summonDaisy(fromWakeWord: true)
                }
            }
        }

        audioManager.onMicBuffer = { [weak self] buffer in
            VoiceFaceAuthManager.shared.recordDormantAudio(buffer)
            self?.wakeWordRecognizer.appendAudioBuffer(buffer)
        }

        audioManager.onMicPCM = { [weak self] pcm in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !self.store.isMicMuted
                    && !self.audioManager.isHalfDuplexGated
                    && (self.store.phase == .standby || self.store.phase == .listening)
                    && self.store.hasGeminiKey {
                    self.coreBridge.sendAudioPCM(pcm)
                }
            }
        }

        audioManager.onMicLevel = { [weak self] rms in
            Task { @MainActor [weak self] in
                self?.store.handleMicLevelSample(rms)
            }
        }

        audioManager.onBargeInLevel = { [weak self] rms in
            Task { @MainActor [weak self] in
                self?.store.handleBargeInLevelSample(rms)
            }
        }

        audioManager.onPlaybackLevel = { [weak self] rms in
            Task { @MainActor [weak self] in
                self?.store.handlePlaybackLevelSample(rms)
            }
        }

        audioManager.onPlaybackDrained = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.audioManager.setSpeakingGate(false)
                // Handles BOTH "audio finished playing" and "turn completed with no audio" -> back to White
                self.store.handlePlaybackFinished()
            }
        }

        store.onInterruptSpeaking = { [weak self] in
            guard let self else { return }
            self.audioManager.flushOutput(clearCooldown: true)
            self.coreBridge.sendInterrupt()
            for chunk in self.audioManager.drainPreRollPCM() {
                self.coreBridge.sendAudioPCM(chunk)
            }
        }

        store.onDiscardInitialAudio = { [weak self] seconds in
            self?.audioManager.discardInitialMic(for: seconds)
        }

        // (No pre-roll hook any more: mic audio streams continuously from Standby, so no syllable is ever lost.)

        store.onEndUserTurn = { [weak self] in
            guard let self, self.store.hasGeminiKey else { return }
            self.coreBridge.endUserTurn()
        }

        store.onResetFlowerPosition = { [weak self] in
            guard let self else { return }
            self.stageController.resetPosition(store: self.store)
        }

        store.onTestScreenCapture = { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                self.store.screenTestStatusMessage = "Testing ScreenCaptureKit..."
                let mgr = ScreenCaptureManager()
                do {
                    let jpeg = try await mgr.captureMainDisplayJPEGData()
                    self.store.refreshPermissions()
                    self.store.screenTestStatusMessage = "Screen Capture OK (\(jpeg.count / 1024) KB JPEG captured in memory)"
                } catch {
                    self.store.refreshPermissions()
                    self.store.screenTestStatusMessage = "Screen Capture Denied/Error: \(error.localizedDescription)"
                }
            }
        }

        store.onEnsureMicRunningForMeter = { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                self.store.refreshPermissions()
                if self.store.micPermission.isGranted && !self.store.isMicMuted {
                    self.audioManager.startMicCapture()
                    if self.store.wakeWordEnabled && self.store.phase == .idle && self.store.speechPermission.isGranted {
                        await self.wakeWordRecognizer.start()
                    }
                }
            }
        }

        store.onSettingsClosed = { [weak self] in
            guard let self else { return }
            if self.store.phase == .idle && (!self.store.wakeWordEnabled || self.store.isMicMuted) {
                self.audioManager.stopMicCapture()
            }
        }

        store.onStartLiveSession = { [weak self] in
            guard let self else { return }
            self.wakeWordRecognizer.stop()
            // NOTE: do NOT clearAllGates() here: summonDaisy() already cleared them and armed the wake-word-tail discard.
            // Connect immediately (no awaiting), the mic starts in parallel and speech is buffered by the core.
            self.coreBridge.startLiveSession()
            if !self.store.isMicMuted && self.store.micPermission.isGranted {
                self.audioManager.startMicCapture()
            }
        }

        store.onStopLiveSession = { [weak self] in
            guard let self else { return }
            self.audioManager.flushOutput()
            self.audioManager.clearAllGates()
            self.coreBridge.stopLiveSession()
            if self.store.wakeWordEnabled && !self.store.isMicMuted {
                Task { @MainActor in
                    await self.startDormantWakeWord()
                }
            } else if !self.store.isSettingsOpen {
                self.audioManager.stopMicCapture()
            }
        }

        store.onClearAudioGates = { [weak self] in
            self?.audioManager.flushOutput()
            self?.audioManager.clearAllGates()
        }

        store.onRecoverSession = { [weak self] in
            guard let self, self.store.phase != .idle, self.store.hasGeminiKey else { return }
            // Fresh Gemini Live session after a stuck turn -> next question works like the very first one
            self.coreBridge.startLiveSession()
        }

        store.onPreviewVoice = { [weak self] voiceId in
            self?.coreBridge.previewVoice(voiceId)
        }

        store.onRefreshMemories = { [weak self] in
            self?.coreBridge.refreshMemories()
        }

        store.onAddMemory = { [weak self] cat, text in
            self?.coreBridge.addMemory(category: cat, content: text)
        }

        store.onDeleteMemory = { [weak self] id in
            self?.coreBridge.deleteMemory(id: id)
        }

        store.onConfirmationDecision = { [weak self] reqId, approved in
            self?.coreBridge.sendConfirmationDecision(requestId: reqId, approved: approved)
        }

        store.onWakeWordToggle = { [weak self] enabled in
            guard let self else { return }
            Task { @MainActor in
                if enabled && !self.store.isMicMuted && self.store.phase == .idle {
                    await self.startDormantWakeWord()
                } else if !enabled {
                    self.wakeWordRecognizer.stop()
                    if self.store.phase == .idle {
                        self.audioManager.stopMicCapture()
                        self.store.liveMicLevel = 0.0
                    }
                }
            }
        }

        store.onMuteToggled = { [weak self] muted in
            guard let self else { return }
            Task { @MainActor in
                if muted {
                    self.wakeWordRecognizer.stop()
                    self.audioManager.stopMicCapture()
                    self.store.liveMicLevel = 0.0
                } else if self.store.wakeWordEnabled && self.store.phase == .idle {
                    await self.startDormantWakeWord()
                }
            }
        }

        store.onConfigChanged = { [weak self] in
            guard let self else { return }
            if self.store.isLiveSessionActive {
                self.coreBridge.startLiveSession()
            }
        }

        store.onSecondBrainSync = { [weak self] in
            self?.coreBridge.syncSecondBrain()
        }

        store.onSecondBrainSaveFolders = { [weak self] folders in
            self?.coreBridge.saveSecondBrainFolders(folders)
        }

        store.onWorkflowSaveConfig = { [weak self] cfg in
            self?.coreBridge.saveWorkflowConfig(cfg)
        }

        store.onWorkflowActivate = { [weak self] mode, mins in
            self?.coreBridge.activateWorkflow(mode: mode, durationMinutes: mins)
        }

        store.onWorkflowSetDuration = { [weak self] mins in
            self?.store.applyWorkflowUpdate(
                active: true,
                mode: "study",
                remainingSeconds: mins * 60,
                totalSeconds: mins * 60,
                needsDurationPicker: false,
                paused: false
            )
            self?.coreBridge.setWorkflowDuration(minutes: mins)
        }

        store.onWorkflowTogglePause = { [weak self] in
            self?.coreBridge.toggleWorkflowPause()
        }

        store.onWorkflowEnd = { [weak self] in
            self?.store.applyWorkflowUpdate(active: false, mode: nil, remainingSeconds: 0)
            self?.coreBridge.endWorkflow()
        }

        store.$workflowRemainingSeconds
            .combineLatest(store.$activeWorkflowMode)
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _ in
                self?.menuBarController.refreshTimerDisplay()
            }
            .store(in: &cancellables)
    }
}
