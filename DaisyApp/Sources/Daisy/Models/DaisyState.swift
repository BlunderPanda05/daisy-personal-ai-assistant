import AppKit
import AVFoundation
import CoreGraphics
import Foundation
import Speech
import SwiftUI

/// Visual and operational states of Daisy.
enum AssistantPhase: String, CaseIterable, Identifiable {
    case idle
    case standby
    case listening
    case thinking
    case speaking
    case confirming

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .idle: return "Dormant"
        case .standby: return "Standby (White/Silver)"
        case .listening: return "Listening (Midnight Blue)"
        case .thinking: return "Thinking (Rose Pink)"
        case .speaking: return "Speaking (Molten Gold)"
        case .confirming: return "Confirmation Gate"
        }
    }

    var shaderIndex: Float {
        switch self {
        case .idle: return 0
        case .standby: return 1
        case .listening: return 2
        case .thinking: return 3
        case .speaking: return 4
        case .confirming: return 3
        }
    }
}

enum PermissionState: String {
    case granted = "Granted"
    case denied = "Denied"
    case notDetermined = "Needs Permission"

    var isGranted: Bool { self == .granted }
}

/// Verified Gemini Live API female voice presets curated for Daisy.
struct VoicePreset: Identifiable, Hashable {
    let id: String
    let name: String
    let tagline: String
    let description: String

    static let presets: [VoicePreset] = [
        VoicePreset(
            id: "Leda",
            name: "Leda",
            tagline: "Expressive & Natural (Default)",
            description: "Fluid, articulate, warm feminine delivery tuned for natural Kolkata Bengali."
        ),
        VoicePreset(
            id: "Sulafat",
            name: "Sulafat",
            tagline: "Warm & Melodic",
            description: "Rich, soothing, soft acoustic warmth."
        ),
        VoicePreset(
            id: "Despina",
            name: "Despina",
            tagline: "Smooth & Calm",
            description: "Gentle, fluid, even-paced middle register."
        ),
        VoicePreset(
            id: "Aoede",
            name: "Aoede",
            tagline: "Breezy & Light",
            description: "Relaxed, natural, effortless cadence."
        ),
        VoicePreset(
            id: "Zephyr",
            name: "Zephyr",
            tagline: "Crisp & Clear",
            description: "Bright, crisp clarity for fast answers."
        ),
        VoicePreset(
            id: "Kore",
            name: "Kore",
            tagline: "Poised & Grounded",
            description: "Composed, focused, sharp delivery."
        )
    ]
}

struct MemoryItem: Identifiable, Equatable, Codable {
    let id: Int
    let category: String
    let content: String
    let createdAt: String

    enum CodingKeys: String, CodingKey {
        case id, category, content
        case createdAt = "created_at"
    }
}

struct IndexedDocItem: Identifiable, Equatable {
    let id: Int
    let path: String
    let filename: String
    let pageCount: Int
    let indexedAt: Double
}

struct WorkflowConfigModel: Equatable {
    var studyDurationMinutes: Int = 45
    var distractionDomains: [String] = ["youtube.com", "reddit.com", "instagram.com", "x.com", "twitter.com", "netflix.com"]
    var studyApps: [String] = []
    var researchApps: [String] = ["Google Chrome"]
    var dndOnShortcut: String = "Focus On"
    var dndOffShortcut: String = "Focus Off"
}

struct PendingConfirmation: Identifiable, Equatable {
    let id = UUID()
    let requestId: String
    let title: String
    let actionSummary: String
    let affectedTargets: [String]
    let riskNote: String
}

/// Central observable store driving Daisy's 60fps 8-Petal Hollow Flower HUD, VAD, Audio, Tools & Memory.
@MainActor
final class DaisyStore: ObservableObject {
    static let shared = DaisyStore()

