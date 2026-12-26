import AppKit
import CoreGraphics
import Foundation

/// Listen-only hardware kill switch ported from Freefall (`InputTap.swift` + `killswitch.py`).
/// Fires `onAbort` immediately when Esc is pressed twice within 1.0s, OR when the user
/// physically moves the mouse / presses a key during automated Drive execution.
@MainActor
final class InputKillSwitch {
    static let daisyEventTag: Int64 = 0x44414953 // 'DAIS'

    var onAbort: ((String) -> Void)?
    private(set) var isTapActive: Bool = false
    private(set) var lastTapError: String? = nil

    private var isDriving: Bool = false
    private var driveStartedAt: CFAbsoluteTime = 0
    private var anchorPoint: CGPoint?
    private var lastEscTime: CFAbsoluteTime?

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var localKeyMonitor: Any?

    func armDrive() {
        isDriving = true
        driveStartedAt = CFAbsoluteTimeGetCurrent()
        anchorPoint = CGEvent(source: nil)?.location
    }

    func disarmDrive() {
        isDriving = false
        anchorPoint = nil
    }

    @discardableResult
    func start() -> Bool {
        stop()

        // Local monitor guarantees double-Esc works inside Daisy windows even without Input Monitoring
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                self?.recordEscapePress()
            }
            return event
        }

        let types: [CGEventType] = [
            .keyDown, .leftMouseDown, .rightMouseDown, .mouseMoved, .scrollWheel
        ]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        let ref = Unmanaged.passUnretained(self).toOpaque()

        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else { return Unmanaged.passUnretained(event) }
            let userData = event.getIntegerValueField(.eventSourceUserData)
            if userData == InputKillSwitch.daisyEventTag {
                return Unmanaged.passUnretained(event)
            }
            let kc = type == .keyDown ? Int64(event.getIntegerValueField(.keyboardEventKeycode)) : -1
            let loc = event.location
            let me = Unmanaged<InputKillSwitch>.fromOpaque(userInfo).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                Task { @MainActor in
                    if let tap = me.eventTap {
                        CGEvent.tapEnable(tap: tap, enable: true)
                    }
                }
                return Unmanaged.passUnretained(event)
            }
            Task { @MainActor in
                me.handleHardwareEvent(type: type, keyCode: kc, location: loc)
            }
            return Unmanaged.passUnretained(event)
        }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: ref
        ) else {
            isTapActive = false
            lastTapError = "Grant Accessibility/Input Monitoring for global double-Esc kill switch."
            return false
        }

        CGEvent.tapEnable(tap: tap, enable: true)
        guard CGEvent.tapIsEnabled(tap: tap) else {
            CFMachPortInvalidate(tap)
            isTapActive = false
            lastTapError = "macOS keeps global Input Tap disabled (grant Input Monitoring / Accessibility)."
            return false
        }

        let src = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        self.eventTap = tap
        self.runLoopSource = src
        self.isTapActive = true
        self.lastTapError = nil
        return true
    }

    func stop() {
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let src = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
        }
        eventTap = nil
        runLoopSource = nil
        isTapActive = false
    }

    func recordEscapePress() {
        let now = CFAbsoluteTimeGetCurrent()
        if let prev = lastEscTime, (now - prev) <= 1.0 {
            lastEscTime = nil
            disarmDrive()
            onAbort?("Esc pressed twice within 1s")
            return
        }
        lastEscTime = now
    }

    private func handleHardwareEvent(type: CGEventType, keyCode: Int64, location: CGPoint) {
        if type == .keyDown && keyCode == 53 {
            recordEscapePress()
            return
        }
        guard isDriving else { return }
        // Brief 120ms grace after Drive starts so OS focus transitions don't self-abort
        if (CFAbsoluteTimeGetCurrent() - driveStartedAt) < 0.12 { return }

        if type == .mouseMoved {
            if let anchor = anchorPoint {
                let dist = hypot(location.x - anchor.x, location.y - anchor.y)
                if dist >= 18.0 {
                    disarmDrive()
                    onAbort?("Physical mouse movement detected")
                }
            } else {
                anchorPoint = location
            }
        } else if type == .leftMouseDown || type == .rightMouseDown || type == .scrollWheel || type == .keyDown {
            disarmDrive()
            onAbort?("Physical user input detected during Drive mode")
        }
    }
}
