import AppKit
import CoreSpotlight
import Foundation

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private(set) var coordinator: AppCoordinator?
    private var pendingURLs: [URL] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Tests construct their own coordinators with isolated preferences and services.
        guard !UIRuntimeEnvironment.isUnitTestHost else { return }
        bootstrap(with: AppBootstrap.makeCoordinator(), isUnitTestHost: false)
    }

    func bootstrap(with coordinator: AppCoordinator, isUnitTestHost: Bool) {
        self.coordinator = coordinator
        coordinator.start(isUnitTestHost: isUnitTestHost)
        flushPendingURLs()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        handleOpenURLs(urls)
    }

    func application(
        _ application: NSApplication,
        continue userActivity: NSUserActivity,
        restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void
    ) -> Bool {
        guard userActivity.activityType == CSSearchableItemActionType,
              let identifier = userActivity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
              let path = CoreSpotlightIndexer.filePath(fromSpotlightIdentifier: identifier)
        else {
            return false
        }

        if FileManager.default.fileExists(atPath: path) {
            handleOpenURLs([URL(fileURLWithPath: path)])
            return true
        }

        Task {
            await CoreSpotlightIndexer().removeEntries(filePaths: [path])
        }
        return false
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
        guard let coordinator else {
            sender.activate(ignoringOtherApps: true)
            return true
        }
        coordinator.handleApplicationReopen(hasVisibleWindows: flag)
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        coordinator?.recordingTerminationReply { allowed in
            sender.reply(toApplicationShouldTerminate: allowed)
        } ?? .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        if UIRuntimeEnvironment.isUnitTestHost {
            UIRuntimeEnvironment.pasteboard.releaseGlobally()
            return
        }
        coordinator?.prepareForTermination()
    }
}
