import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Execution abstraction for running JavaScript in an external macOS browser tab,
/// enabling deterministic mocking in unit tests alongside live AppleEvents (`NSAppleScript`) in production.
@MainActor
public protocol BrowserJavaScriptExecuting: AnyObject {
    func executeJavaScript(
        _ script: String,
        inBrowserBundleID bundleID: String
    ) async -> Result<String, BrowserAppleScriptError>
}

public enum BrowserAppleScriptError: Error, Sendable, Equatable {
    case unsupportedBrowser(String)
    case appleEventsJavaScriptDisabled(String)
    case executionFailed(String)
}

/// Production AppleEvents runner executing JavaScript in Safari and Chromium-family browsers on macOS.
@MainActor
public final class LiveBrowserJavaScriptExecutor: BrowserJavaScriptExecuting {
    public init() {}

    public func executeJavaScript(
        _ script: String,
        inBrowserBundleID bundleID: String
    ) async -> Result<String, BrowserAppleScriptError> {
        guard let appleScriptSource = Self.buildAppleScript(jsSource: script, bundleID: bundleID) else {
            return .failure(.unsupportedBrowser(bundleID))
        }

        return await Task.detached(priority: .userInitiated) {
            var errorDict: NSDictionary?
            guard let appleScript = NSAppleScript(source: appleScriptSource) else {
                return .failure(.executionFailed("Could not compile AppleScript."))
            }
            let descriptor = appleScript.executeAndReturnError(&errorDict)
            if let errorDict {
                let message = (errorDict[NSAppleScript.errorMessage] as? String)
                    ?? (errorDict[NSAppleScript.errorBriefMessage] as? String)
                    ?? "AppleScript execution error"
                let lowered = message.lowercased()
                if lowered.contains("javascript") && (
                    lowered.contains("turned off")
                        || lowered.contains("allow javascript from apple events")
                        || lowered.contains("not allowed")
                        || lowered.contains("不允许")
                        || lowered.contains("已关闭")
                ) {
                    return .failure(.appleEventsJavaScriptDisabled(message))
                }
                return .failure(.executionFailed(message))
            }
            return .success(descriptor.stringValue ?? "")
        }.value
    }

    public static func buildAppleScript(jsSource: String, bundleID: String) -> String? {
        let escapedJS = escapeForAppleScriptStringLiteral(jsSource)
        let lowered = bundleID.lowercased()

        if BrowserStackUploadBridge.safariFamilyBundleIDs.contains(lowered) {
            return """
            tell application id "\(bundleID)"
                if (count of windows) is 0 then return ""
                return (do JavaScript "\(escapedJS)" in current tab of front window) as text
            end tell
            """
        }

        if lowered == "company.thebrowser.browser" {
            return """
            tell application id "\(bundleID)"
                if (count of windows) is 0 then return ""
                tell front window
                    return (execute active tab javascript "\(escapedJS)") as text
                end tell
            end tell
            """
        }

        if BrowserStackUploadBridge.chromiumFamilyBundleIDs.contains(lowered) {
            return """
            tell application id "\(bundleID)"
                if (count of windows) is 0 then return ""
                return (execute active tab of front window javascript "\(escapedJS)") as text
            end tell
            """
        }

        return nil
    }

    public static func escapeForAppleScriptStringLiteral(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.utf8.count + 32)
        for scalar in raw.unicodeScalars {
            switch scalar {
            case "\\":
                out.append("\\\\")
            case "\"":
                out.append("\\\"")
            case "\n":
                out.append("\\n")
            case "\r":
                out.append("\\r")
            case "\t":
                out.append("\\t")
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }
}

/// Bridges whole-window stack drag-and-drop with both:
/// 1. **Native macOS apps** (WeChat, Feishu, DingTalk, QQ, Slack, Telegram, Discord, Notes, Finder) via pure
///    multi-file `NSURL` drag pasteboard items (`nativeAppPassThrough`), and
/// 2. **Web Browsers** (Safari, Chrome, Edge, Arc, Brave, Chromium, Vivaldi, Opera), supporting both
///    `<input type="file">` and `<div ondrop>` upload zones:
///    - Multi-file controls receive all screenshots in a single batch.
///    - Single-file controls receive screenshots sequentially, waiting for each previous upload (`fetch` /
///      `XMLHttpRequest` / `FileReader` / DOM uploading state) to finish before injecting the next screenshot.
@MainActor
public final class BrowserStackUploadBridge {
    public static let safariFamilyBundleIDs: Set<String> = [
        "com.apple.safari",
        "com.apple.safaritechnologypreview"
    ]

    public static let chromiumFamilyBundleIDs: Set<String> = [
        "com.google.chrome",
        "com.google.chrome.canary",
        "com.google.chrome.beta",
        "com.google.chrome.dev",
        "org.chromium.chromium",
        "com.microsoft.edgemac",
        "com.microsoft.edgemac.beta",
        "com.microsoft.edgemac.dev",
        "com.brave.browser",
        "com.vivaldi.vivaldi",
        "com.operasoftware.opera",
        "company.thebrowser.browser"
    ]

    public static func isSupportedWebBrowser(bundleIdentifier: String?) -> Bool {
        guard let lowered = bundleIdentifier?.lowercased() else { return false }
        return safariFamilyBundleIDs.contains(lowered) || chromiumFamilyBundleIDs.contains(lowered)
    }

    private let jsExecutor: any BrowserJavaScriptExecuting
    private let targetResolver: @MainActor (NSPoint) -> TargetWindowHit?
    private var armedBrowserBundleIDs: Set<String> = []
    private var activeDragToken: String?

    public struct TargetWindowHit: Sendable, Equatable {
        public let ownerPID: pid_t
        public let bundleIdentifier: String?
        public let windowBoundsQuartz: CGRect
        public let dropPointQuartz: CGPoint

        public init(
            ownerPID: pid_t,
            bundleIdentifier: String?,
            windowBoundsQuartz: CGRect,
            dropPointQuartz: CGPoint
        ) {
            self.ownerPID = ownerPID
            self.bundleIdentifier = bundleIdentifier
            self.windowBoundsQuartz = windowBoundsQuartz
            self.dropPointQuartz = dropPointQuartz
        }
    }

    public init(
        jsExecutor: (any BrowserJavaScriptExecuting)? = nil,
        targetResolver: (@MainActor (NSPoint) -> TargetWindowHit?)? = nil
    ) {
        self.jsExecutor = jsExecutor ?? LiveBrowserJavaScriptExecutor()
        self.targetResolver = targetResolver ?? Self.resolveTopmostTargetWindow(atAppKitScreenPoint:)
    }