    // MARK: - Live Visual State
    @Published var phase: AssistantPhase = .idle {
        didSet {
            guard phase != oldValue else { return }
            if phase == .thinking {
                lastServerActivityAt = CFAbsoluteTimeGetCurrent()
                startThinkingWatchdog()
            } else {
                stopThinkingWatchdog()
            }
            if phase == .listening {
                listeningStartedAt = CFAbsoluteTimeGetCurrent()
            }
            if phase == .speaking {
                playbackStartedAt = CFAbsoluteTimeGetCurrent()
                bargeInFrameCount = 0
            }
        }
    }
    @Published var activeTaskPill: String? = nil
    @Published var audioLevel: Float = 0.0
    @Published var liveMicLevel: Float = 0.0
    @Published var pendingConfirmation: PendingConfirmation? = nil
    @Published var pendingVerbalDismiss: Bool = false

    // MARK: - Live TCC Permission Diagnostics
    @Published var micPermission: PermissionState = .notDetermined
    @Published var speechPermission: PermissionState = .notDetermined
    @Published var screenPermission: PermissionState = .notDetermined
    @Published var axPermission: PermissionState = .notDetermined
    @Published var cameraPermission: PermissionState = .notDetermined
    @Published var enrolledVoiceCount: Int = 0
    @Published var enrolledFaceCount: Int = 0
    @Published var biometricStatusMessage: String? = nil
    @Published var isEnrollingBiometric: Bool = false
    @Published var hotkeyStatusText: String = "Initializing..."
    @Published var wakeWordStatusText: String = "Off"
    @Published var killSwitchStatusText: String = "Checking..."

    // MARK: - Connection & Voice Preview
    @Published var isCoreConnected: Bool = false
    @Published var isLiveSessionActive: Bool = false
    @Published var isPreviewingVoice: Bool = false
    @Published var previewStatusMessage: String? = nil
    @Published var screenTestStatusMessage: String? = nil
    @Published var lastErrorMessage: String? = nil

    // MARK: - Memory Store
    @Published var memories: [MemoryItem] = []

    // MARK: - Second Brain Knowledge Index
    @Published var secondBrainFolders: [String] = []
    @Published var secondBrainDocsCount: Int = 0
    @Published var secondBrainPagesCount: Int = 0
    @Published var secondBrainSizeMB: Double = 0.0
    @Published var secondBrainSyncing: Bool = false
    @Published var secondBrainStatusMessage: String? = nil
    @Published var secondBrainDocuments: [IndexedDocItem] = []

    // MARK: - Workflow Modes & Focus Timer
    @Published var activeWorkflowMode: String? = nil
    @Published var workflowRemainingSeconds: Int = 0
    @Published var workflowTotalSeconds: Int = 0
    @Published var workflowNeedsDurationPicker: Bool = false
    @Published var workflowPaused: Bool = false
    @Published var workflowConfig: WorkflowConfigModel = WorkflowConfigModel()
    private var workflowCountdownTimer: Timer?

    var isStudyTimerVisible: Bool {
        activeWorkflowMode == "study"
    }

    var workflowProgress: Double {
        guard workflowTotalSeconds > 0 else { return 0.0 }
        return min(1.0, max(0.0, Double(workflowRemainingSeconds) / Double(workflowTotalSeconds)))
    }

    // MARK: - Privacy & Activation
    @Published var isMicMuted: Bool = false
    @Published var isSettingsOpen: Bool = false
    @AppStorage("daisy.biometricLockEnabled") var biometricLockEnabled: Bool = false

    // MARK: - Appearance Customization (Persisted)
    @AppStorage("daisy.flowerDiameter") var flowerSize: Double = 158.0
    @AppStorage("daisy.logoOpacity") var logoOpacity: Double = 0.92
    @AppStorage("daisy.edgeGlowIntensity") var edgeGlowIntensity: Double = 0.84
    @AppStorage("daisy.mistDimming") var mistOpacity: Double = 0.24
    @AppStorage("daisy.compactCornerMode") var compactCornerMode: Bool = false

