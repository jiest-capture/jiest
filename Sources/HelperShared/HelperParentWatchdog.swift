import Foundation

enum HelperParentWatchdog {
    static func run(
        interval: Duration = .seconds(2),
        parentIsGone: @Sendable () -> Bool,
        shutdown: @Sendable () async -> Void,
        terminate: @MainActor @Sendable () -> Void
    ) async {
        while !Task.isCancelled {
            do { try await Task.sleep(for: interval) } catch { return }
            guard parentIsGone() else { continue }
            await shutdown()
            await terminate()
            return
        }
    }
}