    /// Called when a stack drag starts or moves over the screen.
    /// When hovering over a supported browser window with 2+ staged screenshots, installs the capture-phase
    /// dragover/drop coordinator inside the webpage so single-file `<input>` and `<div ondrop>` controls accept
    /// multi-screenshot drops and queue uploads sequentially without double-uploading.
    public func armIfHoveringBrowser(atAppKitScreenPoint screenPoint: NSPoint, expectedFileCount: Int) {
        guard expectedFileCount > 1 else { return }
        guard let hit = targetResolver(screenPoint),
              let bundleID = hit.bundleIdentifier,
              Self.isSupportedWebBrowser(bundleIdentifier: bundleID),
              !armedBrowserBundleIDs.contains(bundleID) else {
            return
        }

        let token = activeDragToken ?? UUID().uuidString
        activeDragToken = token
        armedBrowserBundleIDs.insert(bundleID)

        let script = Self.makeInstallDragInterceptorScript(
            sessionToken: token,
            expectedCount: expectedFileCount
        )
        Task { @MainActor [weak self] in
            _ = await self?.jsExecutor.executeJavaScript(script, inBrowserBundleID: bundleID)
        }
    }

    /// Finalizes a completed drag session at `screenPoint`.
    /// - For native apps (WeChat, Slack, Feishu, Finder, etc.): returns `.nativeAppPassThrough` immediately.
    /// - For web browsers: verifies whether the armed DOM interceptor handled the drop (or supplies Base64
    ///   file payloads if the browser filtered `dataTransfer.files` on a single-file input) and awaits completion.
    public func finalizeDrop(
        atAppKitScreenPoint screenPoint: NSPoint,
        files: [MaterializedStackFile],
        operation: NSDragOperation
    ) async -> BrowserStackDropOutcome {
        let token = activeDragToken
        let previouslyArmed = armedBrowserBundleIDs
        activeDragToken = nil
        armedBrowserBundleIDs.removeAll()

        guard !files.isEmpty else {
            await disarmBrowsers(previouslyArmed)
            return .nativeAppPassThrough(bundleIdentifier: nil)
        }

        guard let hit = targetResolver(screenPoint) else {
            await disarmBrowsers(previouslyArmed)
            return .nativeAppPassThrough(bundleIdentifier: nil)
        }

        guard let bundleID = hit.bundleIdentifier,
              Self.isSupportedWebBrowser(bundleIdentifier: bundleID) else {
            await disarmBrowsers(previouslyArmed)
            return .nativeAppPassThrough(bundleIdentifier: hit.bundleIdentifier)
        }

        // Disarm any other browsers that weren't the final drop target.
        let otherArmed = previouslyArmed.subtracting([bundleID])
        if !otherArmed.isEmpty {
            await disarmBrowsers(otherArmed)
        }

        // Single-file drag already works natively across all browser <input type="file"> & <div ondrop> controls.
        if files.count <= 1 {
            await disarmBrowsers([bundleID])
            return .webBatchMultiFile(count: files.count)
        }

        // Query the browser tab's interceptor state first to avoid shipping Base64 data if native DataTransfer.files
        // already provided all N File objects to the capture-phase coordinator for THIS drag session.
        let statusResult = await jsExecutor.executeJavaScript(
            Self.makeQueryOrAwaitStatusScript(sessionToken: token, requireMatchingToken: true),
            inBrowserBundleID: bundleID
        )

        switch statusResult {
        case .failure(.appleEventsJavaScriptDisabled):
            return .webNativeFallback(appleEventsDisabled: true)

        case .failure:
            return .webNativeFallback(appleEventsDisabled: false)

        case .success(let rawStatusJSON):
            if let parsed = Self.parseStatusJSON(rawStatusJSON) {
                if parsed.state == "done_batch" {
                    return .webBatchMultiFile(count: max(parsed.deliveredCount, files.count))
                }
                if parsed.state == "done_sequential" {
                    return .webSequentialSingleFile(count: max(parsed.deliveredCount, files.count))
                }
                if parsed.state == "in_progress" {
                    return await pollUntilSequentialUploadFinishes(
                        bundleID: bundleID,
                        expectedCount: files.count
                    )
                }
                if parsed.state == "needs_payload" || (parsed.state == "not_intercepted" && operation != []) {
                    return await injectExplicitPayloadsIntoBrowser(
                        bundleID: bundleID,
                        hit: hit,
                        files: files,
                        onlyIfInterceptedTarget: parsed.state == "needs_payload"
                    )
                }
            }
            return .webNativeFallback(appleEventsDisabled: false)
        }
    }

    private func disarmBrowsers(_ bundleIDs: Set<String>) async {
        guard !bundleIDs.isEmpty else { return }
        let cleanup = "if (window.__bsStackCoordinator && window.__bsStackCoordinator.disarm) { window.__bsStackCoordinator.disarm(); } '';"
        for id in bundleIDs {
            _ = await jsExecutor.executeJavaScript(cleanup, inBrowserBundleID: id)
        }
    }

    private func pollUntilSequentialUploadFinishes(
        bundleID: String,
        expectedCount: Int
    ) async -> BrowserStackDropOutcome {
        // Poll non-blockingly up to 60 seconds while sequential single-file uploads finish in the tab.
        let maxAttempts = 240
        for _ in 0..<maxAttempts {
            try? await Task.sleep(for: .milliseconds(250))
            let res = await jsExecutor.executeJavaScript(
                Self.makeQueryOrAwaitStatusScript(sessionToken: nil, requireMatchingToken: false),
                inBrowserBundleID: bundleID
            )
            guard case .success(let json) = res,
                  let status = Self.parseStatusJSON(json) else {
                break
            }
            if status.state == "done_sequential" {
                return .webSequentialSingleFile(count: max(status.deliveredCount, expectedCount))
            }
            if status.state == "done_batch" {
                return .webBatchMultiFile(count: max(status.deliveredCount, expectedCount))
            }
            if status.state != "in_progress" {
                break
            }
        }
        return .webSequentialSingleFile(count: expectedCount)
    }