    // MARK: - Voice, Hotkey & Model (Persisted)
    @AppStorage("daisy.voicePreset") var selectedVoiceId: String = "Leda"
    @AppStorage("daisy.wakeWordEnabled") var wakeWordEnabled: Bool = true
    @AppStorage("daisy.hotkeyPreset") var hotkeyPresetRaw: String = HotkeyPreset.optionD.rawValue
    @AppStorage("daisy.geminiModel") var geminiModel: String = "gemini-2.5-flash-native-audio-preview-12-2025"

    // MARK: - Deterministic Single-Source VAD State
    private var audioSimTimer: Timer?
    private var simPhaseAngle: Double = 0.0
    private var hasHeardUserTurn: Bool = false
    private var silenceStartedAt: CFAbsoluteTime? = nil
    private var vadSuppressedUntil: CFAbsoluteTime = 0.0

    var hotkeyPreset: HotkeyPreset {
        get { HotkeyPreset(rawValue: hotkeyPresetRaw) ?? .optionD }
        set {
            hotkeyPresetRaw = newValue.rawValue
            GlobalHotkeyManager.shared.register(preset: newValue)
        }
    }

    var activeVoicePreset: VoicePreset {
        VoicePreset.presets.first { $0.id == selectedVoiceId } ?? VoicePreset.presets[0]
    }

    private var geminiKeyCache: (value: Bool, at: CFAbsoluteTime) = (false, 0.0)

