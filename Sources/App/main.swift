import AppKit

let app = NSApplication.shared
if UIRuntimeEnvironment.isUnitTestHost {
    app.setActivationPolicy(.prohibited)
}
let delegate = AppDelegate()
app.delegate = delegate
app.run()
