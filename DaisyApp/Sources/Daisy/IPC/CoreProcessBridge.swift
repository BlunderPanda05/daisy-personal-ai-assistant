import Foundation

/// Manages the lightweight Python daisy_core child process over stdin/stdout NDJSON (zero exposed TCP ports).
@MainActor
final class CoreProcessBridge {
    private var process: Process?
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    private var stderrPipe: Pipe?
    private var stdinHandle: FileHandle?
    private var stdoutHandle: FileHandle?
    private var stderrHandle: FileHandle?
    private var lineBuffer = Data()
    private let writeQueue = DispatchQueue(label: "com.vormir.daisy.ipc.write")
    private var intentionallyStopped = false
    private var crashRestartCount = 0
    /// Id of the CURRENT live session. Every session-bound event from Python carries its sid;
    /// anything from an older (dismissed / replaced) session is dropped here.
    private var liveSid: Int?
    private var sidCounter = 0

    private let store: DaisyStore
    private let audioManager: AudioEngineManager
    private let stageController: DaisyStageOverlayController
    private let automation: AXAutomationManager
    private let screenCapture = ScreenCaptureManager()

    init(
        store: DaisyStore,
        audioManager: AudioEngineManager,
        stageController: DaisyStageOverlayController,
        automation: AXAutomationManager
    ) {
        self.store = store
        self.audioManager = audioManager
        self.stageController = stageController
        self.automation = automation
    }

    func start() {
        guard process == nil else { return }
        intentionallyStopped = false

        guard let projectRoot = resolveProjectRoot() else {
            store.lastErrorMessage = "Could not locate daisy_core runtime directory."
            return
        }

        let venvPython = projectRoot.appendingPathComponent(".venv/bin/python").path
        let pythonPath = FileManager.default.fileExists(atPath: venvPython) ? venvPython : "/opt/anaconda3/bin/python3"

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: pythonPath)
        proc.arguments = ["-u", "-m", "daisy_core"]
        proc.currentDirectoryURL = projectRoot

