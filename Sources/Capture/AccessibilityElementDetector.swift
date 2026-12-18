import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import Foundation

/// 线程安全的 PID 短期退避黑名单：
/// 当某个 PID 连续 2 次查询耗时 > 45ms 或返回 `.cannotComplete` 时，5 秒内跳过该 PID，
/// 防止 Electron / Chrome / 无响应进程阻塞后台探测队列。
private final class PIDBackoffTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var consecutiveFailureCount: [pid_t: Int] = [:]
    private var blacklistUntil: [pid_t: CFAbsoluteTime] = [:]

    private let slowThresholdSeconds: TimeInterval = 0.045
    private let failureLimit: Int = 2
    private let backoffDurationSeconds: TimeInterval = 5.0

    func isBlacklisted(_ pid: pid_t, now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        guard let expiry = blacklistUntil[pid] else {
            return false
        }
        if now >= expiry {
            blacklistUntil.removeValue(forKey: pid)
            consecutiveFailureCount.removeValue(forKey: pid)
            return false
        }
        return true
    }

    func recordOutcome(
        pid: pid_t,
        elapsed: TimeInterval,
        error: AXError,
        now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    ) {
        guard pid > 0 else { return }

        lock.lock()
        defer { lock.unlock() }

        let isProblematic = (elapsed > slowThresholdSeconds) || (error == .cannotComplete)
        if isProblematic {
            let nextCount = (consecutiveFailureCount[pid] ?? 0) + 1
            if nextCount >= failureLimit {
                blacklistUntil[pid] = now + backoffDurationSeconds
                consecutiveFailureCount[pid] = 0
            } else {
                consecutiveFailureCount[pid] = nextCount
            }
        } else {
            consecutiveFailureCount[pid] = 0
        }
    }

    func reset() {
        lock.lock()
        consecutiveFailureCount.removeAll()
        blacklistUntil.removeAll()
        lock.unlock()
    }
}

/// 异步无阻塞的 Accessibility 控件层级探测器。
///
/// 所有 `AXUIElementCopyElementAtPosition` 及父链回溯均在独立串行后台队列执行，
/// 主线程调用 `elementChain(atAppKitPoint:forceRefresh:)` 立即返回最新缓存，杜绝光标冻结。
@MainActor
public final class AccessibilityElementDetector {
    private var lastQueryTimestamp: TimeInterval = 0
    private var lastQueryPoint: CGPoint = .zero
    private var cachedChain: [DetectedUIElement] = []
    private var requestID: UInt64 = 0

    private let workerQueue = DispatchQueue(label: "com.jiest.ax.detector", qos: .userInteractive)
    private let backoffTracker = PIDBackoffTracker()

    /// 后台探测完成且仍为最新请求时回调，通知叠加层刷新高亮框。
    public var onChainUpdated: (@MainActor ([DetectedUIElement]) -> Void)?

    public static let throttleInterval: TimeInterval = 0.030
    public static let minElementDimension: CGFloat = 10.0
    private static let movementThreshold: CGFloat = 4.0
    private static let maxChainDepth: Int = 10
    private nonisolated static let messagingTimeoutSeconds: Float = 0.05

    public init() {}

    public static var isAccessibilityTrusted: Bool {
        if HelperProcessSupervisor.shared.isHelperAvailable {
            return HelperProcessSupervisor.shared.lastKnownPermissionStatus.accessibilityGranted
                || HelperProcessSupervisor.shared.checkPermissionsSync().accessibilityGranted
        }
        return AXIsProcessTrusted()
    }
    public var isAuthorized: Bool { Self.isAccessibilityTrusted }

