@preconcurrency import AVFoundation
import Foundation

/// Manages clean mono mic capture (supporting 1-ch / 3-ch / multi-ch Mac mics),
/// 16kHz Float32 feed for offline wake-word, 16kHz Int16 PCM feed for Gemini Live,
/// and 24kHz Gemini playback with real-time envelope.
final class AudioEngineManager: @unchecked Sendable {
    private var captureEngine = AVAudioEngine()
    private let playbackEngine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let playbackMeterMixer = AVAudioMixerNode()

    private var isCapturing = false
    private var lastInputTapAt: CFAbsoluteTime = 0.0
    private var configChangeObserver: NSObjectProtocol?
    private var isSpeakingGateActive = false
    private var speakingGateSetAt: CFAbsoluteTime = 0.0
    private var speakingCooldownUntil: CFAbsoluteTime = 0.0
    private var micDiscardUntil: CFAbsoluteTime = 0.0
    private var preRollChunks: [Data] = []
    private var scheduledBuffersCount = 0
    private var turnCompleteReceived = false
    private var drainFired = false
    private var playbackEpoch = 0
    private var playbackEndsAt: CFAbsoluteTime = 0.0
    private var lastDebugLogTime: CFAbsoluteTime = 0
    private let lock = NSLock()

    /// The mic is gated while Daisy's audio is really playing (+ short cooldown). The gate follows the playback clock,
    /// so a long reply is never cut by a blind timeout, and a lost callback can never leave it stuck.
    var isHalfDuplexGated: Bool {
        lock.withLock {
            let now = CFAbsoluteTimeGetCurrent()
            if isSpeakingGateActive {
                let anchor = max(playbackEndsAt, speakingGateSetAt)
                let idleStall = scheduledBuffersCount <= 0 && now > anchor + 1.2
                let lostCallbacks = now > anchor + 3.0
                if idleStall || lostCallbacks {
                    isSpeakingGateActive = false
                    speakingGateSetAt = 0.0
                    speakingCooldownUntil = max(speakingCooldownUntil, now + 0.30)
                    if lostCallbacks { scheduledBuffersCount = 0 }
                }
            }
            return isSpeakingGateActive || now < speakingCooldownUntil || now < micDiscardUntil
        }
    }

    func discardInitialMic(for seconds: TimeInterval) {
        lock.withLock {
            micDiscardUntil = max(micDiscardUntil, CFAbsoluteTimeGetCurrent() + seconds)
            preRollChunks.removeAll(keepingCapacity: true)
        }
    }

    func drainPreRollPCM() -> [Data] {
        lock.withLock {
            let out = preRollChunks
            preRollChunks.removeAll(keepingCapacity: true)
            return out
        }
    }

    func clearAllGates() {
        lock.withLock {
            isSpeakingGateActive = false
            speakingGateSetAt = 0.0
            speakingCooldownUntil = 0.0
            micDiscardUntil = 0.0
            turnCompleteReceived = false
            drainFired = false
            playbackEndsAt = 0.0
            preRollChunks.removeAll(keepingCapacity: true)
        }
    }

    private var monoTo16kInt16Converter: AVAudioConverter?

