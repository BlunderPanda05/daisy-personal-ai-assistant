import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Native macOS Accessibility (`AXUIElement`), Live App Awareness (`NSWorkspace`),
/// and Freefall-derived Drive / Background / Guide / Dry-Run Automation Engine.
@MainActor
final class AXAutomationManager {
    private let ownPID = ProcessInfo.processInfo.processIdentifier
    private let killSwitch: InputKillSwitch
    private let guideOverlay: GuideOverlayPanelController

    private var cachedElements: [Int: AXUIElement] = [:]
    private var cachedAppPID: pid_t = 0
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    var onAppsChanged: (([String: Any]) -> Void)?

    init(killSwitch: InputKillSwitch, guideOverlay: GuideOverlayPanelController) {
        self.killSwitch = killSwitch
        self.guideOverlay = guideOverlay
        installWorkspaceObservers()
    }

    deinit {
        let nc = NSWorkspace.shared.notificationCenter
        for obs in observers { nc.removeObserver(obs) }
    }

    static var isAccessibilityTrusted: Bool { AXIsProcessTrusted() }

    static func requestAccessibilityPrompt() -> Bool {
        // Use string key equivalent to kAXTrustedCheckOptionPrompt for Swift 6 strict concurrency safety
        let opts = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        return AXIsProcessTrustedWithOptions(opts)
    }

