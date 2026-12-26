import Accelerate
import AppKit
@preconcurrency import AVFoundation
import CoreImage
import Foundation
import SwiftUI
@preconcurrency import Vision

enum BiometricStageResult: Sendable {
    case unlocked(method: String, score: Float)
    case declined(reason: String)
}

@MainActor
final class BiometricStatusState: ObservableObject {
    @Published var isVisible: Bool = false
    @Published var message: String = "Verifying that it's Swastik..."
    @Published var isError: Bool = false
}

/// Minimal obsidian-glass flash pill shown strictly during the <= 1.0s camera fallback check.
@MainActor
final class BiometricPillController {
    static let shared = BiometricPillController()
    private var panel: NSPanel?
    private let state = BiometricStatusState()
    private var hideTask: Task<Void, Never>?

    func show(message: String, isError: Bool = false, autoHideAfter: TimeInterval? = nil) {
        hideTask?.cancel()
        ensurePanel()
        state.message = message
        state.isError = isError
        state.isVisible = true

        guard let panel else { return }
        let screen = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let w: CGFloat = 310
        let h: CGFloat = 46
        panel.setFrame(NSRect(x: screen.midX - w * 0.5, y: screen.midY - 120, width: w, height: h), display: true)
        panel.orderFrontRegardless()

        if let autoHideAfter {
            hideTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(autoHideAfter))
                self?.hide()
            }
        }
    }

    func hide() {
        hideTask?.cancel()
        state.isVisible = false
        panel?.orderOut(nil)
    }

    private func ensurePanel() {
        guard panel == nil else { return }
        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 310, height: 46),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false

        let host = NSHostingView(rootView: BiometricPillView(state: state))
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        p.contentView = host
        self.panel = p
    }
}

private struct BiometricPillView: View {
    @ObservedObject var state: BiometricStatusState

    var body: some View {
        HStack(spacing: 9) {
            Circle()
                .fill(state.isError ? Color(red: 232/255, green: 122/255, blue: 144/255) : DaisyTheme.moltenGold)
                .frame(width: 7, height: 7)
            Text(state.message)
                .font(DaisyTheme.ui(12.5, weight: .medium))
                .foregroundStyle(DaisyTheme.warmWhite)
                .lineLimit(1)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(DaisyTheme.obsidianDeep, in: Capsule())
        .overlay {
            Capsule()
                .strokeBorder(
                    (state.isError ? Color(red: 232/255, green: 122/255, blue: 144/255) : DaisyTheme.moltenGold).opacity(0.42),
                    lineWidth: 1
                )
        }
        .opacity(state.isVisible ? 1 : 0)
    }
}

private struct BiometricProfileDisk: Codable {
    var voiceVectors: [[Float]] = []
    var facePrintsBase64: [String] = []
}

/// 100% on-device biometric verifier (Accelerate spectral voiceprint + Vision VNFeaturePrintObservation fallback <= 1.0s).
/// Zero raw audio or photos are ever written to disk.
final class VoiceFaceAuthManager: @unchecked Sendable {
    static let shared = VoiceFaceAuthManager()

    private let lock = NSLock()
    private let ringCapacity = 35_200 // 2.2 seconds @ 16kHz Mono
    private var ringBuffer: [Float]
    private var ringWriteIdx: Int = 0
    private var ringFilled: Int = 0

    // Precomputed 512-pt FFT + 24 triangular log-mel filterbank
    private let fftSize = 512
    private let hopSize = 256
    private let melBands = 24
    private let log2n = vDSP_Length(9)
    private let fftSetup: FFTSetup?
    private let hannWindow: [Float]
    private let melFilterbank: [[Float]]

    private let profileURL: URL
    private var cachedProfile = BiometricProfileDisk()

    @MainActor
    private var pillController: BiometricPillController { BiometricPillController.shared }

