import AppKit
import Foundation

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private(set) var coordinator: AppCoordinator?
    private var pendingURLs: [URL] = []

    static var isRunningUnitTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        bootstrap(with: AppBootstrap.makeCoordinator(), isUnitTestHost: Self.isRunningUnitTests)
    }

    func bootstrap(with coordinator: AppCoordinator, isUnitTestHost: Bool) {
        self.coordinator = coordinator
        coordinator.start(isUnitTestHost: isUnitTestHost)
        flushPendingURLs()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        handleOpenURLs(urls)
    }

    func handleOpenURLs(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        guard let coordinator else {
            pendingURLs.append(contentsOf: urls)
            return
        }
        for url in urls {
            coordinator.handleIncomingURL(url)
        }
    }

    private func flushPendingURLs() {
        guard let coordinator, !pendingURLs.isEmpty else { return }
        let urlsToProcess = pendingURLs
        pendingURLs.removeAll()
        for url in urlsToProcess {
            coordinator.handleIncomingURL(url)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            coordinator?.bringEditorToFront()
        }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        coordinator?.systemServices.hotkeys.unregisterAll()
    }
}
