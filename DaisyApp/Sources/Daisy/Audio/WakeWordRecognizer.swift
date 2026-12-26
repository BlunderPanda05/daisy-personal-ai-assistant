@preconcurrency import AVFoundation
import Foundation
@preconcurrency import Speech

/// 100% offline Apple on-device Speech Recognition keyword spotter strictly for "Hey Daisy".
final class WakeWordRecognizer: @unchecked Sendable {
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private let lock = NSLock()
    private let speechAppendQueue = DispatchQueue(label: "com.vormir.daisy.wake.append", qos: .userInitiated)
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var activeSessionId: UUID?
    private var restartTimer: Timer?
    private var isActive = false
    private var lastTriggerTime: Date = .distantPast
    private var appendedBuffers = 0

    var onWakeWordDetected: (@MainActor () -> Void)?

    private let triggerPhrases = [
        "hey daisy",
        "hey daysy",
        "hey desi",
        "hey days",
        "hey day",
        "hey daz",
        "hey dee",
        "head daisy",
        "hey dg",
        "hey dc",
        "hey dj",
        "hay daisy",
        "a daisy",
        "day see",
        "ok daisy",
        "okay daisy"
    ]

    func requestAuthorization() async -> Bool {
        let status = SFSpeechRecognizer.authorizationStatus()
        Self.appendWakeLog("Current SFSpeechRecognizer auth status: \(status.rawValue)")
        if status == .authorized { return true }
        if status == .denied || status == .restricted { return false }
        return await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { newStatus in
                Self.appendWakeLog("User responded to Speech auth prompt: \(newStatus.rawValue)")
                cont.resume(returning: newStatus == .authorized)
            }
        }
    }

    @MainActor
    func start() async {
        let alreadyActive = lock.withLock { isActive }
        guard !alreadyActive else { return }

        let granted = await requestAuthorization()
        guard granted, let recognizer else {
            await MainActor.run { DaisyStore.shared.wakeWordStatusText = "Error: Speech Permission Denied" }
            Self.appendWakeLog("WakeWord NOT started: Speech auth denied or recognizer nil.")
            return
        }
        guard recognizer.isAvailable, recognizer.supportsOnDeviceRecognition else {
            await MainActor.run { DaisyStore.shared.wakeWordStatusText = "Unavailable (onDevice=\(recognizer.supportsOnDeviceRecognition))" }
            Self.appendWakeLog("WakeWord NOT started: available=\(recognizer.isAvailable) onDevice=\(recognizer.supportsOnDeviceRecognition)")
            return
        }

        lock.withLock {
            isActive = true
            appendedBuffers = 0
        }

        beginRecognitionSession()
        restartTimer?.invalidate()
        restartTimer = Timer.scheduledTimer(withTimeInterval: 50.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.cycleTask()
            }
        }
        DaisyStore.shared.wakeWordStatusText = "Active (\"Hey Daisy\")"
        Self.appendWakeLog("WakeWord started cleanly (on-device).")
    }

    @MainActor
    func stop() {
        let wasActive = lock.withLock { () -> Bool in
            let prev = isActive
            isActive = false
            activeSessionId = nil
            return prev
        }
        restartTimer?.invalidate()
        restartTimer = nil
        teardownTask()
        DaisyStore.shared.wakeWordStatusText = DaisyStore.shared.phase == .idle ? "Paused" : "Dormant during live chat"
        if wasActive {
            Self.appendWakeLog("WakeWord stopped.")
        }
    }

    /// Safe to invoke directly from AVAudioEngine's realtime tap thread (expects 1ch 16kHz Int16).
    func appendAudioBuffer(_ buffer: AVAudioPCMBuffer) {
        let frames = Int(buffer.frameLength)
        guard frames > 0, let src = buffer.int16ChannelData?[0] else { return }

        let (req, count) = lock.withLock { () -> (SFSpeechAudioBufferRecognitionRequest?, Int) in
            guard isActive, let r = request else { return (nil, 0) }
            appendedBuffers += 1
            return (r, appendedBuffers)
        }
        guard let req else { return }

        // Copy into req.nativeAudioFormat off the audio tap thread and serialize with teardownTask()
        let fmt = req.nativeAudioFormat
        guard let copyBuf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(frames)),
              let dst = copyBuf.int16ChannelData?[0] else { return }
        copyBuf.frameLength = AVAudioFrameCount(frames)
        memcpy(dst, src, frames * MemoryLayout<Int16>.size)

        var peak: Int16 = 0
        if count == 1 || count % 150 == 0 {
            for i in stride(from: 0, to: frames, by: 4) {
                let v = src[i] == Int16.min ? Int16.max : abs(src[i])
                if v > peak { peak = v }
            }
        }

        let logPeak = peak
        speechAppendQueue.async { [weak self, weak req] in
            guard let self, let req else { return }
            let stillValid = self.lock.withLock { self.isActive && self.request === req }
            guard stillValid else { return }
            req.append(copyBuf)
            if count == 1 || count % 150 == 0 {
                Self.appendWakeLog("Appended \(count) 16kHz mono buffers to SFSpeechRecognizer (peakPCM=\(logPeak)).")
            }
        }
    }

    @MainActor
    private func cycleTask() {
        let active = lock.withLock { isActive }
        guard active else { return }
        Self.appendWakeLog("Cycling on-device recognition task...")
        teardownTask()
        Task { @MainActor [weak self] in
            // Brief settle gap prevents LocalSpeechRecognition XPC cancellation overlap from wedging the next stream
            try? await Task.sleep(for: .milliseconds(220))
            guard let self else { return }
            let stillActive = self.lock.withLock { self.isActive }
            if stillActive {
                self.beginRecognitionSession()
            }
        }
    }

    @MainActor
    private func beginRecognitionSession() {
        guard let recognizer, recognizer.isAvailable else { return }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        req.shouldReportPartialResults = true
        req.taskHint = .dictation
        req.addsPunctuation = false
        req.contextualStrings = ["Hey Daisy", "Daisy", "Hey Daysy", "Hey Desi"]

        let sessionId = UUID()
        lock.withLock {
            self.request = req
            self.activeSessionId = sessionId
        }

        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let isCurrent = self.lock.withLock { self.isActive && self.activeSessionId == sessionId }
                guard isCurrent else { return }

                if let result {
                    let spoken = result.bestTranscription.formattedString
                        .lowercased()
                        .replacingOccurrences(of: ",", with: "")
                        .replacingOccurrences(of: ".", with: "")
                    if !spoken.isEmpty {
                        Self.appendWakeLog("Partial transcript: '\(spoken)' (final=\(result.isFinal))")
                    }
                    if self.matchesWakePhrase(spoken) {
                        let now = Date()
                        if now.timeIntervalSince(self.lastTriggerTime) > 2.5 {
                            self.lastTriggerTime = now
                            Self.appendWakeLog("TRIGGERED wake word on: '\(spoken)'")
                            self.stop()
                            self.onWakeWordDetected?()
                            return
                        }
                    }
                }
                if let error {
                    Self.appendWakeLog("Task cycle after error: \(error.localizedDescription)")
                    try? await Task.sleep(for: .milliseconds(350))
                    let stillCurrent = self.lock.withLock { self.isActive && self.activeSessionId == sessionId }
                    if stillCurrent {
                        self.cycleTask()
                    }
                } else if result?.isFinal == true {
                    self.cycleTask()
                }
            }
        }
    }

    private func matchesWakePhrase(_ transcript: String) -> Bool {
        for phrase in triggerPhrases where transcript.contains(phrase) {
            return true
        }
        let words = transcript.split(whereSeparator: { !$0.isLetter })
        return words.contains("daisy")
    }

    @MainActor
    private func teardownTask() {
        let (oldReq, oldTask) = lock.withLock { () -> (SFSpeechAudioBufferRecognitionRequest?, SFSpeechRecognitionTask?) in
            let r = request
            let t = task
            request = nil
            task = nil
            activeSessionId = nil
            return (r, t)
        }
        speechAppendQueue.async {
            oldReq?.endAudio()
            oldTask?.cancel()
        }
    }

    static func appendWakeLog(_ line: String) {
        let logDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Daisy")
        try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let logFile = logDir.appendingPathComponent("wake_debug.log")
        let entry = "[\(ISO8601DateFormatter().string(from: Date()))] \(line)\n"
        guard let data = entry.data(using: .utf8) else { return }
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
