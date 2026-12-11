import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import Foundation

/// Accessibility (`AXUIElement`) hit-tester for smart UI component capture (M2-5).
///
/// Queries the system-wide Accessibility tree at a global screen point and returns a deduplicated
/// hierarchy chain `[leafElement, parentElement, ..., windowElement]` so the user can hover over
/// buttons/cards/toolbars and press `Tab` to cycle upward through parent containers.
@MainActor
public final class AccessibilityElementDetector {
    private var lastQueryTimestamp: TimeInterval = 0
    private var lastQueryPoint: CGPoint = .zero
    private var cachedChain: [DetectedUIElement] = []

    public static let throttleInterval: TimeInterval = 0.030
    public static let minElementDimension: CGFloat = 10.0

    public init() {}

    /// Returns whether Accessibility permission is currently granted.
    public var isAuthorized: Bool {
        AXIsProcessTrusted()
    }

    /// Queries the UI element hierarchy under `appKitScreenPoint` (bottom-left global coordinates),
    /// throttled to ~30ms to keep 120Hz cursor tracking smooth.
    public func elementChain(atAppKitPoint appKitScreenPoint: CGPoint, forceRefresh: Bool = false) -> [DetectedUIElement] {
        guard AXIsProcessTrusted() else { return [] }

        let now = ProcessInfo.processInfo.systemUptime
        let dist = hypot(appKitScreenPoint.x - lastQueryPoint.x, appKitScreenPoint.y - lastQueryPoint.y)
        if !forceRefresh && (now - lastQueryTimestamp) < Self.throttleInterval && dist < 4.0 {
            return cachedChain
        }

        lastQueryTimestamp = now
        lastQueryPoint = appKitScreenPoint

        let primaryScreenHeight = NSScreen.screens.first?.frame.height ?? NSScreen.main?.frame.height ?? 900.0
        let cgPoint = CGPoint(
            x: appKitScreenPoint.x,
            y: primaryScreenHeight - appKitScreenPoint.y
        )

        let systemWide = AXUIElementCreateSystemWide()
        var elementRef: AXUIElement?
        let status = AXUIElementCopyElementAtPosition(
            systemWide,
            Float(cgPoint.x),
            Float(cgPoint.y),
            &elementRef
        )
        guard status == .success, let leaf = elementRef else {
            cachedChain = []
            return []
        }

        var pid: pid_t = 0
        AXUIElementGetPid(leaf, &pid)
        // Skip Jiest's own overlay windows.
        if pid == ProcessInfo.processInfo.processIdentifier {
            cachedChain = []
            return []
        }

        var chain: [DetectedUIElement] = []
        var seenRects: [CGRect] = []
        var current: AXUIElement? = leaf
        var depth = 0
        let maxDepth = 10

        while let el = current, depth < maxDepth {
            if let cgFrame = Self.readFrame(of: el),
               cgFrame.width >= Self.minElementDimension,
               cgFrame.height >= Self.minElementDimension {
                let appKitFrame = CGRect(
                    x: cgFrame.minX,
                    y: primaryScreenHeight - cgFrame.maxY,
                    width: cgFrame.width,
                    height: cgFrame.height
                )

                // Deduplicate wrappers that share nearly identical bounds with the previous element.
                let isDuplicate = seenRects.contains { existing in
                    abs(existing.minX - appKitFrame.minX) < 2.0
                        && abs(existing.minY - appKitFrame.minY) < 2.0
                        && abs(existing.width - appKitFrame.width) < 2.0
                        && abs(existing.height - appKitFrame.height) < 2.0
                }
                if !isDuplicate {
                    let role = Self.readStringAttribute(kAXRoleAttribute, of: el) ?? "AXElement"
                    let subrole = Self.readStringAttribute(kAXSubroleAttribute, of: el)
                    let title = Self.readStringAttribute(kAXTitleAttribute, of: el)
                        ?? Self.readStringAttribute(kAXDescriptionAttribute, of: el)

                    chain.append(DetectedUIElement(
                        role: role,
                        subrole: subrole,
                        title: title,
                        screenFrame: appKitFrame,
                        ownerPID: pid,
                        depthFromLeaf: depth
                    ))
                    seenRects.append(appKitFrame)
                }
            }

            var parentRef: CFTypeRef?
            let pStatus = AXUIElementCopyAttributeValue(el, kAXParentAttribute as CFString, &parentRef)
            guard pStatus == .success, let parent = parentRef, CFGetTypeID(parent) == AXUIElementGetTypeID() else {
                break
            }
            let nextEl = unsafeDowncast(parent, to: AXUIElement.self)
            let nextRole = Self.readStringAttribute(kAXRoleAttribute, of: nextEl)
            if nextRole == kAXApplicationRole as String || nextRole == "AXSystemWide" {
                break
            }
            current = nextEl
            depth += 1
        }

        cachedChain = chain
        return chain
    }

    public func resetCache() {
        cachedChain = []
        lastQueryTimestamp = 0
    }

    // MARK: - AX Attribute Helpers

    private static func readFrame(of element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef,
              let sizeVal = sizeRef,
              CFGetTypeID(posVal) == AXValueGetTypeID(),
              CFGetTypeID(sizeVal) == AXValueGetTypeID() else {
            return nil
        }

        var origin = CGPoint.zero
        var size = CGSize.zero
        let posAX = unsafeDowncast(posVal, to: AXValue.self)
        let sizeAX = unsafeDowncast(sizeVal, to: AXValue.self)
        guard AXValueGetValue(posAX, .cgPoint, &origin),
              AXValueGetValue(sizeAX, .cgSize, &size) else {
            return nil
        }
        return CGRect(origin: origin, size: size)
    }

    private static func readStringAttribute(_ attribute: String, of element: AXUIElement) -> String? {
        var valueRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &valueRef) == .success,
              let str = valueRef as? String else {
            return nil
        }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