    var hasGeminiKey: Bool {
        let now = CFAbsoluteTimeGetCurrent()
        if now - geminiKeyCache.at < 2.0 { return geminiKeyCache.value }
        let v = !(KeychainStore.load(key: "GEMINI_API_KEY") ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        geminiKeyCache = (v, now)
        return v
    }

    var missingRequiredPermissions: Bool {
        !micPermission.isGranted || (wakeWordEnabled && !speechPermission.isGranted)
    }

    // Hooks wired by AppDelegate
    var onStartLiveSession: (() -> Void)?
    var onStopLiveSession: (() -> Void)?
    var onPreviewVoice: ((String) -> Void)?
    var onRefreshMemories: (() -> Void)?
    var onDeleteMemory: ((Int) -> Void)?
    var onAddMemory: ((String, String) -> Void)?
    var onConfigChanged: (() -> Void)?
    var onWakeWordToggle: ((Bool) -> Void)?
    var onMuteToggled: ((Bool) -> Void)?
    var onConfirmationDecision: ((String, Bool) -> Void)?
    var onEnsureMicRunningForMeter: (() -> Void)?
    var onSettingsClosed: (() -> Void)?
    var onResetFlowerPosition: (() -> Void)?
    var onTestScreenCapture: (() -> Void)?
    var onSecondBrainSync: (() -> Void)?
    var onSecondBrainSaveFolders: (([String]) -> Void)?
    var onWorkflowSaveConfig: ((WorkflowConfigModel) -> Void)?
    var onWorkflowActivate: ((String, Int?) -> Void)?
    var onWorkflowSetDuration: ((Int) -> Void)?
    var onWorkflowTogglePause: (() -> Void)?
    var onWorkflowEnd: (() -> Void)?
    var onClearAudioGates: (() -> Void)?
    var onDiscardInitialAudio: ((TimeInterval) -> Void)?
    var onStartUserTurn: (() -> Void)?
    var onEndUserTurn: (() -> Void)?
    var onInterruptSpeaking: (() -> Void)?
    var onRecoverSession: (() -> Void)?

    var formattedWorkflowTimer: String {
        guard workflowRemainingSeconds > 0 else { return "00:00" }
        let hrs = workflowRemainingSeconds / 3600
        let mins = (workflowRemainingSeconds % 3600) / 60
        let secs = workflowRemainingSeconds % 60
        if hrs > 0 {
            return String(format: "%d:%02d:%02d", hrs, mins, secs)
        }
        return String(format: "%02d:%02d", mins, secs)
    }

    func applyWorkflowUpdate(
        active: Bool,
        mode: String?,
        remainingSeconds: Int,
        totalSeconds: Int = 0,
        needsDurationPicker: Bool = false,
        paused: Bool = false
    ) {
        if active, let mode {
            activeWorkflowMode = mode
            workflowNeedsDurationPicker = needsDurationPicker
            workflowPaused = paused
            workflowRemainingSeconds = max(0, remainingSeconds)
            if totalSeconds > 0 {
                workflowTotalSeconds = totalSeconds
            } else if remainingSeconds > workflowTotalSeconds {
                workflowTotalSeconds = remainingSeconds
            }
            if !needsDurationPicker && !paused && workflowRemainingSeconds > 0 {
                startWorkflowCountdownTimer()
            } else {
                stopWorkflowCountdownTimer()
            }
        } else {
            activeWorkflowMode = nil
            workflowRemainingSeconds = 0
            workflowTotalSeconds = 0
            workflowNeedsDurationPicker = false
            workflowPaused = false
            stopWorkflowCountdownTimer()
        }
    }

    private func startWorkflowCountdownTimer() {
        workflowCountdownTimer?.invalidate()
        guard workflowRemainingSeconds > 0 && !workflowPaused && !workflowNeedsDurationPicker else { return }
        workflowCountdownTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard !self.workflowPaused else { return }
                if self.workflowRemainingSeconds > 0 {
                    self.workflowRemainingSeconds -= 1
                }
                if self.workflowRemainingSeconds <= 0 {
                    self.stopWorkflowCountdownTimer()
                    if self.activeWorkflowMode == "study" {
                        self.onWorkflowEnd?()
                    }
                }
            }
        }
    }

    private func stopWorkflowCountdownTimer() {
        workflowCountdownTimer?.invalidate()
        workflowCountdownTimer = nil
    }

    private init() {
        refreshPermissions()
    }

    // MARK: - Permissions
    func refreshPermissions() {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: micPermission = .granted
        case .denied, .restricted: micPermission = .denied
        case .notDetermined: micPermission = .notDetermined
        @unknown default: micPermission = .notDetermined
        }

        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: speechPermission = .granted
        case .denied, .restricted: speechPermission = .denied
        case .notDetermined: speechPermission = .notDetermined
        @unknown default: speechPermission = .notDetermined
        }

        screenPermission = CGPreflightScreenCaptureAccess() ? .granted : .denied
        axPermission = AXIsProcessTrusted() ? .granted : .denied

        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: cameraPermission = .granted
        case .denied, .restricted: cameraPermission = .denied
        case .notDetermined: cameraPermission = .notDetermined
        @unknown default: cameraPermission = .notDetermined
        }

        refreshBiometricSummary()
    }

    func refreshBiometricSummary() {
        enrolledVoiceCount = VoiceFaceAuthManager.shared.enrolledVoiceCount
        enrolledFaceCount = VoiceFaceAuthManager.shared.enrolledFaceCount
    }

    func requestCameraPermission() {
        if cameraPermission == .denied {
            openPrivacyPane("Privacy_Camera")
            return
        }
        Task { @MainActor in
            _ = await VoiceFaceAuthManager.shared.ensureCameraPermission()
            refreshPermissions()
        }
    }

    func requestAccessibilityPermission() {
        let granted = AXAutomationManager.requestAccessibilityPrompt()
        refreshPermissions()
        if !granted {
            openPrivacyPane("Privacy_Accessibility")
        }
    }

    func requestMicrophonePermission() {
        if micPermission == .denied {
            openPrivacyPane("Privacy_Microphone")
            return
        }
        Task { @MainActor in
            _ = await AVCaptureDevice.requestAccess(for: .audio)
            refreshPermissions()
            if micPermission.isGranted {
                onEnsureMicRunningForMeter?()
            }
        }
    }

    func requestSpeechPermission() {
        if speechPermission == .denied {
            openPrivacyPane("Privacy_SpeechRecognition")
            return
        }
        SFSpeechRecognizer.requestAuthorization { _ in
            Task { @MainActor in
                self.refreshPermissions()
                if self.speechPermission.isGranted && self.wakeWordEnabled {
                    self.onWakeWordToggle?(true)
                }
            }
        }
    }

    func requestScreenPermission() {
        let ok = CGRequestScreenCaptureAccess()
        refreshPermissions()
        if !ok {
            openPrivacyPane("Privacy_ScreenCapture")
        }
    }

    func openPrivacyPane(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - State Transitions
    func toggleActivation() {
        if isMicMuted && phase == .idle {
            activeTaskPill = "Microphone muted"
            return
        }
        switch phase {
        case .idle:
            summonDaisy()
        case .standby, .listening, .thinking, .speaking:
            dismissDaisy()
        case .confirming:
            cancelPendingConfirmation()
        }
    }

    /// - Parameter fromWakeWord: when true, a short tail of the "Hey Daisy" audio is discarded so it can't trigger phantom states.
    func summonDaisy(fromWakeWord: Bool = false) {
        stopDemoAudioPulse()
        refreshPermissions()
        pendingConfirmation = nil
        pendingVerbalDismiss = false
        lastErrorMessage = nil
        activeTaskPill = nil
        let discard: TimeInterval = fromWakeWord ? 0.55 : 0.15
        onClearAudioGates?()
        onDiscardInitialAudio?(discard)
        resetVAD()
        suppressVAD(for: discard)
        phase = .standby

        if !micPermission.isGranted {
            activeTaskPill = "Grant Microphone permission in Preferences"
            return
        }

        if hasGeminiKey {
            onStartLiveSession?()
        } else {
            activeTaskPill = "Add Gemini API Key in Preferences → Brain & API"
            startDemoAudioPulse(base: 0.12, variance: 0.08)
        }
    }

    func dismissDaisy() {
        stopDemoAudioPulse()
        stopThinkingWatchdog()
        if let pending = pendingConfirmation {
            onConfirmationDecision?(pending.requestId, false)
        }
        onStopLiveSession?()
        pendingConfirmation = nil
        pendingVerbalDismiss = false
        isLiveSessionActive = false
        resetVAD()
        phase = .idle
        activeTaskPill = nil
        audioLevel = 0.0
    }

    func resetVAD() {
        silenceStartedAt = nil
        hasHeardUserTurn = false
        speechFrameCount = 0
    }

    func suppressVAD(for seconds: TimeInterval) {
        vadSuppressedUntil = max(vadSuppressedUntil, CFAbsoluteTimeGetCurrent() + seconds)
        silenceStartedAt = nil
        speechFrameCount = 0
    }

    // MARK: - Deterministic VAD + server-driven transitions
    private var noiseFloor: Float = 0.004
    private var speechFrameCount: Int = 0
    private var bargeInFrameCount: Int = 0
    private var playbackStartedAt: CFAbsoluteTime = 0.0
    private var lastServerActivityAt: CFAbsoluteTime = 0.0
    private var listeningStartedAt: CFAbsoluteTime = 0.0
    private var thinkingWatchdog: Timer?

    /// Standby(White) --speech--> Listening(Blue) --silence--> Thinking(Pink + end_turn)
    /// --> Speaking(Gold) --playback really drained--> Standby(White).
    /// Thresholds adapt to the room noise floor (the Mac mic array is very quiet), and the server can also
    /// flip White -> Blue through `handleServerSpeechDetected()` if the local VAD is ever too deaf.
    func handleMicLevelSample(_ rms: Float) {
        liveMicLevel = rms
        let now = CFAbsoluteTimeGetCurrent()
        if now < vadSuppressedUntil {
            silenceStartedAt = nil
            speechFrameCount = 0
            return
        }
        guard phase == .standby || phase == .listening else { return }

        let speechThreshold = max(0.030, noiseFloor * 7.0)
        let silenceThreshold = max(0.016, noiseFloor * 3.5)

        if phase == .standby {
            audioLevel = rms * 0.25
            if rms >= speechThreshold {
                speechFrameCount += 1
                // two consecutive frames (~85ms) so a single keyboard click can't start a turn
                if speechFrameCount >= 2 {
                    silenceStartedAt = nil
                    hasHeardUserTurn = true
                    speechFrameCount = 0
                    phase = .listening
                    audioLevel = rms
                }
            } else {
                speechFrameCount = 0
                noiseFloor = min(0.012, max(0.002, noiseFloor * 0.985 + rms * 0.015))
            }
        } else if phase == .listening {
            audioLevel = rms
            if rms < silenceThreshold {
                if silenceStartedAt == nil {
                    silenceStartedAt = now
                }
                if hasHeardUserTurn, let silStart = silenceStartedAt, (now - silStart) >= 0.56 {
                    endUserTurnLocally()
                }
            } else {
                silenceStartedAt = nil
                hasHeardUserTurn = true
            }
            if now - listeningStartedAt > 30.0 {
                endUserTurnLocally()
            }
        }
    }

    private func endUserTurnLocally() {
        resetVAD()
        phase = .thinking
        audioLevel = 0.18
        onEndUserTurn?()
    }

    /// Server heard the user (input transcription) -> go Blue even if local VAD missed it.
    func handleServerSpeechDetected() {
        guard phase == .standby, CFAbsoluteTimeGetCurrent() >= vadSuppressedUntil else { return }
        silenceStartedAt = nil
        hasHeardUserTurn = true
        speechFrameCount = 0
        listeningStartedAt = CFAbsoluteTimeGetCurrent()
        phase = .listening
        audioLevel = max(audioLevel, 0.30)
    }

    /// Any valid event from the live session (state / audio / heartbeat) proves the turn is alive.
    func noteServerActivity() {
        lastServerActivityAt = CFAbsoluteTimeGetCurrent()
    }

    /// Called when playback is really finished (or the turn completed with no audio at all).
    func handlePlaybackFinished() {
        guard phase != .idle else { return }
        resetVAD()
        suppressVAD(for: 0.30)
        if pendingVerbalDismiss {
            dismissDaisy()
            return
        }
        if phase == .speaking || phase == .thinking {
            phase = .standby
            activeTaskPill = nil
            audioLevel = 0.08
        }
    }

    func handlePlaybackLevelSample(_ rms: Float) {
        if phase == .speaking {
            audioLevel = rms
        }
    }

    /// Safe voice barge-in during playback: dual-envelope threshold requires user speech well above live speaker output for ~200ms.
    func handleBargeInLevelSample(_ rms: Float) {
        guard phase == .speaking, !isMicMuted else {
            bargeInFrameCount = 0
            return
        }
        let now = CFAbsoluteTimeGetCurrent()
        // Ignore the first 350ms attack transient of Daisy starting to speak
        guard (now - playbackStartedAt) >= 0.35 else {
            bargeInFrameCount = 0
            return
        }
        // Require either loud speech over speaker bleed OR clear speech during a brief pause in Daisy's voice
        let bargeThreshold: Float = audioLevel > 0.08 ? max(0.34, min(0.82, audioLevel * 1.15)) : 0.22
        if rms >= bargeThreshold {
            bargeInFrameCount += 1
            if bargeInFrameCount >= 2 {
                triggerBargeInInterrupt()
            }
        } else {
            bargeInFrameCount = 0
        }
    }

    /// Immediately halts Daisy's speech output (from voice barge-in or single Esc) and enters Listening (Blue).
    func triggerBargeInInterrupt() {
        guard phase == .speaking else { return }
        bargeInFrameCount = 0
        resetVAD()
        vadSuppressedUntil = 0.0
        hasHeardUserTurn = true
        listeningStartedAt = CFAbsoluteTimeGetCurrent()
        phase = .listening
        audioLevel = 0.28
        activeTaskPill = nil
        onInterruptSpeaking?()
    }

    // MARK: - Stuck-turn watchdog (Pink can never spin forever)
    private func startThinkingWatchdog() {
        thinkingWatchdog?.invalidate()
        thinkingWatchdog = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.checkThinkingWatchdog()
            }
        }
    }

    private func stopThinkingWatchdog() {
        thinkingWatchdog?.invalidate()
        thinkingWatchdog = nil
    }

    private func checkThinkingWatchdog() {
        guard phase == .thinking, pendingConfirmation == nil, audioSimTimer == nil else { return }
        if CFAbsoluteTimeGetCurrent() - lastServerActivityAt > 14.0 {
            recoverFromStuckTurn()
        }
    }

    private func recoverFromStuckTurn() {
        stopThinkingWatchdog()
        onClearAudioGates?()
        resetVAD()
        suppressVAD(for: 0.30)
        phase = .standby
        audioLevel = 0.08
        activeTaskPill = "Didn't catch that — please say it again"
        if hasGeminiKey {
            onRecoverSession?()
        }
    }

    func previewVoice(_ voiceId: String) {
        guard hasGeminiKey else {
            previewStatusMessage = "Please save your Gemini API key in Brain & API first."
            return
        }
        isPreviewingVoice = true
        previewStatusMessage = "Connecting to preview \(voiceId)..."
        onPreviewVoice?(voiceId)
    }

    func previewPhase(_ target: AssistantPhase) {
        stopDemoAudioPulse()
        switch target {
        case .idle:
            dismissDaisy()
        case .standby:
            pendingConfirmation = nil
            activeTaskPill = nil
            phase = .standby
            startDemoAudioPulse(base: 0.12, variance: 0.08)
        case .listening:
            pendingConfirmation = nil
            activeTaskPill = nil
            phase = .listening
            startDemoAudioPulse(base: 0.45, variance: 0.34)
        case .thinking:
            pendingConfirmation = nil
            activeTaskPill = "Analyzing screen..."
            phase = .thinking
            startDemoAudioPulse(base: 0.24, variance: 0.14)
        case .speaking:
            pendingConfirmation = nil
            activeTaskPill = nil
            phase = .speaking
            startDemoAudioPulse(base: 0.52, variance: 0.40)
        case .confirming:
            activeTaskPill = nil
            phase = .confirming
            pendingConfirmation = PendingConfirmation(
                requestId: "preview",
                title: "Move 14 Old Installers to Trash?",
                actionSummary: "Daisy wants to move 14 .dmg and .pkg files from ~/Downloads to macOS Trash (recoverable).",
                affectedTargets: [
                    "~/Downloads/Docker-4.36.dmg (612 MB)",
                    "~/Downloads/Slack-4.41.dmg (194 MB)",
                    "~/Downloads/ZoomInstallerFull.pkg (148 MB)"
                ],
                riskNote: "Files are moved safely to Trash, never permanently erased."
            )
            startDemoAudioPulse(base: 0.15, variance: 0.06)
        }
    }

    func confirmPendingAction() {
        guard let pending = pendingConfirmation else { return }
        pendingConfirmation = nil
        if pending.requestId == "preview" {
            phase = .speaking
            activeTaskPill = "Moved safely to Trash"
            startDemoAudioPulse(base: 0.44, variance: 0.32)
            return
        }
        phase = .thinking
        activeTaskPill = "Executing confirmed action..."
        onConfirmationDecision?(pending.requestId, true)
    }

    func cancelPendingConfirmation() {
        guard let pending = pendingConfirmation else { return }
        pendingConfirmation = nil
        if pending.requestId != "preview" {
            onConfirmationDecision?(pending.requestId, false)
            resetVAD()
            phase = .standby
            activeTaskPill = nil
        } else {
            dismissDaisy()
        }
    }

    func toggleMute() {
        isMicMuted.toggle()
        onMuteToggled?(isMicMuted)
        if isMicMuted && phase != .idle {
            dismissDaisy()
        }
    }

    private func startDemoAudioPulse(base: Double, variance: Double) {
        stopDemoAudioPulse()
        audioSimTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.simPhaseAngle += 0.13
                let wave = sin(self.simPhaseAngle) * 0.5 + cos(self.simPhaseAngle * 2.15) * 0.35
                let level = max(0.0, min(1.0, base + wave * variance))
                self.audioLevel = Float(level)
            }
        }
    }

    private func stopDemoAudioPulse() {
        audioSimTimer?.invalidate()
        audioSimTimer = nil
    }
}