    private init() {
        ringBuffer = [Float](repeating: 0, count: ringCapacity)
        fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))
        var win = [Float](repeating: 0, count: fftSize)
        vDSP_hann_window(&win, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))
        hannWindow = win
        melFilterbank = Self.buildMelFilterbank(bands: 24, fftSize: 512, sampleRate: 16_000, lowFreq: 100, highFreq: 7_000)

        let appSup = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Daisy", isDirectory: true)
        try? FileManager.default.createDirectory(at: appSup, withIntermediateDirectories: true)
        profileURL = appSup.appendingPathComponent("biometric_profile.json")
        loadProfileFromDisk()
    }

    deinit {
        if let fftSetup {
            vDSP_destroy_fftsetup(fftSetup)
        }
    }

    // MARK: - Profile Persistence (Compact Feature Vectors Only)
    var enrolledVoiceCount: Int {
        lock.withLock { cachedProfile.voiceVectors.count }
    }

    var enrolledFaceCount: Int {
        lock.withLock { cachedProfile.facePrintsBase64.count }
    }

    var hasAnyEnrollment: Bool {
        lock.withLock { !cachedProfile.voiceVectors.isEmpty || !cachedProfile.facePrintsBase64.isEmpty }
    }

    func clearEnrollments() {
        lock.withLock {
            cachedProfile = BiometricProfileDisk()
        }
        try? FileManager.default.removeItem(at: profileURL)
    }

    private func loadProfileFromDisk() {
        guard let data = try? Data(contentsOf: profileURL),
              let decoded = try? JSONDecoder().decode(BiometricProfileDisk.self, from: data) else {
            return
        }
        lock.withLock {
            cachedProfile = decoded
        }
    }

    private func saveProfileToDisk() {
        let snapshot = lock.withLock { cachedProfile }
        if let data = try? JSONEncoder().encode(snapshot) {
            try? data.write(to: profileURL, options: [.atomic])
        }
    }

    // MARK: - Audio Ring Buffer Feed (Dormant Wake Word & Enrollment)
    func recordDormantAudio(_ buffer: AVAudioPCMBuffer) {
        let frames = Int(buffer.frameLength)
        guard frames > 0, let int16Ptr = buffer.int16ChannelData?[0] else { return }

        lock.lock()
        for i in 0..<frames {
            ringBuffer[ringWriteIdx] = Float(int16Ptr[i]) / 32768.0
            ringWriteIdx = (ringWriteIdx + 1) % ringCapacity
        }
        ringFilled = min(ringCapacity, ringFilled + frames)
        lock.unlock()
    }

    func snapshotRecentAudio(seconds: Double = 1.65) -> [Float] {
        let want = min(ringCapacity, max(1600, Int(seconds * 16_000.0)))
        lock.lock()
        let available = min(want, ringFilled)
        var out = [Float](repeating: 0, count: available)
        if available > 0 {
            var readIdx = (ringWriteIdx - available + ringCapacity) % ringCapacity
            for i in 0..<available {
                out[i] = ringBuffer[readIdx]
                readIdx = (readIdx + 1) % ringCapacity
            }
        }
        lock.unlock()
        return out
    }

    // MARK: - Voice Feature Extraction (Accelerate vDSP)
    func extractVoiceFeatureVector(from samples: [Float]) -> [Float]? {
        guard samples.count >= 4000, let fftSetup else { return nil }

        // Trim silence using frame RMS
        let frameLen = 320
        var frameRms: [Float] = []
        var maxRms: Float = 0
        for start in stride(from: 0, through: samples.count - frameLen, by: frameLen) {
            var sq: Float = 0
            samples.withUnsafeBufferPointer { ptr in
                vDSP_svesq(ptr.baseAddress! + start, 1, &sq, vDSP_Length(frameLen))
            }
            let r = sqrt(sq / Float(frameLen))
            frameRms.append(r)
            if r > maxRms { maxRms = r }
        }
        guard maxRms > 0.008 else { return nil } // Ignore pure silence

        let thresh = max(0.005, maxRms * 0.14)
        var firstIdx = 0
        var lastIdx = frameRms.count - 1
        while firstIdx < frameRms.count && frameRms[firstIdx] < thresh { firstIdx += 1 }
        while lastIdx > firstIdx && frameRms[lastIdx] < thresh { lastIdx -= 1 }

        let sStart = max(0, firstIdx * frameLen)
        let sEnd = min(samples.count, (lastIdx + 1) * frameLen)
        guard sEnd - sStart >= 3600 else { return nil }
        let voiced = Array(samples[sStart..<sEnd])

        // Accumulate 24 log-mel band mean & temporal energy spread across overlapping frames
        let halfFFT = fftSize / 2
        var melMean = [Float](repeating: 0, count: melBands)
        var melVar = [Float](repeating: 0, count: melBands)
        var frameCount = 0

        var real = [Float](repeating: 0, count: halfFFT)
        var imag = [Float](repeating: 0, count: halfFFT)
        var windowed = [Float](repeating: 0, count: fftSize)
        var mag = [Float](repeating: 0, count: halfFFT)

        var pos = 0
        while pos + fftSize <= voiced.count {
            for i in 0..<fftSize {
                windowed[i] = voiced[pos + i] * hannWindow[i]
            }
            real.withUnsafeMutableBufferPointer { rBuf in
                imag.withUnsafeMutableBufferPointer { iBuf in
                    var split = DSPSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                    windowed.withUnsafeBufferPointer { wBuf in
                        wBuf.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: halfFFT) { cPtr in
                            vDSP_ctoz(cPtr, 2, &split, 1, vDSP_Length(halfFFT))
                        }
                    }
                    vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                    vDSP_zvmags(&split, 1, &mag, 1, vDSP_Length(halfFFT))
                }
            }

            var frameTotal: Float = 0
            var frameMel = [Float](repeating: 0, count: melBands)
            for b in 0..<melBands {
                var e: Float = 0
                let w = melFilterbank[b]
                for k in 0..<halfFFT {
                    e += mag[k] * w[k]
                }
                let logE = logf(1.0 + max(e, 0.0) * 12.0)
                frameMel[b] = logE
                frameTotal += logE
            }
            // Per-frame CMN normalization so mic gain & distance don't alter timbre
            let fMean = frameTotal / Float(melBands)
            for b in 0..<melBands {
                let norm = frameMel[b] - fMean
                melMean[b] += norm
                melVar[b] += norm * norm
            }
            frameCount += 1
            pos += hopSize
        }

        guard frameCount >= 5 else { return nil }
        let fc = Float(frameCount)
        var feature = [Float]()
        feature.reserveCapacity(32)
        for b in 0..<melBands {
            feature.append(melMean[b] / fc)
        }
        // Add 8 coarse spectral variance descriptors across grouped bands (3 bands per group)
        for g in 0..<8 {
            var gVar: Float = 0
            for j in 0..<3 {
                let idx = g * 3 + j
                let m = melMean[idx] / fc
                gVar += max(0.0, (melVar[idx] / fc) - (m * m))
            }
            feature.append(sqrt(gVar / 3.0))
        }

        // L2-normalize full 32-dim vector
        var sqSum: Float = 0
        vDSP_svesq(feature, 1, &sqSum, vDSP_Length(feature.count))
        let norm = max(sqrt(sqSum), 1e-6)
        for i in 0..<feature.count {
            feature[i] /= norm
        }
        return feature
    }

    func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return -1.0 }
        var dot: Float = 0
        vDSP_dotpr(a, 1, b, 1, &dot, vDSP_Length(a.count))
        return dot
    }

    func enrollCurrentVoiceSample() -> Bool {
        let samples = snapshotRecentAudio(seconds: 1.75)
        guard let vec = extractVoiceFeatureVector(from: samples) else { return false }
        lock.lock()
        if cachedProfile.voiceVectors.count >= 3 {
            cachedProfile.voiceVectors.removeFirst()
        }
        cachedProfile.voiceVectors.append(vec)
        lock.unlock()
        saveProfileToDisk()
        return true
    }

    // MARK: - Camera + Vision Face Embedding (Strictly <= 1.0s during unlock)
    @MainActor
    func enrollFaceSnapshots(targetCount: Int = 2) async -> (enrolled: Int, message: String) {
        let perm = await ensureCameraPermission()
        guard perm else {
            return (0, "Camera permission denied. Enable Camera in System Settings -> Privacy.")
        }
        let encoded = await captureFacePrintData(maxPrints: max(1, targetCount), timeoutSeconds: 2.2)
            .map { $0.base64EncodedString() }
        guard !encoded.isEmpty else {
            return (0, "No clear face detected. Look directly at the webcam in good light.")
        }
        lock.withLock {
            cachedProfile.facePrintsBase64 = Array(encoded.prefix(2))
        }
        saveProfileToDisk()
        return (encoded.count, "Enrolled \(encoded.count) face embedding(s) securely.")
    }

    /// Two-stage verification for "Hey Daisy":
    /// 1) On-device voice comparison (zero camera if confident).
    /// 2) Strictly <= 1.0s in-memory webcam face check only if voice is uncertain/missing.
    @MainActor
    func verifyOnWakeWord() async -> BiometricStageResult {
        let (voiceVecs, faceBlobs) = lock.withLock { (cachedProfile.voiceVectors, cachedProfile.facePrintsBase64) }

        // If user enabled lock before enrolling anything, allow smoothly so they aren't locked out
        if voiceVecs.isEmpty && faceBlobs.isEmpty {
            return .unlocked(method: "Unenrolled", score: 1.0)
        }

        // Stage 1: Voice Check (Zero Camera)
        if !voiceVecs.isEmpty {
            let recent = snapshotRecentAudio(seconds: 1.65)
            if let vec = extractVoiceFeatureVector(from: recent) {
                var bestSim: Float = -1.0
                for ref in voiceVecs {
                    bestSim = max(bestSim, cosineSimilarity(vec, ref))
                }
                WakeWordRecognizer.appendWakeLog(String(format: "Biometric Stage 1 voice similarity=%.3f (threshold=0.860)", bestSim))
                if bestSim >= 0.860 {
                    return .unlocked(method: "Voice", score: bestSim)
                }
            } else {
                WakeWordRecognizer.appendWakeLog("Biometric Stage 1 voice vector insufficient -> checking face fallback.")
            }
        }

        // Stage 2: 1-Second Camera Fallback
        guard !faceBlobs.isEmpty else {
            pillController.show(message: "Voice didn't match enrolled owner", isError: true, autoHideAfter: 1.6)
            return .declined(reason: "Voice mismatch and no face enrolled")
        }

        let camAllowed = await ensureCameraPermission()
        guard camAllowed else {
            pillController.show(message: "Camera permission required for verification", isError: true, autoHideAfter: 2.0)
            return .declined(reason: "Camera permission denied")
        }

        pillController.show(message: "Verifying that it's Swastik...", isError: false)
        let liveData = await captureFacePrintData(maxPrints: 1, timeoutSeconds: 1.0)

        var enrolledPrints: [VNFeaturePrintObservation] = []
        for b64 in faceBlobs {
            if let data = Data(base64Encoded: b64),
               let obs = try? NSKeyedUnarchiver.unarchivedObject(ofClass: VNFeaturePrintObservation.self, from: data) {
                enrolledPrints.append(obs)
            }
        }

        guard let firstBytes = liveData.first,
              let live = try? NSKeyedUnarchiver.unarchivedObject(ofClass: VNFeaturePrintObservation.self, from: firstBytes),
              !enrolledPrints.isEmpty else {
            pillController.show(message: "Could not verify face cleanly", isError: true, autoHideAfter: 1.6)
            return .declined(reason: "No face matched within 1.0s")
        }

        var minDist: Float = 99.0
        for ref in enrolledPrints {
            var d: Float = 99.0
            if (try? live.computeDistance(&d, to: ref)) != nil {
                minDist = min(minDist, d)
            }
        }

        WakeWordRecognizer.appendWakeLog(String(format: "Biometric Stage 2 face distance=%.3f (threshold<=0.98)", minDist))
        if minDist <= 0.98 {
            pillController.hide()
            return .unlocked(method: "Face (<=1s)", score: minDist)
        } else {
            pillController.show(message: "Identity verification declined", isError: true, autoHideAfter: 1.6)
            return .declined(reason: String(format: "Face distance %.3f exceeded threshold", minDist))
        }
    }

    @MainActor
    func ensureCameraPermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .video)
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    private func captureFacePrintData(maxPrints: Int, timeoutSeconds: TimeInterval) async -> [Data] {
        await withCheckedContinuation { continuation in
            let helper = CameraBurstExtractor(maxPrints: maxPrints, timeoutSeconds: timeoutSeconds) { blobs in
                continuation.resume(returning: blobs)
            }
            helper.start()
        }
    }

    private static func buildMelFilterbank(bands: Int, fftSize: Int, sampleRate: Float, lowFreq: Float, highFreq: Float) -> [[Float]] {
        let halfFFT = fftSize / 2
        let hzToMel: (Float) -> Float = { hz in 2595.0 * log10f(1.0 + hz / 700.0) }
        let melToHz: (Float) -> Float = { mel in 700.0 * (powf(10.0, mel / 2595.0) - 1.0) }

        let lowMel = hzToMel(lowFreq)
        let highMel = hzToMel(highFreq)
        let melPoints = (0...(bands + 1)).map { i in
            lowMel + (highMel - lowMel) * Float(i) / Float(bands + 1)
        }
        let bins = melPoints.map { mel -> Int in
            let hz = melToHz(mel)
            return min(halfFFT - 1, max(0, Int(floor((Float(fftSize + 1) * hz) / sampleRate))))
        }

        var bank = [[Float]](repeating: [Float](repeating: 0, count: halfFFT), count: bands)
        for m in 1...bands {
            let fLeft = bins[m - 1]
            let fCenter = max(fLeft + 1, bins[m])
            let fRight = max(fCenter + 1, bins[m + 1])
            for k in fLeft..<fCenter where k < halfFFT {
                bank[m - 1][k] = Float(k - fLeft) / Float(fCenter - fLeft)
            }
            for k in fCenter..<min(fRight, halfFFT) {
                bank[m - 1][k] = Float(fRight - k) / Float(fRight - fCenter)
            }
        }
        return bank
    }
}