        var env = ProcessInfo.processInfo.environment
        env["PYTHONPATH"] = projectRoot.path
        env["PYTHONUNBUFFERED"] = "1"
        if let key = KeychainStore.load(key: "GEMINI_API_KEY"), !key.isEmpty {
            env["GEMINI_API_KEY"] = key
        }
        proc.environment = env

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()

        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else { return }
            Task { @MainActor [weak self] in
                self?.consumeStdoutChunk(chunk)
            }
        }

        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if !chunk.isEmpty, let msg = String(data: chunk, encoding: .utf8) {
                Self.appendCoreStderrLog(msg)
            }
        }

        proc.terminationHandler = { [weak self] terminated in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.store.isCoreConnected = false
                self.store.isLiveSessionActive = false
                self.process = nil
                guard !self.intentionallyStopped else { return }
                Self.appendCoreStderrLog("[watchdog] daisy_core exited cleanly/unexpectedly (status \(terminated.terminationStatus))\n")
                if self.crashRestartCount < 3 {
                    self.crashRestartCount += 1
                    let attempt = self.crashRestartCount
                    Self.appendCoreStderrLog("[watchdog] Respawning daisy_core (attempt \(attempt)/3)...\n")
                    try? await Task.sleep(for: .milliseconds(900))
                    guard !self.intentionallyStopped, self.process == nil else { return }
                    self.start()
                    if self.store.phase != .idle && self.store.hasGeminiKey {
                        self.startLiveSession()
                    }
                } else {
                    self.store.lastErrorMessage = "daisy_core exited repeatedly. Open Preferences to inspect diagnostics."
                }
            }
        }

        do {
            try proc.run()
            self.process = proc
            self.stdinPipe = stdinPipe
            self.stdoutPipe = stdoutPipe
            self.stderrPipe = stderrPipe
            self.stdinHandle = stdinPipe.fileHandleForWriting
            self.stdoutHandle = stdoutPipe.fileHandleForReading
            self.stderrHandle = stderrPipe.fileHandleForReading
            store.isCoreConnected = true
        } catch {
            store.lastErrorMessage = "Failed to start daisy_core: \(error.localizedDescription)"
        }
    }

    func stop() {
        intentionallyStopped = true
        stdoutHandle?.readabilityHandler = nil
        stderrHandle?.readabilityHandler = nil
        if let proc = process, proc.isRunning {
            proc.terminate()
        }
        process = nil
        stdinPipe = nil
        stdoutPipe = nil
        stderrPipe = nil
        stdinHandle = nil
        stdoutHandle = nil
        stderrHandle = nil
        store.isCoreConnected = false
    }

    // MARK: - Commands to daisy_core
    func startLiveSession() {
        ensureRunning()
        guard let apiKey = KeychainStore.load(key: "GEMINI_API_KEY")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !apiKey.isEmpty else {
            store.activeTaskPill = "Add Gemini API key in Preferences → Brain & API"
            return
        }
        sidCounter += 1
        liveSid = sidCounter
        sendCommand([
            "cmd": "start_session",
            "sid": sidCounter,
            "api_key": apiKey,
            "model": store.geminiModel,
            "voice": store.selectedVoiceId,
            "running_apps_snapshot": automation.runningAppsSnapshot()
        ])
    }

    func sendRunningAppsUpdate(_ snapshot: [String: Any]) {
        guard process != nil else { return }
        sendCommand(["cmd": "running_apps_update", "snapshot": snapshot])
    }

    func sendAXResult(requestId: String, result: [String: Any]) {
        sendCommand(["cmd": "ax_result", "request_id": requestId, "result": result])
    }

    func sendAutomationAborted(reason: String) {
        sendCommand(["cmd": "automation_aborted", "reason": reason])
    }

    func sendLocalFastCommand(_ text: String) {
        ensureRunning()
        sendCommand(["cmd": "local_fast_command", "text": text])
    }

    func stopLiveSession() {
        liveSid = nil
        sendCommand(["cmd": "stop_session"])
    }

    func endUserTurn() {
        sendCommand(["cmd": "end_turn"])
    }

    func sendInterrupt() {
        sendCommand(["cmd": "interrupt"])
    }

    func sendAudioPCM(_ pcmData: Data) {
        guard process != nil else { return }
        // Stream continuously from Standby AND Listening so Gemini's own VAD sees the whole utterance + trailing silence
        if audioManager.isHalfDuplexGated || (store.phase != .listening && store.phase != .standby) {
            return
        }
        let b64 = pcmData.base64EncodedString()
        sendCommand(["cmd": "audio_in", "data": b64])
    }

    func sendConfirmationDecision(requestId: String, approved: Bool) {
        sendCommand([
            "cmd": "confirm_response",
            "request_id": requestId,
            "approved": approved
        ])
    }

    func previewVoice(_ voiceId: String) {
        ensureRunning()
        guard let apiKey = KeychainStore.load(key: "GEMINI_API_KEY")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !apiKey.isEmpty else {
            store.isPreviewingVoice = false
            store.previewStatusMessage = "Save your Gemini API key in Brain & API first."
            return
        }
        sendCommand([
            "cmd": "preview_voice",
            "api_key": apiKey,
            "model": store.geminiModel,
            "voice": voiceId
        ])
    }

    func refreshMemories() {
        ensureRunning()
        sendCommand(["cmd": "memory_list"])
    }

    func addMemory(category: String, content: String) {
        ensureRunning()
        sendCommand(["cmd": "memory_add", "category": category, "content": content])
    }

    func deleteMemory(id: Int) {
        ensureRunning()
        sendCommand(["cmd": "memory_delete", "id": id])
    }

    // MARK: - Second Brain & Workflow IPC
    func refreshSecondBrain() {
        ensureRunning()
        sendCommand(["cmd": "second_brain_status"])
    }

    func saveSecondBrainFolders(_ folders: [String]) {
        ensureRunning()
        sendCommand(["cmd": "second_brain_set_folders", "folders": folders])
    }

    func syncSecondBrain() {
        ensureRunning()
        store.secondBrainSyncing = true
        store.secondBrainStatusMessage = "Indexing documents..."
        sendCommand(["cmd": "second_brain_sync"])
    }

    func fetchWorkflowConfig() {
        ensureRunning()
        sendCommand(["cmd": "workflow_get_config"])
    }

    func saveWorkflowConfig(_ cfg: WorkflowConfigModel) {
        ensureRunning()
        sendCommand([
            "cmd": "workflow_save_config",
            "config": [
                "study_duration_minutes": cfg.studyDurationMinutes,
                "distraction_domains": cfg.distractionDomains,
                "study_apps": cfg.studyApps,
                "research_apps": cfg.researchApps,
                "dnd_on_shortcut": cfg.dndOnShortcut,
                "dnd_off_shortcut": cfg.dndOffShortcut,
            ]
        ])
    }

    func activateWorkflow(mode: String, durationMinutes: Int? = nil) {
        ensureRunning()
        var cmd: [String: Any] = ["cmd": "workflow_activate", "mode": mode]
        if let durationMinutes {
            cmd["duration_minutes"] = durationMinutes
        }
        sendCommand(cmd)
    }

    func setWorkflowDuration(minutes: Int) {
        ensureRunning()
        sendCommand(["cmd": "workflow_set_duration", "duration_minutes": max(1, minutes)])
    }

    func toggleWorkflowPause() {
        ensureRunning()
        sendCommand(["cmd": "workflow_toggle_pause"])
    }

    func endWorkflow() {
        ensureRunning()
        sendCommand(["cmd": "workflow_end"])
    }

    private func ensureRunning() {
        if process == nil || process?.isRunning == false {
            start()
        }
    }

    private func sendCommand(_ dict: [String: Any]) {
        guard let stdinHandle,
              let data = try? JSONSerialization.data(withJSONObject: dict) else { return }
        var line = data
        line.append(0x0A)
        let payload = line
        writeQueue.async {
            try? stdinHandle.write(contentsOf: payload)
        }
    }

    // MARK: - Incoming Events
    private func consumeStdoutChunk(_ chunk: Data) {
        lineBuffer.append(chunk)
        while let newlineRange = lineBuffer.firstRange(of: Data([0x0A])) {
            let lineData = lineBuffer.subdata(in: lineBuffer.startIndex..<newlineRange.lowerBound)
            lineBuffer.removeSubrange(lineBuffer.startIndex..<newlineRange.upperBound)
            guard !lineData.isEmpty else { continue }
            handleJSONLine(lineData)
        }
    }

    private func handleJSONLine(_ data: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else { return }

        // Drop every session-bound event that does not belong to the current live session
        let sessionBoundTypes: Set<String> = ["live_connected", "state", "audio_out", "turn_complete", "dismiss_requested", "barge_in"]
        if sessionBoundTypes.contains(type) {
            if let sid = (obj["sid"] as? NSNumber)?.intValue {
                guard let current = liveSid, sid == current else { return }
            } else if !(type == "audio_out" && store.isPreviewingVoice) {
                return
            }
            if store.phase != .idle { store.noteServerActivity() }
        }

        switch type {
        case "ready", "pong", "memories":
            if type == "ready" || type == "pong" {
                crashRestartCount = 0
            }
            if let rawItems = obj["items"] ?? obj["memories"],
               let itemsData = try? JSONSerialization.data(withJSONObject: rawItems),
               let decoded = try? JSONDecoder().decode([MemoryItem].self, from: itemsData) {
                store.memories = decoded
            }
            if let sb = obj["second_brain"] as? [String: Any] {
                applySecondBrainStats(sb, documents: nil, syncResult: nil)
            }
            if let wfCfg = obj["workflow_config"] as? [String: Any] {
                applyWorkflowConfig(wfCfg)
            }
            if let wfStatus = obj["workflow_status"] as? [String: Any] {
                store.applyWorkflowUpdate(
                    active: wfStatus["active"] as? Bool ?? false,
                    mode: wfStatus["mode"] as? String,
                    remainingSeconds: wfStatus["remaining_seconds"] as? Int ?? 0,
                    totalSeconds: wfStatus["total_seconds"] as? Int ?? 0,
                    needsDurationPicker: wfStatus["needs_duration_picker"] as? Bool ?? false,
                    paused: wfStatus["paused"] as? Bool ?? false
                )
            }

        case "second_brain_stats":
            store.secondBrainSyncing = false
            applySecondBrainStats(
                obj["stats"] as? [String: Any],
                documents: obj["documents"] as? [[String: Any]],
                syncResult: obj["sync_result"] as? [String: Any]
            )

        case "workflow_config":
            if let wfCfg = obj["config"] as? [String: Any] {
                applyWorkflowConfig(wfCfg)
            }
            if let wfStatus = obj["status"] as? [String: Any] {
                store.applyWorkflowUpdate(
                    active: wfStatus["active"] as? Bool ?? false,
                    mode: wfStatus["mode"] as? String,
                    remainingSeconds: wfStatus["remaining_seconds"] as? Int ?? 0,
                    totalSeconds: wfStatus["total_seconds"] as? Int ?? 0,
                    needsDurationPicker: wfStatus["needs_duration_picker"] as? Bool ?? false,
                    paused: wfStatus["paused"] as? Bool ?? false
                )
            }

        case "workflow_update":
            store.applyWorkflowUpdate(
                active: obj["active"] as? Bool ?? false,
                mode: obj["mode"] as? String,
                remainingSeconds: obj["remaining_seconds"] as? Int ?? 0,
                totalSeconds: obj["total_seconds"] as? Int ?? 0,
                needsDurationPicker: obj["needs_duration_picker"] as? Bool ?? false,
                paused: obj["paused"] as? Bool ?? false
            )

        case "live_connected":
            if let live = obj["live"] as? Bool {
                store.isLiveSessionActive = live
            }

        case "state":
            // After dismiss the store is .idle: a late/stale state event must never revive it
            guard store.phase != .idle else { break }
            if let phaseRaw = obj["phase"] as? String,
               let newPhase = AssistantPhase(rawValue: phaseRaw) {
                switch newPhase {
                case .speaking:
                    if store.phase != .confirming {
                        audioManager.setSpeakingGate(true)
                        store.phase = .speaking
                    }
                case .thinking:
                    if store.phase != .confirming {
                        store.phase = .thinking
                    }
                case .listening:
                    store.handleServerSpeechDetected()
                case .standby:
                    if store.phase == .thinking {
                        store.phase = .standby
                    }
                case .idle:
                    store.dismissDaisy()
                case .confirming:
                    break
                }
            }
            if store.phase != .idle && obj.keys.contains("status") {
                store.activeTaskPill = obj["status"] as? String
            }
            if let live = obj["live"] as? Bool {
                store.isLiveSessionActive = live
            }

        case "audio_out":
            guard store.phase != .idle || store.isPreviewingVoice else { break }
            if let b64 = obj["data"] as? String,
               let pcm = Data(base64Encoded: b64) {
                audioManager.enqueueOutputPCM24k(pcm)
            }

        case "turn_complete":
            guard store.phase != .idle else { break }
            store.resetVAD()
            // Always completes the turn: with audio -> after playback drains; with NO audio -> immediately.
            audioManager.markTurnComplete()

        case "dismiss_requested":
            guard store.phase != .idle else { break }
            store.pendingVerbalDismiss = true
            // Normally dismisses when the sign-off finishes playing; this is only the fallback.
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(10))
                if self.store.pendingVerbalDismiss && self.store.phase != .idle {
                    self.store.dismissDaisy()
                }
            }

        case "barge_in":
            guard store.phase != .idle else { break }
            audioManager.flushOutput()
            store.phase = .listening

        case "capture_screen":
            let reqId = obj["request_id"] as? String ?? ""
            Task { @MainActor in
                self.stageController.setHiddenForScreenCapture(true)
                try? await Task.sleep(for: .milliseconds(55))
                defer {
                    self.stageController.setHiddenForScreenCapture(false)
                }
                do {
                    let payload = try await self.screenCapture.captureMainDisplayWithOCR()
                    let b64 = payload.jpegData.base64EncodedString()
                    self.sendCommand([
                        "cmd": "screen_captured",
                        "request_id": reqId,
                        "image_b64": b64,
                        "ocr_text": payload.ocrText
                    ])
                } catch {
                    self.sendCommand([
                        "cmd": "screen_captured",
                        "request_id": reqId,
                        "error": "Screen capture failed (ensure Screen Recording permission is granted for Daisy): \(error.localizedDescription)"
                    ])
                }
            }

        case "confirm_request":
            let reqId = obj["request_id"] as? String ?? ""
            let title = obj["title"] as? String ?? "Confirm Action"
            let summary = obj["summary"] as? String ?? ""
            let targets = obj["targets"] as? [String] ?? []
            let riskNote = obj["risk_note"] as? String ?? ""
            store.pendingConfirmation = PendingConfirmation(
                requestId: reqId,
                title: title,
                actionSummary: summary,
                affectedTargets: targets,
                riskNote: riskNote
            )
            store.phase = .confirming

        case "preview_done":
            store.isPreviewingVoice = false
            let ok = obj["ok"] as? Bool ?? false
            let voice = obj["voice"] as? String ?? store.selectedVoiceId
            if ok {
                store.previewStatusMessage = "Preview finished (\(voice))."
            } else {
                let err = obj["error"] as? String ?? "Preview failed."
                store.previewStatusMessage = "Preview error: \(err)"
            }

        case "error":
            let msg = obj["message"] as? String ?? "Unknown core error"
            store.secondBrainSyncing = false
            store.lastErrorMessage = msg
            store.activeTaskPill = msg

        case "ax_list_apps":
            let reqId = obj["request_id"] as? String ?? ""
            sendAXResult(requestId: reqId, result: automation.runningAppsSnapshot())

        case "ax_quit_app":
            let reqId = obj["request_id"] as? String ?? ""
            let appName = obj["app_name"] as? String ?? ""
            let bundleId = obj["bundle_id"] as? String ?? ""
            let pid = obj["pid"] as? Int ?? 0
            let force = obj["force"] as? Bool ?? false
            let res = automation.quitApp(appName: appName, bundleId: bundleId, pid: pid, force: force)
            sendAXResult(requestId: reqId, result: res)

        case "ax_inspect":
            let reqId = obj["request_id"] as? String ?? ""
            let appName = obj["app_name"] as? String ?? ""
            let maxEls = obj["max_elements"] as? Int ?? 80
            let res = automation.inspectAXTree(appName: appName, maxElements: maxEls)
            sendAXResult(requestId: reqId, result: res)

        case "ax_act":
            let reqId = obj["request_id"] as? String ?? ""
            let res = automation.executeAction(payload: obj)
            sendAXResult(requestId: reqId, result: res)

        case "fast_path_done":
            if let hint = obj["reply_hint"] as? String, !hint.isEmpty, store.phase != .idle {
                store.activeTaskPill = hint
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(1.8))
                    if self.store.activeTaskPill == hint {
                        self.store.activeTaskPill = nil
                    }
                }
            }

        default:
            break
        }
    }

    private func applySecondBrainStats(
        _ stats: [String: Any]?,
        documents: [[String: Any]]?,
        syncResult: [String: Any]?
    ) {
        if let stats {
            if let folders = stats["folders"] as? [String] {
                store.secondBrainFolders = folders
            }
            if let docs = stats["documents_count"] as? Int {
                store.secondBrainDocsCount = docs
            }
            if let pages = stats["pages_count"] as? Int {
                store.secondBrainPagesCount = pages
            }
            if let sz = stats["db_size_mb"] as? Double {
                store.secondBrainSizeMB = sz
            } else if let szNum = stats["db_size_mb"] as? NSNumber {
                store.secondBrainSizeMB = szNum.doubleValue
            }
        }
        if let documents {
            store.secondBrainDocuments = documents.compactMap { row in
                guard let id = row["id"] as? Int,
                      let path = row["path"] as? String,
                      let filename = row["filename"] as? String else { return nil }
                let pageCount = row["page_count"] as? Int ?? 0
                let indexedAt = (row["indexed_at"] as? NSNumber)?.doubleValue ?? 0.0
                return IndexedDocItem(id: id, path: path, filename: filename, pageCount: pageCount, indexedAt: indexedAt)
            }
        }
        if let syncResult {
            let indexed = syncResult["indexed_files"] as? Int ?? 0
            let removed = syncResult["removed_files"] as? Int ?? 0
            let total = syncResult["total_documents"] as? Int ?? store.secondBrainDocsCount
            store.secondBrainStatusMessage = "Synced \(total) docs (\(indexed) updated, \(removed) removed)."
        }
    }

    private func applyWorkflowConfig(_ cfg: [String: Any]) {
        var model = store.workflowConfig
        if let mins = cfg["study_duration_minutes"] as? Int {
            model.studyDurationMinutes = max(5, mins)
        }
        if let domains = cfg["distraction_domains"] as? [String] {
            model.distractionDomains = domains
        }
        if let apps = cfg["study_apps"] as? [String] {
            model.studyApps = apps
        }
        if let apps = cfg["research_apps"] as? [String] {
            model.researchApps = apps
        }
        if let s = cfg["dnd_on_shortcut"] as? String {
            model.dndOnShortcut = s
        }
        if let s = cfg["dnd_off_shortcut"] as? String {
            model.dndOffShortcut = s
        }
        store.workflowConfig = model
    }

    private func resolveProjectRoot() -> URL? {
        if let configured = Bundle.main.object(forInfoDictionaryKey: "DaisyProjectRoot") as? String {
            let url = URL(fileURLWithPath: configured)
            if FileManager.default.fileExists(atPath: url.appendingPathComponent("daisy_core").path) {
                return url
            }
        }
        let bundleParent = Bundle.main.bundleURL.deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: bundleParent.appendingPathComponent("daisy_core").path) {
            return bundleParent
        }
        return nil
    }

    private nonisolated static func appendCoreStderrLog(_ msg: String) {
        let logDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Daisy")
        try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let logFile = logDir.appendingPathComponent("core_stderr.log")
        guard let data = msg.data(using: .utf8) else { return }
        if FileManager.default.fileExists(atPath: logFile.path),
           let fh = try? FileHandle(forWritingTo: logFile) {
            _ = try? fh.seekToEnd()
            try? fh.write(contentsOf: data)
            try? fh.close()
        } else {
            try? data.write(to: logFile)
        }
    }
}
