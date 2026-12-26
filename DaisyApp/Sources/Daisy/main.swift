import AppKit

let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { DaisyAppDelegate() }
app.delegate = delegate
app.run()
