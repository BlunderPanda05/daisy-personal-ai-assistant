import AppKit
import CoreGraphics
import Foundation
@preconcurrency import ScreenCaptureKit
@preconcurrency import Vision

struct ScreenCapturePayload: Sendable {
    let jpegData: Data
    let ocrText: String
}

/// On-demand high-resolution ScreenCaptureKit capture + Apple Neural Engine OCR (strictly accurate digits).
@MainActor
final class ScreenCaptureManager {
    func captureMainDisplayJPEGData() async throws -> Data {
        try await captureMainDisplayWithOCR().jpegData
    }

    func captureMainDisplayWithOCR() async throws -> ScreenCapturePayload {
        let preflight = CGPreflightScreenCaptureAccess()
        Self.appendVisionLog("Capture requested. CGPreflightScreenCaptureAccess=\(preflight)")

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first else {
                throw NSError(domain: "DaisyVision", code: 1, userInfo: [NSLocalizedDescriptionKey: "No active display found."])
            }

            let myPID = ProcessInfo.processInfo.processIdentifier
            let bundleID = Bundle.main.bundleIdentifier ?? "com.vormir.daisy"
            let ownWindows = content.windows.filter {
                $0.owningApplication?.processID == myPID || $0.owningApplication?.bundleIdentifier == bundleID
            }

            let filter = SCContentFilter(display: display, excludingWindows: ownWindows)
            let config = SCStreamConfiguration()
            // High-resolution capture (2048px wide when display permits) for pinpoint text/digit legibility
            let targetMaxW = 2048
            if display.width > targetMaxW {
                let scale = Double(targetMaxW) / Double(display.width)
                config.width = targetMaxW
                config.height = max(1, Int(Double(display.height) * scale))
            } else {
                config.width = max(1920, display.width)
                config.height = display.width > 0
                    ? max(1, Int(Double(display.height) * (Double(config.width) / Double(display.width))))
                    : display.height
            }
            config.showsCursor = true

            let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            let rep = NSBitmapImageRep(cgImage: cgImage)
            guard let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.90]) else {
                throw NSError(domain: "DaisyVision", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to encode high-res JPEG."])
            }

            // Overwrite single debug artifact (/tmp/daisy_last_capture.jpg) for verification (<1 MB, zero SSD bloat)
            try? jpeg.write(to: URL(fileURLWithPath: "/tmp/daisy_last_capture.jpg"), options: [.atomic])

            // Run on-device Apple Neural Engine OCR off the MainActor
            let ocrText = await Self.extractExactOCR(from: cgImage)
            Self.appendVisionLog(
                "Capture SUCCESS: \(cgImage.width)x\(cgImage.height), jpegBytes=\(jpeg.count), ocrChars=\(ocrText.count), excluded=\(ownWindows.count)"
            )
            return ScreenCapturePayload(jpegData: jpeg, ocrText: ocrText)
        } catch {
            let nsErr = error as NSError
            Self.appendVisionLog("Capture FAILED: domain=\(nsErr.domain) code=\(nsErr.code) desc=\(nsErr.localizedDescription)")
            throw error
        }
    }

    private nonisolated static func extractExactOCR(from cgImage: CGImage) async -> String {
        await Task.detached(priority: .userInitiated) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false // Preserve exact numbers like 8.93 and identifiers verbatim
            request.recognitionLanguages = ["en-US", "bn-BD"]

            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            do {
                try handler.perform([request])
                let observations = request.results ?? []
                // Sort top-to-bottom, left-to-right (Vision y=1 is top)
                let sorted = observations.sorted { a, b in
                    let ay = 1.0 - a.boundingBox.midY
                    let by = 1.0 - b.boundingBox.midY
                    if abs(ay - by) > 0.018 { return ay < by }
                    return a.boundingBox.minX < b.boundingBox.minX
                }
                var lines: [String] = []
                for obs in sorted {
                    if let top = obs.topCandidates(1).first {
                        let txt = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !txt.isEmpty {
                            lines.append(txt)
                        }
                    }
                }
                return lines.joined(separator: "\n")
            } catch {
                appendVisionLog("OCR error: \(error.localizedDescription)")
                return ""
            }
        }.value
    }

    nonisolated static func appendVisionLog(_ line: String) {
        let logDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Daisy")
        try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let logFile = logDir.appendingPathComponent("vision_debug.log")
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