    private func installWorkspaceObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        let names: [Notification.Name] = [
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
            NSWorkspace.didActivateApplicationNotification,
        ]
        for name in names {
            let obs = nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.onAppsChanged?(self.runningAppsSnapshot())
                }
            }
            observers.append(obs)
        }
    }

    // MARK: - Live Open App & Frontmost Window Awareness
    func runningAppsSnapshot() -> [String: Any] {
        let ws = NSWorkspace.shared
        let front = ws.frontmostApplication
        let visibleApps = ws.runningApplications.filter { app in
            app.processIdentifier != ownPID
                && (app.activationPolicy == .regular || app.activationPolicy == .accessory)
                && !(app.localizedName ?? "").isEmpty
        }

        let appRows: [[String: Any]] = visibleApps.map { app in
            [
                "name": app.localizedName ?? "App",
                "bundle_id": app.bundleIdentifier ?? "",
                "pid": Int(app.processIdentifier),
                "active": app.isActive,
                "hidden": app.isHidden,
            ]
        }

        var frontTitle = ""
        if let front, front.processIdentifier != ownPID, Self.isAccessibilityTrusted {
            let axApp = AXUIElementCreateApplication(front.processIdentifier)
            if let focusedWin = axNode(axApp, kAXFocusedWindowAttribute),
               let t = axString(focusedWin, kAXTitleAttribute) {
                frontTitle = t
            }
        }

        return [
            "ok": true,
            "ax_trusted": Self.isAccessibilityTrusted,
            "frontmost_app": front?.localizedName ?? "",
            "window_title": frontTitle,
            "apps": appRows,
        ]
    }

    func findRunningApp(_ query: String) -> NSRunningApplication? {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else {
            let front = NSWorkspace.shared.frontmostApplication
            return (front?.processIdentifier == ownPID) ? nil : front
        }

        let candidates = NSWorkspace.shared.runningApplications.filter { $0.processIdentifier != ownPID }
        if let exact = candidates.first(where: {
            ($0.localizedName?.lowercased() == q) || ($0.bundleIdentifier?.lowercased() == q)
        }) {
            return exact
        }
        return candidates.first(where: {
            let n = $0.localizedName?.lowercased() ?? ""
            let b = $0.bundleIdentifier?.lowercased() ?? ""
            return n.contains(q) || q.contains(n) || b.contains(q)
        })
    }

    func quitApp(appName: String, bundleId: String, pid: Int, force: Bool) -> [String: Any] {
        var target: NSRunningApplication?
        if pid > 0 {
            target = NSRunningApplication(processIdentifier: pid_t(pid))
        }
        if target == nil && !bundleId.isEmpty {
            target = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first
        }
        if target == nil {
            target = findRunningApp(appName)
        }
        guard let app = target, app.processIdentifier != ownPID else {
            return ["ok": false, "error": "\(appName) is not currently running."]
        }

        let resolvedName = app.localizedName ?? appName
        let ok = force ? app.forceTerminate() : app.terminate()
        if ok {
            return ["ok": true, "quit": resolvedName, "pid": Int(app.processIdentifier)]
        }

        // AppleScript fallback if terminate() returned false
        let escaped = resolvedName.replacingOccurrences(of: "\"", with: "\\\"")
        if let script = NSAppleScript(source: "tell application \"\(escaped)\" to quit") {
            var err: NSDictionary?
            script.executeAndReturnError(&err)
            if err == nil {
                return ["ok": true, "quit": resolvedName, "via": "applescript"]
            }
        }
        return ["ok": false, "error": "Failed to close \(resolvedName)."]
    }

    // MARK: - AXUIElement Perception
    func inspectAXTree(appName: String, maxElements: Int = 80) -> [String: Any] {
        guard Self.isAccessibilityTrusted else {
            return [
                "ok": false,
                "ax_trusted": false,
                "error": "Accessibility permission required. Enable Daisy in System Settings → Privacy & Security → Accessibility."
            ]
        }

        let app = appName.isEmpty ? findRunningApp("") : findRunningApp(appName)
        guard let targetApp = app else {
            return ["ok": false, "error": "Target app '\(appName)' is not running."]
        }

        let pid = targetApp.processIdentifier
        let axApp = AXUIElementCreateApplication(pid)
        var roots: [AXUIElement] = []
        if let fw = axNode(axApp, kAXFocusedWindowAttribute) { roots.append(fw) }
        if let mw = axNode(axApp, kAXMainWindowAttribute), !roots.contains(where: { CFEqual($0, mw) }) { roots.append(mw) }
        if roots.isEmpty, let wins = axAttr(axApp, kAXWindowsAttribute) as? [AXUIElement] {
            roots.append(contentsOf: wins.prefix(2))
        }
        if roots.isEmpty { roots.append(axApp) }

        let actionableRoles: Set<String> = [
            "AXButton", "AXCheckBox", "AXRadioButton", "AXMenuItem", "AXMenuButton",
            "AXPopUpButton", "AXLink", "AXDisclosureTriangle", "AXTab",
            "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXSecureTextField",
            "AXSlider", "AXRow"
        ]

        cachedElements.removeAll()
        cachedAppPID = pid

        var rows: [[String: Any]] = []
        var stack: [AXUIElement] = roots.reversed()
        var visited = 0
        var nextId = 1

        while let el = stack.popLast(), visited < 4000, rows.count < maxElements {
            visited += 1
            let role = axString(el, kAXRoleAttribute) ?? ""
            let subrole = axString(el, kAXSubroleAttribute) ?? ""
            let isSecure = role == "AXSecureTextField" || subrole == "AXSecureTextField"

            if actionableRoles.contains(role), let frame = axFrame(el), frame.width > 2, frame.height > 2 {
                let title = axString(el, kAXTitleAttribute) ?? ""
                let label = axString(el, kAXDescriptionAttribute) ?? ""
                let placeholder = axString(el, "AXPlaceholderValue") ?? ""
                let val = isSecure ? "" : (axString(el, kAXValueAttribute) ?? "")
                let enabled = (axAttr(el, kAXEnabledAttribute) as? Bool) ?? true

                let id = nextId
                nextId += 1
                cachedElements[id] = el

                var item: [String: Any] = [
                    "id": id,
                    "role": role,
                    "enabled": enabled,
                    "x": Int(frame.minX),
                    "y": Int(frame.minY),
                    "w": Int(frame.width),
                    "h": Int(frame.height),
                    "cx": Int(frame.midX),
                    "cy": Int(frame.midY),
                ]
                if !title.isEmpty { item["title"] = String(title.prefix(80)) }
                if !label.isEmpty { item["label"] = String(label.prefix(80)) }
                if !placeholder.isEmpty { item["placeholder"] = String(placeholder.prefix(60)) }
                if !isSecure && !val.isEmpty { item["value"] = String(val.prefix(80)) }
                rows.append(item)
            }

            if !isSecure, let children = axAttr(el, kAXChildrenAttribute) as? [AXUIElement] {
                for child in children.reversed() {
                    stack.append(child)
                }
            }
        }

        return [
            "ok": true,
            "ax_trusted": true,
            "app": targetApp.localizedName ?? appName,
            "pid": Int(pid),
            "element_count": rows.count,
            "elements": rows,
        ]
    }

    // MARK: - Action Execution (Drive / Background / Guide / Dry-Run)
    func executeAction(payload: [String: Any]) -> [String: Any] {
        let action = (payload["action"] as? String ?? "").lowercased()
        let mode = (payload["mode"] as? String ?? "background").lowercased()
        let appName = payload["app_name"] as? String ?? ""
        let elementId = payload["element_id"] as? Int
        let xOpt = payload["x"] as? Double
        let yOpt = payload["y"] as? Double
        let endXOpt = payload["end_x"] as? Double
        let endYOpt = payload["end_y"] as? Double
        let text = payload["text"] as? String ?? ""
        let keys = payload["keys"] as? [String] ?? []
        let dx = payload["dx"] as? Int ?? 0
        let dy = payload["dy"] as? Int ?? 0

        // Resolve target element frame if element_id given
        let resolvedNode: AXUIElement? = elementId.flatMap { cachedElements[$0] }
        var resolvedFrame: CGRect? = resolvedNode.flatMap { axFrame($0) }
        if resolvedFrame == nil, let x = xOpt, let y = yOpt {
            resolvedFrame = CGRect(x: x - 20, y: y - 20, width: 40, height: 40)
        }
        let targetPoint: CGPoint? = {
            if let f = resolvedFrame { return CGPoint(x: f.midX, y: f.midY) }
            if let x = xOpt, let y = yOpt { return CGPoint(x: x, y: y) }
            return nil
        }()

        // Guide Mode: highlight cleanly without mutating OS
        if mode == "guide" {
            let rect = resolvedFrame ?? CGRect(x: (xOpt ?? 400) - 24, y: (yOpt ?? 300) - 24, width: 48, height: 48)
            let label = payload["label"] as? String ?? "Click here"
            guideOverlay.showHighlight(quartzRect: rect, label: label)
            return [
                "ok": true,
                "via": "guide",
                "highlighted": [Int(rect.minX), Int(rect.minY), Int(rect.width), Int(rect.height)],
            ]
        }

        // Dry-Run Mode: return exact plan without posting OS events
        if mode == "dry-run" {
            return [
                "ok": true,
                "via": "dry-run",
                "planned_action": action,
                "app": appName,
                "element_id": elementId as Any,
                "point": targetPoint.map { [Int($0.x), Int($0.y)] } as Any,
                "keys": keys,
                "text_length": text.count,
            ]
        }

        // Minimize works cleanly via AX even without moving cursor
        if action == "minimize" {
            if let app = findRunningApp(appName) {
                let axApp = AXUIElementCreateApplication(app.processIdentifier)
                if let win = axNode(axApp, kAXFocusedWindowAttribute) ?? axNode(axApp, kAXMainWindowAttribute) {
                    if AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, kCFBooleanTrue) == .success {
                        return ["ok": true, "via": "ax-minimize", "app": app.localizedName ?? appName]
                    }
                }
            }
            // Fallback Cmd+M
            let res = postKeyCombo(["cmd", "m"], toPID: nil)
            return res ? ["ok": true, "via": "cmd-m"] : ["ok": false, "error": "Could not minimize active window."]
        }

        guard Self.isAccessibilityTrusted || CGPreflightPostEventAccess() else {
            return [
                "ok": false,
                "error": "Accessibility permission required. Enable Daisy in System Settings → Privacy & Security → Accessibility."
            ]
        }

        let targetAppObj = appName.isEmpty ? findRunningApp("") : findRunningApp(appName)
        let bgPID: pid_t? = (mode == "background") ? (targetAppObj?.processIdentifier ?? (cachedAppPID > 0 ? cachedAppPID : nil)) : nil

        if mode == "drive" {
            killSwitch.armDrive()
        }
        defer {
            if mode == "drive" {
                killSwitch.disarmDrive()
            }
        }

        switch action {
        case "click", "double_click", "right_click":
            if mode == "background", action == "click", let node = resolvedNode {
                if AXUIElementPerformAction(node, kAXPressAction as CFString) == .success {
                    return ["ok": true, "via": "ax-press"]
                }
            }
            guard let pt = targetPoint else {
                return ["ok": false, "error": "Provide target coordinates (x, y) or a valid element_id."]
            }
            let clicks = (action == "double_click") ? 2 : 1
            let btn: CGMouseButton = (action == "right_click") ? .right : .left
            let ok = postMouseClick(at: pt, button: btn, clickCount: clicks, toPID: bgPID)
            return ok ? ["ok": true, "via": bgPID != nil ? "pid-events" : "hid-events", "point": [Int(pt.x), Int(pt.y)]]
                      : ["ok": false, "error": "Failed to post mouse click."]

        case "move":
            guard let pt = targetPoint else { return ["ok": false, "error": "Missing coordinates."] }
            let ok = postMouseMove(to: pt, toPID: bgPID)
            return ok ? ["ok": true, "via": "hid-move", "point": [Int(pt.x), Int(pt.y)]]
                      : ["ok": false, "error": "Failed to move pointer."]

        case "drag":
            guard let p1 = targetPoint, let ex = endXOpt, let ey = endYOpt else {
                return ["ok": false, "error": "Drag requires start (x,y) and end (end_x,end_y)."]
            }
            let ok = postMouseDrag(from: p1, to: CGPoint(x: ex, y: ey))
            return ok ? ["ok": true, "via": "hid-drag"] : ["ok": false, "error": "Drag failed."]

        case "type_text":
            if mode == "background", let node = resolvedNode {
                AXUIElementPerformAction(node, kAXRaiseAction as CFString)
                _ = AXUIElementSetAttributeValue(node, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                if AXUIElementSetAttributeValue(node, kAXValueAttribute as CFString, text as CFTypeRef) == .success {
                    return ["ok": true, "via": "ax-value"]
                }
            }
            let ok = postUnicodeText(text, toPID: bgPID)
            return ok ? ["ok": true, "via": bgPID != nil ? "pid-unicode" : "hid-unicode", "typed_chars": text.count]
                      : ["ok": false, "error": "Failed to type text."]

        case "press_keys":
            let ok = postKeyCombo(keys, toPID: bgPID)
            return ok ? ["ok": true, "via": bgPID != nil ? "pid-keys" : "hid-keys", "keys": keys]
                      : ["ok": false, "error": "Could not press key combo \(keys)."]

        case "scroll":
            let pt = targetPoint ?? (CGEvent(source: nil)?.location ?? CGPoint(x: 500, y: 400))
            let ok = postScroll(dx: dx, dy: dy, at: pt, toPID: bgPID)
            return ok ? ["ok": true, "via": bgPID != nil ? "pid-scroll" : "hid-scroll", "dy": dy]
                      : ["ok": false, "error": "Scroll failed."]

        default:
            return ["ok": false, "error": "Unknown automation action '\(action)'."]
        }
    }

    // MARK: - Tagged CGEvent Helpers (Always tagged with InputKillSwitch.daisyEventTag)
    private func makeSource() -> CGEventSource? {
        let src = CGEventSource(stateID: .privateState)
        src?.userData = InputKillSwitch.daisyEventTag
        src?.localEventsSuppressionInterval = 0
        return src
    }

    private func deliver(_ ev: CGEvent, toPID pid: pid_t?) {
        ev.setIntegerValueField(.eventSourceUserData, value: InputKillSwitch.daisyEventTag)
        if let pid {
            if let wid = windowID(pid: pid, at: ev.location) {
                ev.setIntegerValueField(CGEventField(rawValue: 91)!, value: Int64(wid))
                ev.setIntegerValueField(CGEventField(rawValue: 92)!, value: Int64(wid))
            }
            ev.postToPid(pid)
        } else {
            ev.post(tap: .cghidEventTap)
        }
    }

    private func postMouseMove(to point: CGPoint, toPID pid: pid_t?) -> Bool {
        guard let ev = CGEvent(mouseEventSource: makeSource(), mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) else {
            return false
        }
        deliver(ev, toPID: pid)
        return true
    }

    private func postMouseClick(at point: CGPoint, button: CGMouseButton, clickCount: Int, toPID pid: pid_t?) -> Bool {
        let src = makeSource()
        let downType: CGEventType = button == .right ? .rightMouseDown : .leftMouseDown
        let upType: CGEventType = button == .right ? .rightMouseUp : .leftMouseUp
        if pid == nil {
            _ = postMouseMove(to: point, toPID: nil)
        }
        for c in 1...clickCount {
            guard let down = CGEvent(mouseEventSource: src, mouseType: downType, mouseCursorPosition: point, mouseButton: button),
                  let up = CGEvent(mouseEventSource: src, mouseType: upType, mouseCursorPosition: point, mouseButton: button) else {
                return false
            }
            down.setIntegerValueField(.mouseEventClickState, value: Int64(c))
            up.setIntegerValueField(.mouseEventClickState, value: Int64(c))
            deliver(down, toPID: pid)
            usleep(18_000)
            deliver(up, toPID: pid)
            if c < clickCount { usleep(30_000) }
        }
        return true
    }

    private func postMouseDrag(from p1: CGPoint, to p2: CGPoint) -> Bool {
        let src = makeSource()
        guard let down = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: p1, mouseButton: .left),
              let drag = CGEvent(mouseEventSource: src, mouseType: .leftMouseDragged, mouseCursorPosition: p2, mouseButton: .left),
              let up = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: p2, mouseButton: .left) else {
            return false
        }
        deliver(down, toPID: nil)
        usleep(35_000)
        deliver(drag, toPID: nil)
        usleep(35_000)
        deliver(up, toPID: nil)
        return true
    }

    private func postUnicodeText(_ text: String, toPID pid: pid_t?) -> Bool {
        let src = makeSource()
        let units = Array(text.utf16)
        // Chunk by 16 UTF-16 code units cleanly
        var idx = 0
        while idx < units.count {
            let end = min(units.count, idx + 16)
            var slice = Array(units[idx..<end])
            guard let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false) else {
                return false
            }
            slice.withUnsafeMutableBufferPointer { buf in
                down.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: buf.baseAddress)
                up.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: buf.baseAddress)
            }
            deliver(down, toPID: pid)
            deliver(up, toPID: pid)
            idx = end
        }
        return true
    }

    private func postScroll(dx: Int, dy: Int, at point: CGPoint, toPID pid: pid_t?) -> Bool {
        guard let ev = CGEvent(scrollWheelEvent2Source: makeSource(), units: .line, wheelCount: 2, wheel1: Int32(dy), wheel2: Int32(dx), wheel3: 0) else {
            return false
        }
        ev.location = point
        deliver(ev, toPID: pid)
        return true
    }

    private func postKeyCombo(_ keys: [String], toPID pid: pid_t?) -> Bool {
        var flags: CGEventFlags = []
        var mainKey: String?
        for raw in keys {
            let k = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            switch k {
            case "cmd", "command", "meta": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "option", "alt": flags.insert(.maskAlternate)
            case "control", "ctrl": flags.insert(.maskControl)
            default: mainKey = k
            }
        }
        guard let key = mainKey, let vk = Self.virtualKeyCode(for: key) else { return false }
        let src = makeSource()
        guard let down = CGEvent(keyboardEventSource: src, virtualKey: vk, keyDown: true),
              let up = CGEvent(keyboardEventSource: src, virtualKey: vk, keyDown: false) else { return false }
        down.flags = flags
        up.flags = flags
        deliver(down, toPID: pid)
        usleep(12_000)
        deliver(up, toPID: pid)
        return true
    }

    private func windowID(pid: pid_t, at p: CGPoint) -> CGWindowID? {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        var fallback: CGWindowID?
        for w in info {
            guard (w[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  (w[kCGWindowLayer as String] as? Int) == 0,
                  let id = w[kCGWindowNumber as String] as? CGWindowID,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { continue }
            let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            if r.contains(p) { return id }
            if fallback == nil { fallback = id }
        }
        return fallback
    }

    // MARK: - Low-level AX Attributes
    private func axAttr(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        var val: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, name as CFString, &val) == .success ? val : nil
    }

    private func axString(_ el: AXUIElement, _ name: String) -> String? {
        guard let v = axAttr(el, name) else { return nil }
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return nil
    }

    private func axNode(_ el: AXUIElement, _ name: String) -> AXUIElement? {
        guard let v = axAttr(el, name), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    private func axFrame(_ el: AXUIElement) -> CGRect? {
        guard let p = axAttr(el, kAXPositionAttribute), let s = axAttr(el, kAXSizeAttribute),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        AXValueGetValue(p as! AXValue, .cgPoint, &pt)
        AXValueGetValue(s as! AXValue, .cgSize, &sz)
        return CGRect(origin: pt, size: sz)
    }

    private static func virtualKeyCode(for key: String) -> CGKeyCode? {
        let map: [String: CGKeyCode] = [
            "a": 0x00, "s": 0x01, "d": 0x02, "f": 0x03, "h": 0x04, "g": 0x05, "z": 0x06, "x": 0x07,
            "c": 0x08, "v": 0x09, "b": 0x0B, "q": 0x0C, "w": 0x0D, "e": 0x0E, "r": 0x0F, "y": 0x10,
            "t": 0x11, "1": 0x12, "2": 0x13, "3": 0x14, "4": 0x15, "6": 0x16, "5": 0x17, "=": 0x18,
            "9": 0x19, "7": 0x1A, "-": 0x1B, "8": 0x1C, "0": 0x1D, "]": 0x1E, "o": 0x1F, "u": 0x20,
            "[": 0x21, "i": 0x22, "p": 0x23, "return": 0x24, "enter": 0x24, "l": 0x25, "j": 0x26,
            "'": 0x27, "k": 0x28, ";": 0x29, "\\": 0x2A, ",": 0x2B, "/": 0x2C, "n": 0x2D, "m": 0x2E,
            ".": 0x2F, "tab": 0x30, "space": 0x31, "`": 0x32, "delete": 0x33, "backspace": 0x33,
            "escape": 0x35, "esc": 0x35, "left": 0x7B, "right": 0x7C, "down": 0x7D, "up": 0x7E,
            "f1": 0x7A, "f2": 0x78, "f3": 0x63, "f4": 0x76, "f5": 0x60, "f6": 0x61,
        ]
        return map[key]
    }
}
