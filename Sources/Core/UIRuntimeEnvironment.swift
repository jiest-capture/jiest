import AppKit

enum UIRuntimeEnvironment {
    static let isUnitTestHost: Bool = {
        let environment = ProcessInfo.processInfo.environment
        return environment["XCTestConfigurationFilePath"] != nil
            || environment["XCTestBundlePath"] != nil
            || NSClassFromString("XCTestCase") != nil
    }()

    @MainActor static let pasteboard: NSPasteboard = isUnitTestHost ? .withUniqueName() : .general

    // AppKit can order windows implicitly when grouping tabs or presenting a sheet.
    @MainActor static func isolateTestWindow(_ window: NSWindow) {
        guard isUnitTestHost else { return }
        window.ignoresMouseEvents = true
        window.alphaValue = 0
        window.animationBehavior = .none
    }
}