    /// 立即返回最新 `cachedChain`（绝不阻塞主线程），满足节流/位移/强刷条件时异步派发后台 AX 探测。
    public func elementChain(
        atAppKitPoint appKitScreenPoint: CGPoint,
        forceRefresh: Bool = false
    ) -> [DetectedUIElement] {
        guard isAuthorized else {
            if !cachedChain.isEmpty {
                cachedChain = []
            }
            return []
        }

        let snapshot = cachedChain
        let now = CFAbsoluteTimeGetCurrent()
        let elapsed = now - lastQueryTimestamp
        let movedDistance = hypot(
            appKitScreenPoint.x - lastQueryPoint.x,
            appKitScreenPoint.y - lastQueryPoint.y
        )

        let shouldDispatch = forceRefresh
            || lastQueryTimestamp == 0
            || elapsed >= Self.throttleInterval
            || movedDistance >= Self.movementThreshold

        if shouldDispatch {
            lastQueryTimestamp = now
            lastQueryPoint = appKitScreenPoint
            requestID &+= 1

            let currentRequestID = requestID
            let primaryHeight = primaryDisplayHeight()
            let minDimension = Self.minElementDimension
            let maxDepth = Self.maxChainDepth
            let ownPID = ProcessInfo.processInfo.processIdentifier
            let tracker = backoffTracker
            let useHelper = HelperProcessSupervisor.shared.isHelperAvailable

            workerQueue.async { [weak self] in
                let result: [DetectedUIElement]
                if useHelper {
                    result = Self.detectChainViaHelper(
                        appKitPoint: appKitScreenPoint,
                        primaryDisplayHeight: primaryHeight,
                        minElementDimension: minDimension,
                        maxChainDepth: maxDepth,
                        ownPID: ownPID
                    )
                } else {
                    result = Self.detectChainOffMainThread(
                        appKitPoint: appKitScreenPoint,
                        primaryDisplayHeight: primaryHeight,
                        minElementDimension: minDimension,
                        maxChainDepth: maxDepth,
                        ownPID: ownPID,
                        backoffTracker: tracker
                    )
                }

                Task { @MainActor [weak self] in
                    guard let self, self.requestID == currentRequestID else { return }
                    self.cachedChain = result
                    self.onChainUpdated?(result)
                }
            }
        }

        return snapshot
    }

    private nonisolated static func detectChainViaHelper(
        appKitPoint: CGPoint,
        primaryDisplayHeight: CGFloat,
        minElementDimension: CGFloat,
        maxChainDepth: Int,
        ownPID: pid_t
    ) -> [DetectedUIElement] {
        guard let resp = HelperProcessSupervisor.shared.sendSync(
            .detectAXElementChain(
                appKitPoint: HelperPointDTO(appKitPoint),
                primaryDisplayHeight: Double(primaryDisplayHeight),
                minElementDimension: Double(minElementDimension),
                maxChainDepth: maxChainDepth,
                callerPID: ownPID
            ),
            timeoutSeconds: 0.4
        ),
        resp.ok,
        case .axElements(let dtos) = resp.payload else {
            return []
        }
        return dtos.map { dto in
            DetectedUIElement(
                role: dto.role,
                subrole: dto.subrole,
                title: dto.title,
                screenFrame: dto.screenFrame.cgRect,
                ownerPID: dto.ownerPID,
                depthFromLeaf: dto.depthFromLeaf
            )
        }
    }

    public func resetCache() {
        requestID &+= 1
        cachedChain = []
        lastQueryTimestamp = 0
        lastQueryPoint = .zero
        backoffTracker.reset()
    }

    // MARK: - Primary Screen Height

    private func primaryDisplayHeight() -> CGFloat {
        NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height
            ?? NSScreen.screens.first?.frame.height
            ?? 900.0
    }

    // MARK: - Background AX IPC (Nonisolated)

    private nonisolated static func detectChainOffMainThread(
        appKitPoint: CGPoint,
        primaryDisplayHeight: CGFloat,
        minElementDimension: CGFloat,
        maxChainDepth: Int,
        ownPID: pid_t,
        backoffTracker: PIDBackoffTracker
    ) -> [DetectedUIElement] {
        let startTime = CFAbsoluteTimeGetCurrent()
        let quartzPoint = CGPoint(x: appKitPoint.x, y: primaryDisplayHeight - appKitPoint.y)

        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, messagingTimeoutSeconds)

        var hitElementRef: AXUIElement?
        let hitError = AXUIElementCopyElementAtPosition(
            systemWide,
            Float(quartzPoint.x),
            Float(quartzPoint.y),
            &hitElementRef
        )
        guard hitError == .success, let hitElement = hitElementRef else {
            return []
        }

        var pid: pid_t = 0
        let pidError = AXUIElementGetPid(hitElement, &pid)
        guard pidError == .success, pid > 0, pid != ownPID else {
            return []
        }

        if backoffTracker.isBlacklisted(pid, now: startTime) {
            return []
        }

        AXUIElementSetMessagingTimeout(hitElement, messagingTimeoutSeconds)

        var chain: [DetectedUIElement] = []
        var current: AXUIElement? = hitElement
        var depth = 0
        var lastError: AXError = .success

