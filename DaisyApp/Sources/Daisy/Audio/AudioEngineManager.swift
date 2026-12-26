@preconcurrency import AVFoundation
import Foundation

/// Manages unified VoiceProcessingIO (hardware AEC) capture & playback on MacBook Air M2:
/// - inputNode -> micTapMixer (outputVolume=1.0, tapped) -> micMuteMixer (outputVolume=0.0) -> mainMixerNode
/// - playerNode -> playbackMeterMixer (tapped for gold glow envelope) -> mainMixerNode
/// Sharing one AVAudioEngine lets Apple's VoiceProcessingIO cancel speaker echo down to ~0.0007 RMS.
final class AudioEngineManager: @unchecked Sendable {
    private var audioEngine = AVAudioEngine()
    private var playerNode = AVAudioPlayerNode()
    private var playbackMeterMixer = AVAudioMixerNode()
    private var micTapMixer = AVAudioMixerNode()
    private var micMuteMixer = AVAudioMixerNode()
    private var isGraphConfigured = false
    private var isAECActive = false
    private var lastGraphSetupAt: CFAbsoluteTime = 0.0

    private var isCapturing = false
    private var lastInputTapAt: CFAbsoluteTime = 0.0
    private var configChangeObserver: NSObjectProtocol?
    private var isSpeakingGateActive = false
    private var speakingGateSetAt: CFAbsoluteTime = 0.0
    private var speakingCooldownUntil: CFAbsoluteTime = 0.0
    private var micDiscardUntil: CFAbsoluteTime = 0.0
    private var scheduledBuffersCount = 0
    private var turnCompleteReceived = false
    private var drainFired = false
    private var playbackEpoch = 0
    private var playbackEndsAt: CFAbsoluteTime = 0.0
    private var lastDebugLogTime: CFAbsoluteTime = 0
    private let lock = NSLock()