    private func injectExplicitPayloadsIntoBrowser(
        bundleID: String,
        hit: TargetWindowHit,
        files: [MaterializedStackFile],
        onlyIfInterceptedTarget: Bool
    ) async -> BrowserStackDropOutcome {
        var encodedItems: [[String: String]] = []
        encodedItems.reserveCapacity(files.count)
        for file in files {
            guard let data = try? Data(contentsOf: file.fileURL) else { continue }
            encodedItems.append([
                "name": file.filename,
                "type": file.mimeType,
                "base64": data.base64EncodedString()
            ])
        }
        guard !encodedItems.isEmpty,
              let jsonData = try? JSONSerialization.data(withJSONObject: encodedItems),
              let payloadJSON = String(data: jsonData, encoding: .utf8) else {
            return .webNativeFallback(appleEventsDisabled: false)
        }

        let viewportOrigin = Self.resolveBrowserWebAreaOriginQuartz(ownerPID: hit.ownerPID)
        let script = Self.makeDirectPayloadDeliveryScript(
            filesPayloadJSON: payloadJSON,
            dropScreenX: hit.dropPointQuartz.x,
            dropScreenY: hit.dropPointQuartz.y,
            knownViewportOriginQuartz: viewportOrigin,
            useInterceptedTargetOnly: onlyIfInterceptedTarget
        )

        let execResult = await jsExecutor.executeJavaScript(script, inBrowserBundleID: bundleID)
        switch execResult {
        case .failure(.appleEventsJavaScriptDisabled):
            return .webNativeFallback(appleEventsDisabled: true)
        case .failure:
            return .webNativeFallback(appleEventsDisabled: false)
        case .success(let json):
            if let parsed = Self.parseStatusJSON(json) {
                if parsed.state == "in_progress" {
                    return await pollUntilSequentialUploadFinishes(
                        bundleID: bundleID,
                        expectedCount: files.count
                    )
                }
                if parsed.state == "done_sequential" {
                    return .webSequentialSingleFile(count: max(parsed.deliveredCount, files.count))
                }
                if parsed.state == "done_batch" {
                    return .webBatchMultiFile(count: max(parsed.deliveredCount, files.count))
                }
            }
            return .webNativeFallback(appleEventsDisabled: false)
        }
    }

    // MARK: - Window & Accessibility Coordinate Helpers

    public static func resolveTopmostTargetWindow(atAppKitScreenPoint appKitPoint: NSPoint) -> TargetWindowHit? {
        let primaryScreenHeight = NSScreen.screens.first?.frame.height ?? 900
        let quartzPoint = CGPoint(
            x: appKitPoint.x,
            y: primaryScreenHeight - appKitPoint.y
        )
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }

        for entry in list {
            guard let ownerPID = entry[kCGWindowOwnerPID as String] as? Int32,
                  ownerPID != selfPID else {
                continue
            }
            let layer = (entry[kCGWindowLayer as String] as? Int) ?? 0
            let alpha = (entry[kCGWindowAlpha as String] as? Double) ?? 1.0
            guard layer == 0, alpha > 0.01,
                  let boundsDict = entry[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  bounds.contains(quartzPoint) else {
                continue
            }
            let bundleID = NSRunningApplication(processIdentifier: ownerPID)?.bundleIdentifier
            return TargetWindowHit(
                ownerPID: ownerPID,
                bundleIdentifier: bundleID,
                windowBoundsQuartz: bounds,
                dropPointQuartz: quartzPoint
            )
        }
        return nil
    }

    /// Queries macOS Accessibility (when granted) for the exact `AXWebArea` viewport top-left origin in Quartz coordinates.
    private static func resolveBrowserWebAreaOriginQuartz(ownerPID: pid_t) -> CGPoint? {
        if HelperProcessSupervisor.shared.isHelperAvailable {
            guard let resp = HelperProcessSupervisor.shared.sendSync(
                .resolveBrowserWebAreaOrigin(ownerPID: ownerPID),
                timeoutSeconds: 0.6
            ),
            resp.ok,
            case .optionalPoint(let pt) = resp.payload else {
                return nil
            }
            return pt?.cgPoint
        }
        guard AXIsProcessTrusted() else { return nil }
        let appElem = AXUIElementCreateApplication(ownerPID)
        var focusedWindowRef: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(appElem, kAXFocusedWindowAttribute as CFString, &focusedWindowRef)
        guard status == .success, let windowElem = focusedWindowRef else { return nil }
        // Safe CFTypeRef -> AXUIElement downcast verified via CFGetTypeID
        guard CFGetTypeID(windowElem) == AXUIElementGetTypeID() else { return nil }
        let axWindow = unsafeDowncast(windowElem, to: AXUIElement.self)
        return findAXWebAreaPosition(in: axWindow, depth: 0)
    }

    private static func findAXWebAreaPosition(in element: AXUIElement, depth: Int) -> CGPoint? {
        guard depth < 8 else { return nil }
        var roleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef) == .success,
           let role = roleRef as? String,
           role == "AXWebArea" {
            var posRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
               let posVal = posRef,
               CFGetTypeID(posVal) == AXValueGetTypeID() {
                let axVal = unsafeDowncast(posVal, to: AXValue.self)
                var point = CGPoint.zero
                if AXValueGetValue(axVal, .cgPoint, &point) {
                    return point
                }
            }
        }

        var childrenRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
              let children = childrenRef as? [AXUIElement] else {
            return nil
        }
        for child in children {
            if let found = findAXWebAreaPosition(in: child, depth: depth + 1) {
                return found
            }
        }
        return nil
    }

    // MARK: - Status JSON Parsing

    public struct CoordinatorStatus: Sendable, Equatable {
        public let state: String
        public let mode: String
        public let deliveredCount: Int
    }

