import AppKit
import Carbon
import Foundation

enum HotkeyPreset: String, CaseIterable, Identifiable {
    case optionD = "option_d"
    case optionA = "option_a"
    case controlSpace = "control_space"
    case commandShiftD = "cmd_shift_d"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .optionD: return "⌥ Option + D (Default)"
        case .optionA: return "⌥ Option + A"
        case .controlSpace: return "⌃ Control + Space"
        case .commandShiftD: return "⌘⇧ Command + Shift + D"
        }
    }

    var shortLabel: String {
        switch self {
        case .optionD: return "⌥D"
        case .optionA: return "⌥A"
        case .controlSpace: return "⌃Space"
        case .commandShiftD: return "⌘⇧D"
        }
    }

    var keyCode: UInt32 {
        switch self {
        case .optionD: return UInt32(kVK_ANSI_D)
        case .optionA: return UInt32(kVK_ANSI_A)
        case .controlSpace: return UInt32(kVK_Space)
        case .commandShiftD: return UInt32(kVK_ANSI_D)
        }
    }

    var modifiers: UInt32 {
        switch self {
        case .optionD, .optionA: return UInt32(optionKey)
        case .controlSpace: return UInt32(controlKey)
        case .commandShiftD: return UInt32(cmdKey | shiftKey)
        }
    }

    func matches(event: NSEvent) -> Bool {
        guard event.keyCode == UInt16(keyCode) else { return false }
        let flags = event.modifierFlags.intersection([.option, .command, .control, .shift])
        switch self {
        case .optionD, .optionA:
            return flags == .option
        case .controlSpace:
            return flags == .control
        case .commandShiftD:
            return flags == [.command, .shift]
        }
    }
}

/// Global hotkey listener using Carbon RegisterEventHotKey (zero Accessibility required)
/// backed by NSEvent local + global monitors and diagnostic logging.
@MainActor
final class GlobalHotkeyManager {
    static let shared = GlobalHotkeyManager()

    private var hotKeyRef: EventHotKeyRef?
    private var prefsHotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var currentPreset: HotkeyPreset = .optionD
    private var lastTriggerAt: CFAbsoluteTime = 0.0
    private var lastPrefsTriggerAt: CFAbsoluteTime = 0.0

    var onOpenPreferences: (() -> Void)?

    private init() {}

    func register(preset: HotkeyPreset) {
        unregister()
        currentPreset = preset

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let target = GetEventDispatcherTarget()
        let installStatus = InstallEventHandler(
            target,
            daisyHotKeyCallback,
            1,
            &eventType,
            nil,
            &eventHandlerRef
        )

        let hotKeyID = EventHotKeyID(signature: OSType(0x44414953), id: 1) // 'DAIS'
        let regStatus = RegisterEventHotKey(
            preset.keyCode,
            preset.modifiers,
            hotKeyID,
            target,
            0,
            &hotKeyRef
        )

        // Register Option + Comma (Option + ,) everywhere to open Daisy Preferences immediately
        let prefsHotKeyID = EventHotKeyID(signature: OSType(0x44414953), id: 2)
        RegisterEventHotKey(
            UInt32(kVK_ANSI_Comma),
            UInt32(optionKey),
            prefsHotKeyID,
            target,
            0,
            &prefsHotKeyRef
        )

        // Fallback NSEvent monitors so local Daisy windows and permissive global contexts also work cleanly
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let flags = event.modifierFlags.intersection([.option, .command, .control, .shift])
                if event.keyCode == UInt16(kVK_ANSI_Comma) && flags == .option {
                    self.triggerPreferences(source: "NSEvent.global")
                    return
                }
                if self.currentPreset.matches(event: event) {
                    self.triggerActivation(source: "NSEvent.global")
                }
            }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            let flags = event.modifierFlags.intersection([.option, .command, .control, .shift])
            if event.keyCode == UInt16(kVK_ANSI_Comma) && flags == .option {
                self.triggerPreferences(source: "NSEvent.local")
                return nil
            }
            if self.currentPreset.matches(event: event) {
                self.triggerActivation(source: "NSEvent.local")
                return nil
            }
            return event
        }

        if installStatus == noErr && regStatus == noErr {
            let msg = "Active (\(preset.shortLabel) • OSStatus=0)"
            DaisyStore.shared.hotkeyStatusText = msg
            Self.appendHotkeyLog("Registered \(preset.label) on EventDispatcherTarget: install=\(installStatus) reg=\(regStatus)")
        } else {
            let err = "Error (\(preset.shortLabel): install=\(installStatus), reg=\(regStatus))"
            DaisyStore.shared.hotkeyStatusText = err
            Self.appendHotkeyLog("ERROR registering \(preset.label): install=\(installStatus) reg=\(regStatus)")
        }
    }

    func triggerActivation(source: String) {
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastTriggerAt < 0.22 {
            return
        }
        lastTriggerAt = now
        Self.appendHotkeyLog("Hotkey triggered via \(source) [preset=\(currentPreset.shortLabel)]")
        DaisyStore.shared.toggleActivation()
    }

    func triggerPreferences(source: String) {
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastPrefsTriggerAt < 0.25 {
            return
        }
        lastPrefsTriggerAt = now
        Self.appendHotkeyLog("Preferences shortcut (Option+,) triggered via \(source)")
        onOpenPreferences?()
    }

    func unregister() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        if let prefsHotKeyRef {
            UnregisterEventHotKey(prefsHotKeyRef)
            self.prefsHotKeyRef = nil
        }
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
        if let globalMonitor {
            NSEvent.removeMonitor(globalMonitor)
            self.globalMonitor = nil
        }
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
    }

    static func appendHotkeyLog(_ line: String) {
        let logDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Daisy")
        try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let logFile = logDir.appendingPathComponent("hotkey_debug.log")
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

private let daisyHotKeyCallback: EventHandlerUPP = { _, eventRef, _ in
    var hkID = EventHotKeyID()
    if let eventRef {
        GetEventParameter(
            eventRef,
            EventParamName(kEventParamDirectObject),
            EventParamType(typeEventHotKeyID),
            nil,
            MemoryLayout<EventHotKeyID>.size,
            nil,
            &hkID
        )
    }
    let id = hkID.id
    DispatchQueue.main.async {
        Task { @MainActor in
            if id == 2 {
                GlobalHotkeyManager.shared.triggerPreferences(source: "Carbon")
            } else {
                GlobalHotkeyManager.shared.triggerActivation(source: "Carbon")
            }
        }
    }
    return noErr
}