    /// Mic PCM is muted while Daisy speaks (+ 450ms post-playback cooldown), unless user triggers barge-in.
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
                    speakingCooldownUntil = max(speakingCooldownUntil, now + 0.45)
                    if lostCallbacks { scheduledBuffersCount = 0 }
                }
            }
            return isSpeakingGateActive || now < speakingCooldownUntil || now < micDiscardUntil
        }
    }

    func discardInitialMic(for seconds: TimeInterval) {
        lock.withLock {
            micDiscardUntil = max(micDiscardUntil, CFAbsoluteTimeGetCurrent() + seconds)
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
            let shouldRestart = self.lock.withLock { () -> Bool in
                guard self.isCapturing, let eng = note.object as? AVAudioEngine, eng === self.audioEngine else {
                    return false
                }
                // Ignore the configuration change fired directly by our own setVoiceProcessingEnabled(true) setup
                if (CFAbsoluteTimeGetCurrent() - self.lastGraphSetupAt) < 1.1 {
                    return false
                }
                return true
            }
            guard shouldRestart else { return }
            Self.appendAudioLog("CoreAudio configuration changed (external route change) -> scheduling clean restart.")
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.40) { [weak self] in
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
            } else {
                if isSpeakingGateActive {
                    speakingCooldownUntil = max(speakingCooldownUntil, now + 0.45)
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
        speakingCooldownUntil = max(speakingCooldownUntil, now + 0.45)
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

    /// Configures or rebuilds the unified VoiceProcessingIO graph cleanly. Must be called under `lock` or synchronized.
    private func configureUnifiedGraphLocked(enableMicTap: Bool) -> Bool {
        if isGraphConfigured && audioEngine.isRunning && enableMicTap == isCapturing {
            return true
        }

        // Tear down cleanly if rebuilding nodes
        if isGraphConfigured {
            playerNode.stop()
            micTapMixer.removeTap(onBus: 0)
            playbackMeterMixer.removeTap(onBus: 0)
            if audioEngine.isRunning {
                audioEngine.stop()
            }
            audioEngine.reset()
        }

        audioEngine = AVAudioEngine()
        playerNode = AVAudioPlayerNode()
        playbackMeterMixer = AVAudioMixerNode()
        micTapMixer = AVAudioMixerNode()
        micMuteMixer = AVAudioMixerNode()

        audioEngine.attach(playerNode)
        audioEngine.attach(playbackMeterMixer)
        audioEngine.connect(playerNode, to: playbackMeterMixer, format: playbackFormat)
        audioEngine.connect(playbackMeterMixer, to: audioEngine.mainMixerNode, format: playbackFormat)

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

        var connectedMic = false
        if enableMicTap && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized {
            let inputNode = audioEngine.inputNode
            lastGraphSetupAt = CFAbsoluteTimeGetCurrent()
            do {
                if !inputNode.isVoiceProcessingEnabled {
                    try inputNode.setVoiceProcessingEnabled(true)
                }
                isAECActive = inputNode.isVoiceProcessingEnabled
            } catch {
                isAECActive = false
                Self.appendAudioLog("Hardware VoiceProcessing unavailable (\(error.localizedDescription)); continuing without AEC.")
            }

            let hwFormat = inputNode.outputFormat(forBus: 0)
            if hwFormat.sampleRate > 0 && hwFormat.channelCount > 0 {
                let monoHwFormat = AVAudioFormat(standardFormatWithSampleRate: hwFormat.sampleRate, channels: 1)!
                monoTo16kInt16Converter = AVAudioConverter(from: monoHwFormat, to: shared16kInt16Format)

                audioEngine.attach(micTapMixer)
                audioEngine.attach(micMuteMixer)
                // Connect input -> tapMixer (vol 1.0) -> muteMixer (vol 0.0) -> mainMixerNode so VoiceProcessingIO clocks cleanly without speaker loopback!
                audioEngine.connect(inputNode, to: micTapMixer, format: hwFormat)
                audioEngine.connect(micTapMixer, to: micMuteMixer, format: hwFormat)
                audioEngine.connect(micMuteMixer, to: audioEngine.mainMixerNode, format: hwFormat)
                micMuteMixer.outputVolume = 0.0

                micTapMixer.installTap(onBus: 0, bufferSize: 2048, format: hwFormat) { [weak self] buffer, _ in
                    self?.processInputBuffer(buffer, monoHwFormat: monoHwFormat)
                }
                connectedMic = true
                Self.appendAudioLog("Unified VoiceProcessingIO graph ready (aec=\(isAECActive), fmt=\(hwFormat)).")
            } else {
                Self.appendAudioLog("ERROR: Invalid hardware input format after AEC: \(hwFormat)")
            }
        }

        do {
            audioEngine.prepare()
            try audioEngine.start()
            isGraphConfigured = true
            isCapturing = connectedMic
            lastInputTapAt = connectedMic ? CFAbsoluteTimeGetCurrent() : 0.0
            return true
        } catch {
            Self.appendAudioLog("ERROR: Failed to start unified audioEngine: \(error)")
            isGraphConfigured = false
            isCapturing = false
            return false
        }
    }

    func restartMicCapture() {
        lock.withLock {
            isCapturing = false
            lastInputTapAt = 0.0
            _ = configureUnifiedGraphLocked(enableMicTap: true)
        }
    }

    func startMicCapture() {
        lock.withLock {
            if isCapturing && audioEngine.isRunning && isGraphConfigured {
                if lastInputTapAt > 0 && (CFAbsoluteTimeGetCurrent() - lastInputTapAt) <= 1.8 {
                    return
                }
                Self.appendAudioLog("Detected stale audio tap (>1.8s without buffer) -> rebuilding unified engine.")
            }
            _ = configureUnifiedGraphLocked(enableMicTap: true)
        }
    }

    func stopMicCapture() {
        let wasCapturing = lock.withLock { () -> Bool in
            let prev = isCapturing
            isCapturing = false
            lastInputTapAt = 0.0
            if prev {
                micTapMixer.removeTap(onBus: 0)
            }
            return prev
        }
        if wasCapturing {
            onMicLevel?(0.0)
            Self.appendAudioLog("Mic capture stopped cleanly (tap removed).")
        }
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
        let (startedOK, epoch) = lock.withLock { () -> (Bool, Int) in
            let now = CFAbsoluteTimeGetCurrent()
            if turnCompleteReceived {
                turnCompleteReceived = false
                drainFired = false
            }
            isSpeakingGateActive = true
            speakingGateSetAt = now
            speakingCooldownUntil = 0.0
            playbackEndsAt = max(playbackEndsAt, now) + duration
            scheduledBuffersCount += 1

            if !isGraphConfigured || !audioEngine.isRunning {
                let wantMic = isCapturing || (AVCaptureDevice.authorizationStatus(for: .audio) == .authorized)
                if !configureUnifiedGraphLocked(enableMicTap: wantMic) {
                    scheduledBuffersCount = max(0, scheduledBuffersCount - 1)
                    return (false, playbackEpoch)
                }
            }
            return (true, playbackEpoch)
        }
        guard startedOK else { return }

        playerNode.scheduleBuffer(buffer, at: nil, options: [], completionCallbackType: .dataPlayedBack) { [weak self] _ in
            guard let self else { return }
            let done = self.lock.withLock { () -> Bool in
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
            speakingCooldownUntil = clearCooldown ? 0.0 : max(speakingCooldownUntil, CFAbsoluteTimeGetCurrent() + 0.45)
        }
        playerNode.stop()
        onPlaybackLevel?(0.0)
    }

    func stopAll() {
        stopMicCapture()
        flushOutput()
        lock.withLock {
            if audioEngine.isRunning {
                audioEngine.stop()
            }
            isGraphConfigured = false
        }
    }

    private func processInputBuffer(_ buffer: AVAudioPCMBuffer, monoHwFormat: AVAudioFormat) {
        let nowTap = CFAbsoluteTimeGetCurrent()
        let (captureActive, aecOn) = lock.withLock { () -> (Bool, Bool) in
            lastInputTapAt = nowTap
            return (isCapturing, isAECActive)
        }
        guard captureActive else { return }

        let frames = Int(buffer.frameLength)
        let chCount = Int(buffer.format.channelCount)
        guard frames > 0, chCount > 0,
              let monoBuf = AVAudioPCMBuffer(pcmFormat: monoHwFormat, frameCapacity: AVAudioFrameCount(frames)),
              let dst = monoBuf.floatChannelData?[0] else { return }
        monoBuf.frameLength = AVAudioFrameCount(frames)

        var bestSumSq: Float = 0.0
        var channelRmsSummary = ""
        if let floatData = buffer.floatChannelData {
            // When VoiceProcessingIO is active, channel 0 holds the AEC-cleaned mono voice stream cleanly.
            let chosenCh: Int
            if aecOn {
                chosenCh = 0
            } else {
                var bestIdx = 0
                var maxSq: Float = 0.0
                for ch in 0..<chCount {
                    let src = floatData[ch]
                    var ssq: Float = 0.0
                    for i in stride(from: 0, to: frames, by: 2) {
                        let s = src[i]
                        ssq += s * s
                    }
                    if ch == 0 || ssq > maxSq {
                        maxSq = ssq
                        bestIdx = ch
                    }
                }
                chosenCh = bestIdx
            }
            let chosen = floatData[chosenCh]
            for i in 0..<frames {
                let s = chosen[i]
                dst[i] = s
                bestSumSq += s * s
            }
            if chCount > 1 {
                channelRmsSummary = " useCh=\(chosenCh)/\(chCount)"
            }
        }

        let rawRms = sqrt(bestSumSq / Float(max(frames, 1)))
        let gain: Float = 10.0
        let normRms = min(1.0, rawRms * gain)

        let gated = isHalfDuplexGated
        if gated {
            onMicLevel?(0.0)
            onBargeInLevel?(normRms)
            return
        }

        onMicLevel?(normRms)

        let shouldLog = lock.withLock { () -> Bool in
            if nowTap - lastDebugLogTime >= 0.75 {
                lastDebugLogTime = nowTap
                return true
            }
            return false
        }
        if shouldLog {
            Self.appendAudioLog(String(format: "rawRms=%.5f normRms=%.3f aec=%@%@ sr=%.0f", rawRms, normRms, aecOn ? "1" : "0", channelRmsSummary, buffer.format.sampleRate))
        }

        let ratio = 16_000.0 / buffer.format.sampleRate
        let outCap = AVAudioFrameCount(Double(frames) * ratio + 32)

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
                onMicBuffer?(pcmBuf)
                if let int16Ptr = pcmBuf.int16ChannelData?[0] {
                    let byteCount = Int(pcmBuf.frameLength) * MemoryLayout<Int16>.size
                    let chunk = Data(bytes: int16Ptr, count: byteCount)
                    onMicPCM?(chunk)
                }
            }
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