        while let element = current, depth < maxChainDepth {
            AXUIElementSetMessagingTimeout(element, messagingTimeoutSeconds)

            if let detected = makeDetectedElement(
                from: element,
                pid: pid,
                depthFromLeaf: depth,
                primaryDisplayHeight: primaryDisplayHeight,
                minElementDimension: minElementDimension,
                lastError: &lastError
            ) {
                if !isDuplicateFrame(detected.screenFrame, in: chain) {
                    chain.append(detected)
                }
            }

            if lastError == .cannotComplete {
                break
            }

            var parentRef: CFTypeRef?
            let parentError = AXUIElementCopyAttributeValue(
                element,
                kAXParentAttribute as CFString,
                &parentRef
            )
            if parentError == .cannotComplete {
                lastError = .cannotComplete
                break
            }
            guard parentError == .success,
                  let parentValue = parentRef,
                  CFGetTypeID(parentValue) == AXUIElementGetTypeID()
            else {
                break
            }

            let nextEl = unsafeDowncast(parentValue, to: AXUIElement.self)
            let nextRole = copyStringAttribute(nextEl, attribute: kAXRoleAttribute as CFString)
            if nextRole == kAXApplicationRole as String || nextRole == "AXSystemWide" {
                break
            }

            current = nextEl
            depth += 1

            if CFAbsoluteTimeGetCurrent() - startTime > TimeInterval(messagingTimeoutSeconds) {
                break
            }
        }

        let elapsed = CFAbsoluteTimeGetCurrent() - startTime
        backoffTracker.recordOutcome(pid: pid, elapsed: elapsed, error: lastError)

        return chain
    }

    private nonisolated static func makeDetectedElement(
        from element: AXUIElement,
        pid: pid_t,
        depthFromLeaf: Int,
        primaryDisplayHeight: CGFloat,
        minElementDimension: CGFloat,
        lastError: inout AXError
    ) -> DetectedUIElement? {
        var posRef: CFTypeRef?
        let posErr = AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef)
        if posErr == .cannotComplete {
            lastError = .cannotComplete
            return nil
        }

        var sizeRef: CFTypeRef?
        let sizeErr = AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef)
        if sizeErr == .cannotComplete {
            lastError = .cannotComplete
            return nil
        }

        guard posErr == .success,
              sizeErr == .success,
              let posVal = posRef,
              let sizeVal = sizeRef,
              CFGetTypeID(posVal) == AXValueGetTypeID(),
              CFGetTypeID(sizeVal) == AXValueGetTypeID()
        else {
            return nil
        }

        var quartzOrigin = CGPoint.zero
        var size = CGSize.zero
        let posAX = unsafeDowncast(posVal, to: AXValue.self)
        let sizeAX = unsafeDowncast(sizeVal, to: AXValue.self)
        guard AXValueGetValue(posAX, .cgPoint, &quartzOrigin),
              AXValueGetValue(sizeAX, .cgSize, &size),
              size.width.isFinite,
              size.height.isFinite,
              size.width >= minElementDimension,
              size.height >= minElementDimension
        else {
            return nil
        }

        let appKitOriginY = primaryDisplayHeight - quartzOrigin.y - size.height
        let appKitFrame = CGRect(
            x: quartzOrigin.x,
            y: appKitOriginY,
            width: size.width,
            height: size.height
        )

        let role = copyStringAttribute(element, attribute: kAXRoleAttribute as CFString) ?? "AXElement"
        let subrole = copyStringAttribute(element, attribute: kAXSubroleAttribute as CFString)
        let title = copyStringAttribute(element, attribute: kAXTitleAttribute as CFString)
            ?? copyStringAttribute(element, attribute: kAXDescriptionAttribute as CFString)

        return DetectedUIElement(
            role: role,
            subrole: subrole,
            title: title,
            screenFrame: appKitFrame,
            ownerPID: pid,
            depthFromLeaf: depthFromLeaf
        )
    }

    private nonisolated static func copyStringAttribute(
        _ element: AXUIElement,
        attribute: CFString
    ) -> String? {
        var valueRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute, &valueRef)
        guard err == .success, let str = valueRef as? String else {
            return nil
        }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private nonisolated static func isDuplicateFrame(
        _ frame: CGRect,
        in chain: [DetectedUIElement]
    ) -> Bool {
        let tolerance: CGFloat = 2.0
        return chain.contains { existing in
            abs(existing.screenFrame.origin.x - frame.origin.x) <= tolerance &&
            abs(existing.screenFrame.origin.y - frame.origin.y) <= tolerance &&
            abs(existing.screenFrame.size.width - frame.size.width) <= tolerance &&
            abs(existing.screenFrame.size.height - frame.size.height) <= tolerance
        }
    }
}