    private let shared16kInt16Format = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: 16_000,
        channels: 1,
        interleaved: false
    )!

    private let playbackFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 24_000,
        channels: 1,
        interleaved: false
    )!

    var onMicPCM: (@Sendable (Data) -> Void)?
    var onMicBuffer: (@Sendable (AVAudioPCMBuffer) -> Void)?
    var onMicLevel: (@Sendable (Float) -> Void)?
    var onBargeInLevel: (@Sendable (Float) -> Void)?
    var onPlaybackLevel: (@Sendable (Float) -> Void)?
    var onPlaybackDrained: (@Sendable () -> Void)?

    init() {
        playbackEngine.attach(playerNode)
        playbackEngine.attach(playbackMeterMixer)
        playbackEngine.connect(playerNode, to: playbackMeterMixer, format: playbackFormat)
        playbackEngine.connect(playbackMeterMixer, to: playbackEngine.mainMixerNode, format: playbackFormat)

        playbackMeterMixer.installTap(onBus: 0, bufferSize: 512, format: playbackFormat) { [weak self] buffer, _ in
            guard let self, let ch = buffer.floatChannelData?[0] else { return }
            let n = Int(buffer.frameLength)
            guard n > 0 else {
                self.onPlaybackLevel?(0.0)
                return
            }
            var sumSq: Float = 0.0
            for i in stride(from: 0, to: n, by: 2) {
                let s = ch[i]
                sumSq += s * s
            }
            let rms = min(1.0, sqrt(sumSq / Float(max(n / 2, 1))) * 5.2)
            self.onPlaybackLevel?(rms < 0.015 ? 0.0 : rms)
        }

        installConfigChangeObserver()
    }

    deinit {
        if let configChangeObserver {
            NotificationCenter.default.removeObserver(configChangeObserver)
        }
    }

    private func installConfigChangeObserver() {
        if let configChangeObserver {
            NotificationCenter.default.removeObserver(configChangeObserver)
        }
        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: nil,
            queue: nil
        ) { [weak self] note in
            guard let self else { return }
            let relevant = self.lock.withLock { () -> Bool in
                guard self.isCapturing, let eng = note.object as? AVAudioEngine else { return false }
                return eng === self.captureEngine
            }
            guard relevant else { return }
            Self.appendAudioLog("CoreAudio configuration changed -> scheduling clean mic restart.")
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.35) { [weak self] in
                self?.restartMicCapture()
            }
        }
    }

    func setSpeakingGate(_ speaking: Bool) {
        lock.withLock {
            let now = CFAbsoluteTimeGetCurrent()
            if speaking {
                isSpeakingGateActive = true
                speakingGateSetAt = now
                turnCompleteReceived = false
                drainFired = false
                speakingCooldownUntil = 0.0
                preRollChunks.removeAll(keepingCapacity: true)
            } else {
                if isSpeakingGateActive {
                    speakingCooldownUntil = max(speakingCooldownUntil, now + 0.30)
                }
                isSpeakingGateActive = false
                speakingGateSetAt = 0.0
            }
        }
    }

    /// Must be called when the server says the model turn is complete (even if NO audio was produced).
    func markTurnComplete() {
        let (fireNow, epoch, delay) = lock.withLock { () -> (Bool, Int, TimeInterval) in
            let now = CFAbsoluteTimeGetCurrent()
            turnCompleteReceived = true
            drainFired = false
            if scheduledBuffersCount <= 0 {
                return (finishPlaybackLocked(now: now), playbackEpoch, 0)
            }
            return (false, playbackEpoch, max(0.0, playbackEndsAt - now) + 0.5)
        }
        if fireNow {
            onPlaybackDrained?()
            return
        }
        // Fallback: if a playback-completion callback is ever lost, the turn still finishes on the playback clock.
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            let fire = self.lock.withLock { () -> Bool in
                guard self.playbackEpoch == epoch, self.turnCompleteReceived else { return false }
                self.scheduledBuffersCount = 0
                return self.finishPlaybackLocked(now: CFAbsoluteTimeGetCurrent())
            }
            if fire { self.onPlaybackDrained?() }
        }
    }

    /// Caller must hold `lock`. Returns true exactly once per turn.
    private func finishPlaybackLocked(now: CFAbsoluteTime) -> Bool {
        guard !drainFired else { return false }
        drainFired = true
        isSpeakingGateActive = false
        speakingGateSetAt = 0.0
        speakingCooldownUntil = max(speakingCooldownUntil, now + 0.30)
        return true
    }

    func requestMicPermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    func restartMicCapture() {
        stopMicCapture()
        // Recreate captureEngine instance so post-sleep / post-route-change CoreAudio hardware resets cleanly
        lock.withLock {
            captureEngine = AVAudioEngine()
        }
        startMicCapture()
    }

    func startMicCapture() {
        let alreadyHealthy = lock.withLock { () -> Bool in
            guard isCapturing, captureEngine.isRunning else { return false }
            // Treat tap as stale if no audio buffer has arrived for > 1.5s (e.g. macOS sleep/wake stall)
            if lastInputTapAt > 0 && (CFAbsoluteTimeGetCurrent() - lastInputTapAt) > 1.5 {
                return false
            }
            return true
        }
        guard !alreadyHealthy else { return }

        let needsReset = lock.withLock { isCapturing }
        if needsReset {
            Self.appendAudioLog("Detected stalled/stopped captureEngine -> resetting cleanly before restart.")
            stopMicCapture()
            lock.withLock { captureEngine = AVAudioEngine() }
        }

        let inputNode = captureEngine.inputNode
        // NOTE: inputNode.setVoiceProcessingEnabled(true) stalls input tap delivery (0 buffers) on MacBook Air M2;
        // keep native hardware multi-channel tap + software dual-envelope barge-in gate instead.
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            Self.appendAudioLog("ERROR: Invalid hardware input format: \(hwFormat)")
            return
        }

        let monoHwFormat = AVAudioFormat(standardFormatWithSampleRate: hwFormat.sampleRate, channels: 1)!
        monoTo16kInt16Converter = AVAudioConverter(from: monoHwFormat, to: shared16kInt16Format)

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 2048, format: hwFormat) { [weak self] buffer, _ in
            self?.processInputBuffer(buffer, monoHwFormat: monoHwFormat)
        }

        do {
            captureEngine.prepare()
            try captureEngine.start()
            lock.withLock {
                isCapturing = true
                lastInputTapAt = CFAbsoluteTimeGetCurrent()
            }
            Self.appendAudioLog("Mic capture started cleanly. hwFormat=\(hwFormat)")
        } catch {
            Self.appendAudioLog("ERROR: Failed to start captureEngine: \(error)")
            inputNode.removeTap(onBus: 0)
            lock.withLock { isCapturing = false }
        }
    }

    func stopMicCapture() {
        let wasCapturing = lock.withLock { () -> Bool in
            let prev = isCapturing
            isCapturing = false
            lastInputTapAt = 0.0
            return prev
        }
        guard wasCapturing else { return }
        captureEngine.inputNode.removeTap(onBus: 0)
        captureEngine.stop()
        captureEngine.reset()
        onMicLevel?(0.0)
        Self.appendAudioLog("Mic capture stopped.")
    }

    func enqueueOutputPCM24k(_ pcmData: Data) {
        guard !pcmData.isEmpty else { return }
        let sampleCount = pcmData.count / MemoryLayout<Int16>.size
        guard sampleCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: playbackFormat, frameCapacity: AVAudioFrameCount(sampleCount)),
              let floatChannel = buffer.floatChannelData?[0] else { return }

        buffer.frameLength = AVAudioFrameCount(sampleCount)
        pcmData.withUnsafeBytes { rawBuf in
            let int16Ptr = rawBuf.bindMemory(to: Int16.self)
            for i in 0..<sampleCount {
                floatChannel[i] = Float(int16Ptr[i]) / 32768.0
            }
        }

        let duration = Double(sampleCount) / 24_000.0
        let (startErr, epoch) = lock.withLock { () -> (Error?, Int) in
            let now = CFAbsoluteTimeGetCurrent()
            if turnCompleteReceived {
                // audio after a completed turn = a brand-new turn
                turnCompleteReceived = false
                drainFired = false
            }
            isSpeakingGateActive = true
            speakingGateSetAt = now
            speakingCooldownUntil = 0.0
            playbackEndsAt = max(playbackEndsAt, now) + duration
            scheduledBuffersCount += 1
            // Check the real engine state (route changes / AirPods can stop it behind our back)
            if !playbackEngine.isRunning {
                do {
                    playbackEngine.prepare()
                    try playbackEngine.start()
                } catch {
                    scheduledBuffersCount = max(0, scheduledBuffersCount - 1)
                    return (error, playbackEpoch)
                }
            }
            return (nil, playbackEpoch)
        }
        if let startErr {
            Self.appendAudioLog("ERROR: Failed to start playbackEngine: \(startErr)")
            return
        }

        playerNode.scheduleBuffer(buffer, at: nil, options: [], completionCallbackType: .dataPlayedBack) { [weak self] _ in
            guard let self else { return }
            let done = self.lock.withLock { () -> Bool in
                // Callbacks from a flushed (old) session are ignored, they must never touch the new session's counters
                guard self.playbackEpoch == epoch else { return false }
                self.scheduledBuffersCount = max(0, self.scheduledBuffersCount - 1)
                if self.scheduledBuffersCount == 0 && self.turnCompleteReceived {
                    return self.finishPlaybackLocked(now: CFAbsoluteTimeGetCurrent())
                }
                return false
            }
            if done {
                self.onPlaybackDrained?()
            }
        }
        if !playerNode.isPlaying {
            playerNode.play()
        }
    }

    func flushOutput(clearCooldown: Bool = false) {
        lock.withLock {
            playbackEpoch += 1
            scheduledBuffersCount = 0
            turnCompleteReceived = false
            drainFired = false
            playbackEndsAt = 0.0
            isSpeakingGateActive = false
            speakingGateSetAt = 0.0
            speakingCooldownUntil = clearCooldown ? 0.0 : max(speakingCooldownUntil, CFAbsoluteTimeGetCurrent() + 0.20)
        }
        playerNode.stop()
        onPlaybackLevel?(0.0)
    }

    func stopAll() {
        stopMicCapture()
        flushOutput()
        if playbackEngine.isRunning {
            playbackEngine.stop()
        }
    }

    private func processInputBuffer(_ buffer: AVAudioPCMBuffer, monoHwFormat: AVAudioFormat) {
        lock.withLock {
            lastInputTapAt = CFAbsoluteTimeGetCurrent()
        }
        let frames = Int(buffer.frameLength)
        let chCount = Int(buffer.format.channelCount)
        guard frames > 0, chCount > 0,
              let monoBuf = AVAudioPCMBuffer(pcmFormat: monoHwFormat, frameCapacity: AVAudioFrameCount(frames)),
              let dst = monoBuf.floatChannelData?[0] else { return }
        monoBuf.frameLength = AVAudioFrameCount(frames)

        // Pick the loudest channel across multi-ch Mac arrays (avoids phase-cancellation or dead channel 0)
        var bestChannel = 0
        var bestSumSq: Float = 0.0
        var channelRmsSummary = ""
        if let floatData = buffer.floatChannelData {
            for ch in 0..<chCount {
                let src = floatData[ch]
                var chSum: Float = 0.0
                for i in stride(from: 0, to: frames, by: 2) {
                    let s = src[i]
                    chSum += s * s
                }
                if ch == 0 || chSum > bestSumSq {
                    bestSumSq = chSum
                    bestChannel = ch
                }
            }
            let chosen = floatData[bestChannel]
            var exactSumSq: Float = 0.0
            for i in 0..<frames {
                let s = chosen[i]
                dst[i] = s
                exactSumSq += s * s
            }
            bestSumSq = exactSumSq
            if chCount > 1 {
                channelRmsSummary = " bestCh=\(bestChannel)"
            }
        }

        let rawRms = sqrt(bestSumSq / Float(max(frames, 1)))
        let gain: Float = chCount > 1 ? 14.0 : 10.0
        let normRms = min(1.0, rawRms * gain)

        let gated = isHalfDuplexGated
        let ratio = 16_000.0 / buffer.format.sampleRate
        let outCap = AVAudioFrameCount(Double(frames) * ratio + 32)

        // Convert once to SFSpeechRecognizer.nativeAudioFormat (1ch 16kHz Int16)
        if let pcmConv = monoTo16kInt16Converter,
           let pcmBuf = AVAudioPCMBuffer(pcmFormat: shared16kInt16Format, frameCapacity: outCap) {
            var err: NSError?
            var consumed = false
            pcmConv.convert(to: pcmBuf, error: &err) { _, outStatus in
                if consumed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                consumed = true
                outStatus.pointee = .haveData
                return monoBuf
            }
            if err == nil && pcmBuf.frameLength > 0 {
                if !gated {
                    onMicBuffer?(pcmBuf)
                }
                if let int16Ptr = pcmBuf.int16ChannelData?[0] {
                    let byteCount = Int(pcmBuf.frameLength) * MemoryLayout<Int16>.size
                    let chunk = Data(bytes: int16Ptr, count: byteCount)
                    lock.withLock {
                        preRollChunks.append(chunk)
                        if preRollChunks.count > 3 {
                            preRollChunks.removeFirst()
                        }
                    }
                    if !gated {
                        onMicPCM?(chunk)
                    }
                }
            }
        }

        if gated {
            onMicLevel?(0.0)
            onBargeInLevel?(normRms)
            return
        }

        onMicLevel?(normRms)

        let now = CFAbsoluteTimeGetCurrent()
        let shouldLog = lock.withLock { () -> Bool in
            if now - lastDebugLogTime >= 0.75 {
                lastDebugLogTime = now
                return true
            }
            return false
        }
        if shouldLog {
            Self.appendAudioLog(String(format: "rawRms=%.5f normRms=%.3f ch=%d%@ sr=%.0f", rawRms, normRms, chCount, channelRmsSummary, buffer.format.sampleRate))
        }
    }

    static func appendAudioLog(_ line: String) {
        let logDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Daisy")
        try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let logFile = logDir.appendingPathComponent("audio_debug.log")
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