/// Strictly bounded AVCaptureSession burst collector that shuts off the camera immediately after capture or timeout.
private final class CameraBurstExtractor: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let maxPrints: Int
    private let timeoutSeconds: TimeInterval
    private let completion: @Sendable ([Data]) -> Void

    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "com.vormir.daisy.cam.burst", qos: .userInitiated)
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let stateLock = NSLock()

    private var selfRetain: CameraBurstExtractor?
    private var startedAt: CFAbsoluteTime = 0
    private var frameIndex = 0
    private var collected: [Data] = []
    private var finished = false

    init(maxPrints: Int, timeoutSeconds: TimeInterval, completion: @escaping @Sendable ([Data]) -> Void) {
        self.maxPrints = maxPrints
        self.timeoutSeconds = timeoutSeconds
        self.completion = completion
    }

    func start() {
        selfRetain = self
        queue.async { [self] in
            guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
                    ?? AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: device) else {
                self.finish()
                return
            }

            session.beginConfiguration()
            session.sessionPreset = session.canSetSessionPreset(.vga640x480) ? .vga640x480 : .medium
            guard session.canAddInput(input) else {
                session.commitConfiguration()
                self.finish()
                return
            }
            session.addInput(input)

            let output = AVCaptureVideoDataOutput()
            output.alwaysDiscardsLateVideoFrames = true
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)]
            output.setSampleBufferDelegate(self, queue: queue)
            guard session.canAddOutput(output) else {
                session.commitConfiguration()
                self.finish()
                return
            }
            session.addOutput(output)
            session.commitConfiguration()

            startedAt = CFAbsoluteTimeGetCurrent()
            session.startRunning()

            // Hard <= timeoutSeconds watchdog so the camera LED can NEVER stay on past budget
            queue.asyncAfter(deadline: .now() + timeoutSeconds) { [weak self] in
                self?.finish()
            }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let alreadyDone = stateLock.withLock { finished }
        guard !alreadyDone else { return }

        frameIndex += 1
        // Skip very first 2 dark auto-exposure frames unless nearing timeout
        let elapsed = CFAbsoluteTimeGetCurrent() - startedAt
        if frameIndex <= 2 && elapsed < (timeoutSeconds * 0.65) {
            return
        }
        guard frameIndex % 2 == 1 else { return }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let faceReq = VNDetectFaceRectanglesRequest()
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])
        guard (try? handler.perform([faceReq])) != nil,
              let bestFace = faceReq.results?.max(by: { ($0.boundingBox.width * $0.boundingBox.height) < ($1.boundingBox.width * $1.boundingBox.height) }),
              bestFace.confidence >= 0.50 else {
            return
        }

        // Tight face crop in memory (18% margin) -> VNFeaturePrintObservation
        let ciImg = CIImage(cvPixelBuffer: pixelBuffer)
        let extent = ciImg.extent
        let rect = VNImageRectForNormalizedRect(bestFace.boundingBox, Int(extent.width), Int(extent.height))
        let padded = rect.insetBy(dx: -rect.width * 0.18, dy: -rect.height * 0.18).intersection(extent)
        guard padded.width >= 32, padded.height >= 32,
              let cgCrop = ciContext.createCGImage(ciImg.cropped(to: padded), from: padded) else {
            return
        }

        let printReq = VNGenerateImageFeaturePrintRequest()
        let cropHandler = VNImageRequestHandler(cgImage: cgCrop, options: [:])
        guard (try? cropHandler.perform([printReq])) != nil,
              let obs = printReq.results?.first as? VNFeaturePrintObservation,
              let archived = try? NSKeyedArchiver.archivedData(withRootObject: obs, requiringSecureCoding: true) else {
            return
        }

        let done = stateLock.withLock { () -> Bool in
            guard !finished else { return true }
            collected.append(archived)
            return collected.count >= maxPrints
        }
        if done {
            finish()
        }
    }

    private func finish() {
        let results: [Data]? = stateLock.withLock {
            guard !finished else { return nil }
            finished = true
            return collected
        }
        guard let results else { return }

        if session.isRunning {
            session.stopRunning()
        }
        for input in session.inputs { session.removeInput(input) }
        for output in session.outputs { session.removeOutput(output) }

        completion(results)
        selfRetain = nil
    }
}