    public static func parseStatusJSON(_ raw: String) -> CoordinatorStatus? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let state = obj["state"] as? String else {
            return nil
        }
        let mode = (obj["mode"] as? String) ?? ""
        let count = (obj["deliveredCount"] as? Int) ?? 0
        return CoordinatorStatus(state: state, mode: mode, deliveredCount: count)
    }

    // MARK: - Shared Browser DOM Upload Coordinator JavaScript Engine

    /// Core JavaScript runtime shared by both live browser AppleEvents injection and `WKWebView` integration tests.
    ///
    /// Supports:
    /// - HTML `<input type="file">` (with `multiple` -> 1-shot batch; without `multiple` -> sequential 1-by-1)
    /// - `<label>` / `<button>` / wrapper `<div>` backed by hidden `<input type="file">` (Ant Design, Element Plus,
    ///   Dropzone, Uppy, FilePond, React-Dropzone, Shadcn, MUI, Vue/React uploaders)
    /// - Pure custom `<div ondragover=... ondrop=...>` dropzones (detects explicit `multiple` / `limit` / `maxCount`
    ///   attributes & React/Vue props, AND probes `File` consumption on ambiguous dropzones so single-file `files[0]`
    ///   handlers automatically receive files 2...N sequentially after each upload finishes!)
    /// - Async upload completion detection across `window.fetch`, `XMLHttpRequest`, `FileReader`, and DOM `.uploading`
    ///   progress indicators before feeding the next file in sequential mode.
    public static let coreCoordinatorLibraryJS: String = #"""
    (function() {
      if (window.__bsStackCoordinator && window.__bsStackCoordinator.version === 2) {
        return window.__bsStackCoordinator;
      }
      if (window.__bsStackCoordinator && window.__bsStackCoordinator.disarm) {
        try { window.__bsStackCoordinator.disarm(); } catch (_) {}
      }

      const UPLOAD_PROGRESS_SELECTOR = [
        '.ant-upload-list-item-uploading',
        '.el-upload-list__item.is-uploading',
        '.is-uploading',
        '.uploading',
        '.dz-processing:not(.dz-complete)',
        '.filepond--item[data-filepond-item-state*="processing"]',
        '.uppy-DashboardItem.is-inprogress',
        '[data-upload-state="uploading"]',
        '[aria-busy="true"]'
      ].join(',');

      function isFileInput(el) {
        return Boolean(el && el.tagName === 'INPUT' && String(el.type || '').toLowerCase() === 'file');
      }

      function decodeBase64Files(items) {
        return (items || []).map(function(entry) {
          const binary = atob(entry.base64 || '');
          const bytes = new Uint8Array(binary.length);
          for (let i = 0; i < binary.length; i++) {
            bytes[i] = binary.charCodeAt(i);
          }
          return new File([bytes], entry.name || 'screenshot.png', {
            type: entry.type || 'image/png',
            lastModified: Date.now()
          });
        });
      }

      function buildSelectorPath(el) {
        if (!el || el.nodeType !== 1) return null;
        if (el.id) return '#' + CSS.escape(el.id);
        const parts = [];
        let cur = el;
        let depth = 0;
        while (cur && cur.nodeType === 1 && cur !== document.body && depth < 6) {
          let seg = cur.tagName.toLowerCase();
          if (cur.id) {
            seg = '#' + CSS.escape(cur.id);
            parts.unshift(seg);
            break;
          }
          const parent = cur.parentElement;
          if (parent) {
            const siblings = Array.from(parent.children).filter(function(c) { return c.tagName === cur.tagName; });
            if (siblings.length > 1) {
              seg += ':nth-of-type(' + (siblings.indexOf(cur) + 1) + ')';
            }
          }
          parts.unshift(seg);
          cur = parent;
          depth++;
        }
        return parts.join(' > ');
      }

      function readFrameworkProps(el) {
        if (!el || typeof el !== 'object') return null;
        const keys = Object.keys(el);
        for (let i = 0; i < keys.length; i++) {
          const k = keys[i];
          if (k.indexOf('__reactProps$') === 0 || k.indexOf('__reactEventHandlers$') === 0) {
            return el[k];
          }
          if (k.indexOf('__reactFiber$') === 0 && el[k] && el[k].memoizedProps) {
            return el[k].memoizedProps;
          }
        }
        if (el.__vueParentComponent && el.__vueParentComponent.props) {
          return el.__vueParentComponent.props;
        }
        if (el.__vue__ && el.__vue__.$props) {
          return el.__vue__.$props;
        }
        return null;
      }

      function explicitMultipleHint(el) {
        let cur = el;
        let depth = 0;
        while (cur && cur.nodeType === 1 && depth < 6) {
          const attrMulti = cur.getAttribute('data-multiple') ?? cur.getAttribute('multiple');
          if (attrMulti !== null) {
            const norm = String(attrMulti).toLowerCase();
            if (norm === 'false' || norm === '0') return false;
            if (norm === '' || norm === 'true' || norm === 'multiple' || norm === '1') return true;
          }
          const limitAttr = cur.getAttribute('data-max-files')
            || cur.getAttribute('max-files')
            || cur.getAttribute('max-count')
            || cur.getAttribute('data-limit')
            || cur.getAttribute('limit');
          if (limitAttr !== null) {
            const n = parseInt(limitAttr, 10);
            if (!isNaN(n)) return n > 1;
          }
          const props = readFrameworkProps(cur);
          if (props) {
            if (typeof props.maxCount === 'number') return props.maxCount > 1;
            if (typeof props.maxFiles === 'number') return props.maxFiles > 1;
            if (typeof props.limit === 'number') return props.limit > 1;
            if (typeof props.multiple === 'boolean') return props.multiple;
          }
          cur = cur.parentElement;
          depth++;
        }
        return null;
      }

      function findUploadContainerAndInput(rawTarget) {
        let target = rawTarget;
        if (target && target.nodeType !== 1) {
          target = target.parentElement;
        }
        if (!target) return null;

        if (isFileInput(target)) {
          return {
            kind: 'input',
            target: target,
            input: target,
            container: target.parentElement || target,
            selector: buildSelectorPath(target),
            containerSelector: buildSelectorPath(target.parentElement || target)
          };
        }

        if (target.tagName === 'LABEL') {
          const forId = target.getAttribute('for');
          if (forId) {
            const linked = document.getElementById(forId);
            if (isFileInput(linked)) {
              return {
                kind: 'input',
                target: target,
                input: linked,
                container: target,
                selector: buildSelectorPath(linked),
                containerSelector: buildSelectorPath(target)
              };
            }
          }
        }

        let cur = target;
        let depth = 0;
        let foundInput = null;
        let container = target;
        while (cur && cur.nodeType === 1 && cur !== document.body && depth < 6) {
          const inputs = Array.from(cur.querySelectorAll('input[type="file"]'));
          if (inputs.length === 1) {
            foundInput = inputs[0];
            container = cur;
            break;
          }
          if (inputs.length > 1) {
            break;
          }
          cur = cur.parentElement;
          depth++;
        }

        return {
          kind: 'dropzone',
          target: target,
          input: foundInput,
          container: container,
          selector: buildSelectorPath(target),
          inputSelector: foundInput ? buildSelectorPath(foundInput) : null,
          containerSelector: buildSelectorPath(container)
        };
      }

      function classifyTarget(rawTarget) {
        const info = findUploadContainerAndInput(rawTarget);
        if (!info) return { mode: 'none', info: null };

        const hint = explicitMultipleHint(info.target);
        if (info.input) {
          const inputMultiple = Boolean(info.input.multiple || info.input.hasAttribute('multiple'));
          if (hint === false) {
            return { mode: 'single', info: info };
          }
          return { mode: inputMultiple ? 'multiple' : 'single', info: info };
        }

        if (hint === true) return { mode: 'multiple', info: info };
        if (hint === false) return { mode: 'single', info: info };
        return { mode: 'probe-div', info: info };
      }

      function resolveLiveInput(info) {
        if (info.input && info.input.isConnected && isFileInput(info.input)) {
          return info.input;
        }
        if (info.inputSelector) {
          const bySel = document.querySelector(info.inputSelector);
          if (isFileInput(bySel)) return bySel;
        }
        if (info.selector) {
          const byDirect = document.querySelector(info.selector);
          if (isFileInput(byDirect)) return byDirect;
        }
        const liveContainer = (info.container && info.container.isConnected)
          ? info.container
          : (info.containerSelector ? document.querySelector(info.containerSelector) : null);
        if (liveContainer) {
          const nested = liveContainer.querySelector('input[type="file"]');
          if (isFileInput(nested)) return nested;
        }
        return null;
      }

      function resolveLiveDropTarget(info, clientX, clientY) {
        if (info.target && info.target.isConnected) {
          return info.target;
        }
        if (info.selector) {
          const bySel = document.querySelector(info.selector);
          if (bySel) return bySel;
        }
        if (typeof clientX === 'number' && typeof clientY === 'number') {
          const hit = document.elementFromPoint(clientX, clientY);
          if (hit) return hit;
        }
        if (info.container && info.container.isConnected) {
          return info.container;
        }
        if (info.containerSelector) {
          return document.querySelector(info.containerSelector);
        }
        return null;
      }

      function assignFilesToInput(inputEl, filesArray, resetFirst) {
        if (!isFileInput(inputEl)) return false;
        const nativeValueSetter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value')?.set;
        const nativeFilesSetter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'files')?.set;

        if (resetFirst) {
          try {
            if (nativeValueSetter) nativeValueSetter.call(inputEl, '');
            else inputEl.value = '';
          } catch (_) {}
        }

        const dt = new DataTransfer();
        for (let i = 0; i < filesArray.length; i++) {
          dt.items.add(filesArray[i]);
        }

        if (nativeFilesSetter) {
          nativeFilesSetter.call(inputEl, dt.files);
        } else {
          inputEl.files = dt.files;
        }

        inputEl.dispatchEvent(new Event('input', { bubbles: true, composed: true }));
        inputEl.dispatchEvent(new Event('change', { bubbles: true, composed: true }));
        return true;
      }

      function dispatchSyntheticDrop(targetEl, filesArray, clientX, clientY) {
        if (!targetEl) return { defaultPrevented: false };
        const dt = new DataTransfer();
        for (let i = 0; i < filesArray.length; i++) {
          dt.items.add(filesArray[i]);
        }
        try { dt.dropEffect = 'copy'; dt.effectAllowed = 'all'; } catch (_) {}

        const rect = targetEl.getBoundingClientRect();
        const cx = (typeof clientX === 'number') ? clientX : (rect.left + rect.width / 2);
        const cy = (typeof clientY === 'number') ? clientY : (rect.top + rect.height / 2);

        const eventInit = {
          bubbles: true,
          cancelable: true,
          composed: true,
          clientX: cx,
          clientY: cy,
          dataTransfer: dt
        };

        window.__bsSynthesizingDrop = true;
        let dropEvt;
        try {
          targetEl.dispatchEvent(new DragEvent('dragenter', eventInit));
          targetEl.dispatchEvent(new DragEvent('dragover', eventInit));
          dropEvt = new DragEvent('drop', eventInit);
          targetEl.dispatchEvent(dropEvt);
        } finally {
          window.__bsSynthesizingDrop = false;
        }
        return { defaultPrevented: Boolean(dropEvt && dropEvt.defaultPrevented) };
      }

      function createUploadActivityMonitor() {
        let activeFetch = 0;
        let activeXHR = 0;
        let activeReaders = 0;
        let totalStarted = 0;
        let lastCompletedAt = 0;

        const origFetch = window.fetch;
        const origXHROpen = XMLHttpRequest.prototype.open;
        const origXHRSend = XMLHttpRequest.prototype.send;
        const origReadDataURL = FileReader.prototype.readAsDataURL;
        const origReadArrayBuf = FileReader.prototype.readAsArrayBuffer;
        const origReadText = FileReader.prototype.readAsText;

        if (typeof origFetch === 'function') {
          window.fetch = function() {
            activeFetch++;
            totalStarted++;
            let p;
            try {
              p = origFetch.apply(this, arguments);
            } catch (err) {
              activeFetch = Math.max(0, activeFetch - 1);
              lastCompletedAt = Date.now();
              throw err;
            }
            return Promise.resolve(p).finally(function() {
              activeFetch = Math.max(0, activeFetch - 1);
              lastCompletedAt = Date.now();
            });
          };
        }

        XMLHttpRequest.prototype.open = function() {
          this.__bsTrackedXHR = true;
          return origXHROpen.apply(this, arguments);
        };

        XMLHttpRequest.prototype.send = function() {
          if (this.__bsTrackedXHR) {
            activeXHR++;
            totalStarted++;
            let settled = false;
            const onDone = function() {
              if (settled) return;
              settled = true;
              activeXHR = Math.max(0, activeXHR - 1);
              lastCompletedAt = Date.now();
            };
            this.addEventListener('loadend', onDone, { once: true });
            this.addEventListener('error', onDone, { once: true });
            this.addEventListener('abort', onDone, { once: true });
          }
          return origXHRSend.apply(this, arguments);
        };

        function wrapReaderMethod(origMethod) {
          if (typeof origMethod !== 'function') return origMethod;
          return function() {
            activeReaders++;
            totalStarted++;
            let settled = false;
            const onDone = function() {
              if (settled) return;
              settled = true;
              activeReaders = Math.max(0, activeReaders - 1);
              lastCompletedAt = Date.now();
            };
            this.addEventListener('loadend', onDone, { once: true });
            this.addEventListener('error', onDone, { once: true });
            this.addEventListener('abort', onDone, { once: true });
            return origMethod.apply(this, arguments);
          };
        }

        FileReader.prototype.readAsDataURL = wrapReaderMethod(origReadDataURL);
        FileReader.prototype.readAsArrayBuffer = wrapReaderMethod(origReadArrayBuf);
        FileReader.prototype.readAsText = wrapReaderMethod(origReadText);

        return {
          get activeCount() { return activeFetch + activeXHR + activeReaders; },
          get totalStarted() { return totalStarted; },
          get lastCompletedAt() { return lastCompletedAt; },
          resetStepCounters: function() {
            totalStarted = 0;
            lastCompletedAt = 0;
          },
          restore: function() {
            if (typeof origFetch === 'function') window.fetch = origFetch;
            XMLHttpRequest.prototype.open = origXHROpen;
            XMLHttpRequest.prototype.send = origXHRSend;
            FileReader.prototype.readAsDataURL = origReadDataURL;
            FileReader.prototype.readAsArrayBuffer = origReadArrayBuf;
            FileReader.prototype.readAsText = origReadText;
          }
        };
      }

      function hasUploadingDOMState(info) {
        const root = (info && info.container && info.container.isConnected)
          ? info.container
          : (info && info.containerSelector ? document.querySelector(info.containerSelector) : null);
        if (!root) return false;
        if (root.matches && root.matches(UPLOAD_PROGRESS_SELECTOR)) return true;
        if (root.querySelector && root.querySelector(UPLOAD_PROGRESS_SELECTOR)) return true;
        const input = resolveLiveInput(info);
        if (input && input.disabled) return true;
        return false;
      }

      function sleep(ms) {
        return new Promise(function(resolve) { setTimeout(resolve, ms); });
      }

      async function waitForStepUploadToComplete(monitor, info) {
        const stepStart = Date.now();
        const startDetectionDeadline = stepStart + 160;

        // Wait briefly to allow microtasks / React state / FileReader / XHR / fetch to kick off.
        while (Date.now() < startDetectionDeadline) {
          if (monitor.totalStarted > 0 || monitor.activeCount > 0 || hasUploadingDOMState(info)) {
            break;
          }
          await sleep(20);
        }

        if (monitor.totalStarted === 0 && monitor.activeCount === 0 && !hasUploadingDOMState(info)) {
          await sleep(30);
          return;
        }

        // Wait until all active uploads & DOM uploading indicators finish and remain quiet for 90ms.
        const maxStepTimeout = stepStart + 25000;
        let quietSince = null;
        while (Date.now() < maxStepTimeout) {
          const busy = monitor.activeCount > 0 || hasUploadingDOMState(info);
          if (busy) {
            quietSince = null;
          } else {
            if (quietSince === null) quietSince = Date.now();
            if (Date.now() - quietSince >= 90) {
              return;
            }
          }
          await sleep(25);
        }
      }

      function installFileConsumptionTracker(candidateFiles) {
        const touched = new Set();
        const fileToIndex = new Map();
        for (let i = 0; i < candidateFiles.length; i++) {
          fileToIndex.set(candidateFiles[i], i);
        }

        function markIfTracked(val) {
          if (fileToIndex.has(val)) {
            touched.add(fileToIndex.get(val));
          }
        }

        const origFDAppend = FormData.prototype.append;
        const origFDSet = FormData.prototype.set;
        const origCreateURL = URL.createObjectURL;
        const origSlice = Blob.prototype.slice;
        const origArrayBuffer = Blob.prototype.arrayBuffer;
        const origStream = Blob.prototype.stream;
        const origText = Blob.prototype.text;
        const origXHRSend = XMLHttpRequest.prototype.send;
        const origFetch = window.fetch;
        const origReadDataURL = FileReader.prototype.readAsDataURL;
        const origReadArrayBuf = FileReader.prototype.readAsArrayBuffer;

        FormData.prototype.append = function(name, value) {
          markIfTracked(value);
          return origFDAppend.apply(this, arguments);
        };
        if (typeof origFDSet === 'function') {
          FormData.prototype.set = function(name, value) {
            markIfTracked(value);
            return origFDSet.apply(this, arguments);
          };
        }
        URL.createObjectURL = function(obj) {
          markIfTracked(obj);
          return origCreateURL.apply(this, arguments);
        };
        Blob.prototype.slice = function() {
          markIfTracked(this);
          return origSlice.apply(this, arguments);
        };
        if (typeof origArrayBuffer === 'function') {
          Blob.prototype.arrayBuffer = function() {
            markIfTracked(this);
            return origArrayBuffer.apply(this, arguments);
          };
        }
        if (typeof origStream === 'function') {
          Blob.prototype.stream = function() {
            markIfTracked(this);
            return origStream.apply(this, arguments);
          };
        }
        if (typeof origText === 'function') {
          Blob.prototype.text = function() {
            markIfTracked(this);
            return origText.apply(this, arguments);
          };
        }
        XMLHttpRequest.prototype.send = function(body) {
          markIfTracked(body);
          return origXHRSend.apply(this, arguments);
        };
        if (typeof origFetch === 'function') {
          window.fetch = function(input, init) {
            if (init && init.body) markIfTracked(init.body);
            return origFetch.apply(this, arguments);
          };
        }
        FileReader.prototype.readAsDataURL = function(blob) {
          markIfTracked(blob);
          return origReadDataURL.apply(this, arguments);
        };
        FileReader.prototype.readAsArrayBuffer = function(blob) {
          markIfTracked(blob);
          return origReadArrayBuf.apply(this, arguments);
        };

        return {
          touched: touched,
          mark: markIfTracked,
          restore: function() {
            FormData.prototype.append = origFDAppend;
            if (typeof origFDSet === 'function') FormData.prototype.set = origFDSet;
            URL.createObjectURL = origCreateURL;
            Blob.prototype.slice = origSlice;
            if (typeof origArrayBuffer === 'function') Blob.prototype.arrayBuffer = origArrayBuffer;
            if (typeof origStream === 'function') Blob.prototype.stream = origStream;
            if (typeof origText === 'function') Blob.prototype.text = origText;
            XMLHttpRequest.prototype.send = origXHRSend;
            if (typeof origFetch === 'function') window.fetch = origFetch;
            FileReader.prototype.readAsDataURL = origReadDataURL;
            FileReader.prototype.readAsArrayBuffer = origReadArrayBuf;
          }
        };
      }

      async function deliverOneFileToInfo(info, file, stepIndex, monitor, clientX, clientY) {
        if (info.kind === 'input') {
          const liveInput = resolveLiveInput(info);
          if (liveInput) {
            assignFilesToInput(liveInput, [file], stepIndex > 0);
            return;
          }
        }

        const liveTarget = resolveLiveDropTarget(info, clientX, clientY);
        const dropRes = dispatchSyntheticDrop(liveTarget, [file], clientX, clientY);
        await sleep(55);

        // If the wrapper div did not handle ondrop and hasn't kicked off any upload, fall back to its <input type="file">.
        if (!dropRes.defaultPrevented && monitor.totalStarted === 0 && monitor.activeCount === 0) {
          const assocInput = resolveLiveInput(info);
          if (assocInput) {
            assignFilesToInput(assocInput, [file], stepIndex > 0);
          }
        }
      }

      const coordinator = {
        version: 2,
        sessionToken: null,
        expectedCount: 0,
        state: 'idle',
        mode: '',
        deliveredCount: 0,
        lastDragTarget: null,
        lastClientX: null,
        lastClientY: null,
        interceptedClassification: null,
        cleanupTimer: null,
        listenersAttached: false,

        statusJSON: function() {
          return JSON.stringify({
            state: this.state,
            mode: this.mode,
            deliveredCount: this.deliveredCount
          });
        },

        arm: function(token, expectedCount) {
          this.disarm();
          this.sessionToken = token;
          this.expectedCount = expectedCount;
          this.state = 'not_intercepted';
          this.mode = '';
          this.deliveredCount = 0;
          this.lastDragTarget = null;
          this.interceptedClassification = null;

          this._onDragOver = this.handleCaptureDragOver.bind(this);
          this._onDropCapture = this.handleCaptureDrop.bind(this);
          this._onDropBubble = this.handleBubbleDropSafety.bind(this);

          window.addEventListener('dragenter', this._onDragOver, true);
          window.addEventListener('dragover', this._onDragOver, true);
          window.addEventListener('drop', this._onDropCapture, true);
          window.addEventListener('drop', this._onDropBubble, false);
          this.listenersAttached = true;

          const self = this;
          this.cleanupTimer = setTimeout(function() {
            if (self.state === 'not_intercepted') {
              self.disarm();
            }
          }, 15000);
        },

        detachListeners: function() {
          if (this.listenersAttached) {
            window.removeEventListener('dragenter', this._onDragOver, true);
            window.removeEventListener('dragover', this._onDragOver, true);
            window.removeEventListener('drop', this._onDropCapture, true);
            window.removeEventListener('drop', this._onDropBubble, false);
            this.listenersAttached = false;
          }
          if (this.cleanupTimer) {
            clearTimeout(this.cleanupTimer);
            this.cleanupTimer = null;
          }
        },

        disarm: function() {
          this.detachListeners();
          this.state = 'idle';
        },

        handleCaptureDragOver: function(e) {
          if (window.__bsSynthesizingDrop) return;
          const target = (e.composedPath && e.composedPath()[0]) || e.target;
          this.lastDragTarget = target;
          this.lastClientX = e.clientX;
          this.lastClientY = e.clientY;

          // Ensure single-file <input type="file"> accepts multi-file OS drag hover (green '+' copy cursor).
          if (this.expectedCount > 1 && isFileInput(target) && !target.multiple) {
            e.preventDefault();
            if (e.dataTransfer) {
              try { e.dataTransfer.dropEffect = 'copy'; } catch (_) {}
            }
          }
        },

        handleBubbleDropSafety: function(e) {
          if (window.__bsSynthesizingDrop) return;
          // Always prevent accidental browser navigation to file:///... when dropping onto upload wrappers.
          e.preventDefault();
        },

        handleCaptureDrop: function(e) {
          if (window.__bsSynthesizingDrop) return;
          const target = (e.composedPath && e.composedPath()[0]) || e.target || this.lastDragTarget;
          const cx = e.clientX;
          const cy = e.clientY;
          this.lastDragTarget = target;
          this.lastClientX = cx;
          this.lastClientY = cy;

          const classification = classifyTarget(target);
          this.interceptedClassification = classification;
          const droppedFiles = Array.from((e.dataTransfer && e.dataTransfer.files) || []);

          this.detachListeners();

          if (classification.mode === 'none') {
            this.state = 'not_intercepted';
            return;
          }

          if (this.expectedCount > 1 && droppedFiles.length < this.expectedCount) {
            // Browser stripped extra files from DataTransfer; cancel raw drop and await full payload from Swift.
            e.preventDefault();
            e.stopPropagation();
            e.stopImmediatePropagation();
            this.state = 'needs_payload';
            this.mode = classification.mode;
            return;
          }

          if (classification.mode === 'single') {
            e.preventDefault();
            e.stopPropagation();
            e.stopImmediatePropagation();
            this.runSequentialPipeline(classification.info, droppedFiles, 0, cx, cy, null);
            return;
          }

          if (classification.mode === 'multiple') {
            this.mode = 'multiple';
            if (classification.info.kind === 'input') {
              // Let native <input type="file" multiple> accept drop, and ensure files are populated if blocked.
              const self = this;
              setTimeout(function() {
                const liveInput = resolveLiveInput(classification.info);
                if (liveInput && (!liveInput.files || liveInput.files.length < droppedFiles.length)) {
                  assignFilesToInput(liveInput, droppedFiles, false);
                }
              }, 50);
              this.deliveredCount = droppedFiles.length;
              this.state = 'done_batch';
              return;
            }

            // Multi-file dropzone div / wrapper button: let native drop propagate to onDrop, and if wrapper had
            // no onDrop listener (only a hidden <input type="file" multiple>), populate the input automatically.
            const monitor = createUploadActivityMonitor();
            const self = this;
            setTimeout(function() {
              const liveInput = resolveLiveInput(classification.info);
              const dropNotConsumed = (monitor.totalStarted === 0 && monitor.activeCount === 0);
              if (dropNotConsumed && liveInput && (!liveInput.files || liveInput.files.length === 0)) {
                assignFilesToInput(liveInput, droppedFiles, false);
              }
              monitor.restore();
            }, 80);
            this.deliveredCount = droppedFiles.length;
            this.state = 'done_batch';
            return;
          }

          // classification.mode === 'probe-div': custom div without <input> or explicit multiple prop.
          // Let native drop run while tracking which File objects are consumed!
          const monitor = createUploadActivityMonitor();
          const tracker = installFileConsumptionTracker(droppedFiles);
          this.state = 'in_progress';
          this.mode = 'probe-div';
          const self = this;

          setTimeout(function() {
            const consumedCount = tracker.touched.size;
            tracker.restore();
            if (consumedCount >= 2 || droppedFiles.length <= 1) {
              monitor.restore();
              self.mode = 'multiple';
              self.deliveredCount = droppedFiles.length;
              self.state = 'done_batch';
            } else if (consumedCount === 1) {
              // Custom div only took files[0]! Wait for files[0] upload to settle, then feed files[1..N-1].
              self.deliveredCount = 1;
              self.runSequentialPipeline(classification.info, droppedFiles, 1, cx, cy, monitor);
            } else {
              // Multi-file drop was rejected completely; feed files[0..N-1] one by one.
              monitor.resetStepCounters();
              self.runSequentialPipeline(classification.info, droppedFiles, 0, cx, cy, monitor);
            }
          }, 140);
        },

        runSequentialPipeline: async function(info, filesArray, startIndex, clientX, clientY, existingMonitor) {
          this.state = 'in_progress';
          this.mode = 'single';
          const monitor = existingMonitor || createUploadActivityMonitor();
          try {
            if (startIndex > 0) {
              await waitForStepUploadToComplete(monitor, info);
            }
            for (let i = startIndex; i < filesArray.length; i++) {
              monitor.resetStepCounters();
              await deliverOneFileToInfo(info, filesArray[i], i, monitor, clientX, clientY);
              this.deliveredCount = i + 1;
              await waitForStepUploadToComplete(monitor, info);
            }
            this.state = 'done_sequential';
          } finally {
            monitor.restore();
          }
        },

        deliverPayloadFiles: async function(filesArray, clientX, clientY, useInterceptedOnly) {
          let classification = useInterceptedOnly ? this.interceptedClassification : null;
          let cx = (typeof clientX === 'number') ? clientX : this.lastClientX;
          let cy = (typeof clientY === 'number') ? clientY : this.lastClientY;

          if (!classification || classification.mode === 'none') {
            if (useInterceptedOnly) {
              this.state = 'not_intercepted';
              return this.statusJSON();
            }
            const target = ((typeof cx === 'number' && typeof cy === 'number') ? document.elementFromPoint(cx, cy) : null)
              || this.lastDragTarget
              || document.querySelector('input[type="file"]');
            classification = classifyTarget(target);
          }

          this.interceptedClassification = null;
          this.lastDragTarget = null;

          if (!classification || classification.mode === 'none') {
            this.state = 'not_intercepted';
            return this.statusJSON();
          }

          this.state = 'in_progress';
          this.deliveredCount = 0;

          const info = classification.info;
          if (filesArray.length <= 1 || classification.mode === 'multiple') {
            this.mode = 'multiple';
            if (info.kind === 'input') {
              const liveInput = resolveLiveInput(info);
              assignFilesToInput(liveInput, filesArray, false);
            } else {
              const monitor = createUploadActivityMonitor();
              const liveTarget = resolveLiveDropTarget(info, cx, cy);
              const dropRes = dispatchSyntheticDrop(liveTarget, filesArray, cx, cy);
              await sleep(60);
              if (!dropRes.defaultPrevented && monitor.totalStarted === 0 && monitor.activeCount === 0) {
                const liveInput = resolveLiveInput(info);
                if (liveInput) assignFilesToInput(liveInput, filesArray, false);
              }
              monitor.restore();
            }
            this.deliveredCount = filesArray.length;
            this.state = 'done_batch';
            return this.statusJSON();
          }

          if (classification.mode === 'single') {
            await this.runSequentialPipeline(info, filesArray, 0, cx, cy, null);
            return this.statusJSON();
          }

          // Ambiguous custom div ('probe-div'): dispatch multi-file drop first and probe how many File objects were touched.
          const monitor = createUploadActivityMonitor();
          const tracker = installFileConsumptionTracker(filesArray);
          const liveTarget = resolveLiveDropTarget(info, cx, cy);
          dispatchSyntheticDrop(liveTarget, filesArray, cx, cy);
          await sleep(140);
          const consumedCount = tracker.touched.size;
          tracker.restore();

          if (consumedCount >= 2) {
            monitor.restore();
            this.mode = 'multiple';
            this.deliveredCount = filesArray.length;
            this.state = 'done_batch';
            return this.statusJSON();
          } else if (consumedCount === 1) {
            this.deliveredCount = 1;
            await this.runSequentialPipeline(info, filesArray, 1, cx, cy, monitor);
            return this.statusJSON();
          } else {
            monitor.resetStepCounters();
            await this.runSequentialPipeline(info, filesArray, 0, cx, cy, monitor);
            return this.statusJSON();
          }
        },

        decodeAndDeliverBase64Payload: async function(items, clientX, clientY, useInterceptedOnly) {
          const files = decodeBase64Files(items);
          return await this.deliverPayloadFiles(files, clientX, clientY, useInterceptedOnly);
        }
      };

      window.__bsStackCoordinator = coordinator;
      return coordinator;
    })()
    """#

    public static func makeInstallDragInterceptorScript(
        sessionToken: String,
        expectedCount: Int
    ) -> String {
        let safeToken = sessionToken.replacingOccurrences(of: "\"", with: "")
        return """
        \(coreCoordinatorLibraryJS);
        window.__bsStackCoordinator.arm("\(safeToken)", \(max(1, expectedCount)));
        window.__bsStackCoordinator.statusJSON();
        """
    }

    public static func makeQueryOrAwaitStatusScript(
        sessionToken: String?,
        requireMatchingToken: Bool = false
    ) -> String {
        if requireMatchingToken {
            guard let token = sessionToken else {
                return #"JSON.stringify({ state: "not_intercepted", mode: "", deliveredCount: 0 })"#
            }
            let safeToken = token.replacingOccurrences(of: "\"", with: "")
            return """
            (function() {
              const c = window.__bsStackCoordinator;
              if (!c || c.sessionToken !== "\(safeToken)") {
                return JSON.stringify({ state: "not_intercepted", mode: "", deliveredCount: 0 });
              }
              return c.statusJSON();
            })();
            """
        }
        return """
        (function() {
          const c = window.__bsStackCoordinator;
          if (!c) return JSON.stringify({ state: "not_intercepted", mode: "", deliveredCount: 0 });
          return c.statusJSON();
        })();
        """
    }

    public static func makeDirectPayloadDeliveryScript(
        filesPayloadJSON: String,
        dropScreenX: CGFloat,
        dropScreenY: CGFloat,
        knownViewportOriginQuartz: CGPoint?,
        useInterceptedTargetOnly: Bool
    ) -> String {
        let viewportCalculationJS: String
        if let origin = knownViewportOriginQuartz {
            viewportCalculationJS = """
            const clientX = \(Double(dropScreenX)) - \(Double(origin.x));
            const clientY = \(Double(dropScreenY)) - \(Double(origin.y));
            """
        } else {
            viewportCalculationJS = """
            const chromeTop = Math.max(0, (window.outerHeight || 0) - (window.innerHeight || 0));
            const chromeLeft = Math.max(0, (window.outerWidth || 0) - (window.innerWidth || 0));
            const clientX = \(Double(dropScreenX)) - ((window.screenX || 0) + (chromeLeft > 80 ? 0 : chromeLeft));
            const clientY = \(Double(dropScreenY)) - ((window.screenY || 0) + chromeTop);
            """
        }

        return """
        (function() {
          const c = \(coreCoordinatorLibraryJS);
          \(viewportCalculationJS)
          const items = \(filesPayloadJSON);
          c.decodeAndDeliverBase64Payload(items, clientX, clientY, \(useInterceptedTargetOnly ? "true" : "false"));
          return c.statusJSON();
        })();
        """
    }
}
