import AppKit
import ApplicationServices
@preconcurrency import AVFoundation
import Carbon.HIToolbox
import CoreGraphics
import CoreImage
import CoreMedia
import Foundation
import ImageIO
@preconcurrency import ScreenCaptureKit
import UniformTypeIdentifiers

/// Executes all macOS TCC-sensitive operations (Screen Recording, Accessibility, ScreenCaptureKit
/// capture & recording, AXUIElement queries, CGEvent scroll injection) inside `JiestHelper.app`.
final class HelperCaptureEngine: @unchecked Sendable {
    private static let transparentBackgroundColor = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0)
    private let selfPID: pid_t = ProcessInfo.processInfo.processIdentifier
    private let axBackoffTracker = HelperPIDBackoffTracker()
    private let recorder = HelperScreenRecorder()

    func shutdown() async {
        await recorder.shutdown()
    }

    func handle(_ request: HelperIPCRequest) async -> HelperIPCResponse {
        do {
            switch request.command {
            case .ping, .checkPermissions:
                let status = HelperPermissionStatusDTO(
                    pid: selfPID,
                    screenRecordingGranted: CGPreflightScreenCaptureAccess(),
                    accessibilityGranted: AXIsProcessTrusted()
                )
                return HelperIPCResponse(id: request.id, ok: true, payload: .permissions(status))

            case .requestScreenRecording:
                let granted = CGRequestScreenCaptureAccess()
                return HelperIPCResponse(id: request.id, ok: true, payload: .bool(granted))

            case .requestAccessibility(let prompt):
                let options = ["AXTrustedCheckOptionPrompt": prompt] as CFDictionary
                let granted = AXIsProcessTrustedWithOptions(options)
                return HelperIPCResponse(id: request.id, ok: true, payload: .bool(granted))

            case .availableDisplays:
                let displays = try await fetchDisplays()
                return HelperIPCResponse(id: request.id, ok: true, payload: .displays(displays))

            case .availableWindows(let excludingSelf, let callerPID):
                let windows = try await fetchWindows(excludingSelf: excludingSelf, callerPID: callerPID)
                return HelperIPCResponse(id: request.id, ok: true, payload: .windows(windows))

            case .captureDisplay(let displayID, let includeCursor, let excludeSelfWindows, let callerPID, let additionalExcluded):
                let captured = try await captureDisplay(
                    displayID: displayID,
                    includeCursor: includeCursor,
                    excludeSelfWindows: excludeSelfWindows,
                    callerPID: callerPID,
                    additionalExcluded: Set(additionalExcluded)
                )
                return HelperIPCResponse(id: request.id, ok: true, payload: .capturedDisplay(captured))

            case .captureAllDisplays(let includeCursor, let excludeSelfWindows, let callerPID, let additionalExcluded):
                let captured = try await captureAllDisplays(
                    includeCursor: includeCursor,
                    excludeSelfWindows: excludeSelfWindows,
                    callerPID: callerPID,
                    additionalExcluded: Set(additionalExcluded)
                )
                return HelperIPCResponse(id: request.id, ok: true, payload: .capturedDisplays(captured))

            case .captureScreenRect(let quartzRect, let includeCursor, let excludeSelfWindows, let callerPID, let additionalExcluded):
                let captured = try await captureScreenRect(
                    quartzRect: quartzRect.cgRect,
                    includeCursor: includeCursor,
                    excludeSelfWindows: excludeSelfWindows,
                    callerPID: callerPID,
                    additionalExcluded: Set(additionalExcluded)
                )
                return HelperIPCResponse(id: request.id, ok: true, payload: .capturedRect(captured))

            case .captureWindow(let windowID, let trimShadow, let includeWallpaper, let wallpaperPaddingPoints, let includeCursor):
                let captured = try await captureWindow(
                    windowID: windowID,
                    trimShadow: trimShadow,
                    includeWallpaper: includeWallpaper,
                    wallpaperPaddingPoints: CGFloat(wallpaperPaddingPoints),
                    includeCursor: includeCursor
                )
                return HelperIPCResponse(id: request.id, ok: true, payload: .capturedWindow(captured))

            case .captureWallpaperRegion(let quartzRect, let scaleFactor):
                let frame = await captureWallpaperRegion(
                    quartzRect: quartzRect.cgRect,
                    scaleFactor: CGFloat(scaleFactor)
                )
                return HelperIPCResponse(id: request.id, ok: true, payload: .optionalFrame(frame))

            case .postScrollWheel(let quartzPoint, let deltaX, let deltaY, let moveCursorFirst):
                let ok = postScrollWheel(
                    at: quartzPoint.cgPoint,
                    deltaX: deltaX,
                    deltaY: deltaY,
                    moveCursorFirst: moveCursorFirst
                )
                return HelperIPCResponse(id: request.id, ok: true, payload: .bool(ok))

            case .detectAXElementChain(let appKitPoint, let primaryDisplayHeight, let minDimension, let maxDepth, let callerPID):
                let elements = detectAXElementChain(
                    appKitPoint: appKitPoint.cgPoint,
                    primaryDisplayHeight: CGFloat(primaryDisplayHeight),
                    minElementDimension: CGFloat(minDimension),
                    maxChainDepth: maxDepth,
                    callerPID: callerPID
                )
                return HelperIPCResponse(id: request.id, ok: true, payload: .axElements(elements))

            case .resolveBrowserWebAreaOrigin(let ownerPID):
                let point = resolveBrowserWebAreaOriginQuartz(ownerPID: ownerPID)
                return HelperIPCResponse(id: request.id, ok: true, payload: .optionalPoint(point.map(HelperPointDTO.init)))

            case .isExternalTextInputFocused:
                return HelperIPCResponse(id: request.id, ok: true, payload: .bool(isExternalTextInputFocused()))

            case .isPasswordInputFocused:
                return HelperIPCResponse(id: request.id, ok: true, payload: .bool(isPasswordInputFocused()))

            case .recordingBegin(let startReq):
                try await recorder.start(request: startReq)
                return HelperIPCResponse(id: request.id, ok: true, payload: .recordingStatus(try await recorder.status(startReq.sessionID)))

            case .recordingConfirm(let id):
                try await recorder.confirm(id)
                return HelperIPCResponse(id: request.id, ok: true, payload: .recordingStatus(try await recorder.status(id)))

            case .recordingStatus(let id):
                return HelperIPCResponse(id: request.id, ok: true, payload: .recordingStatus(try await recorder.status(id)))

            case .recordingPause(let id), .recordingResume(let id):
                if case .recordingPause = request.command {
                    try await recorder.setPaused(true, for: id)
                } else {
                    try await recorder.setPaused(false, for: id)
                }
                return HelperIPCResponse(id: request.id, ok: true, payload: .recordingStatus(try await recorder.status(id)))

            case .recordingStop(let id):
                let (path, reason) = try await recorder.stop(id)
                return HelperIPCResponse(id: request.id, ok: true, payload: .recordingSaved(sessionID: id, path: path, interruption: reason))

            case .recordingCancel(let id):
                try await recorder.discard(id)
                return HelperIPCResponse(id: request.id, ok: true, payload: .empty)

            case .shutdown:
                await shutdown()
                return HelperIPCResponse(id: request.id, ok: true, payload: .empty)
            }
        } catch is RecordingTarget.Missing {
            return HelperIPCResponse(id: request.id, ok: false, errorCode: "recording_target_lost")
        } catch let helperError as HelperEngineError {
            return HelperIPCResponse(
                id: request.id,
                ok: false,
                errorCode: helperError.code,
                errorMessage: helperError.message
            )
        } catch {
            let nsError = error as NSError
            if !CGPreflightScreenCaptureAccess() || (nsError.domain == SCStreamErrorDomain && nsError.code == -3801) {
                return HelperIPCResponse(
                    id: request.id,
                    ok: false,
                    errorCode: "screen_recording_denied",
                    errorMessage: error.localizedDescription
                )
            }
            return HelperIPCResponse(
                id: request.id,
                ok: false,
                errorCode: "capture_failed",
                errorMessage: error.localizedDescription
            )
        }
    }

    // MARK: - Display & Window Enumeration

    private func currentDisplayScaleLookup() async -> [CGDirectDisplayID: CGFloat] {
        await MainActor.run {
            var lookup: [CGDirectDisplayID: CGFloat] = [:]
            for screen in NSScreen.screens {
                if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                    lookup[CGDirectDisplayID(num.uint32Value)] = max(1.0, screen.backingScaleFactor)
                }
            }
            return lookup
        }
    }

    private func fallbackDisplaysFromNSScreen() async -> [HelperDisplayDTO] {
        await MainActor.run {
            let mainID = CGMainDisplayID()
            let primaryH = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height
                ?? NSScreen.screens.first?.frame.height
                ?? 900.0
            return NSScreen.screens.compactMap { screen in
                guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                    return nil
                }
                let displayID = CGDirectDisplayID(num.uint32Value)
                let cgBounds = CGDisplayBounds(displayID)
                let frame: CGRect
                if cgBounds.width > 0 && cgBounds.height > 0 {
                    frame = cgBounds
                } else {
                    frame = CGRect(
                        x: screen.frame.origin.x,
                        y: primaryH - screen.frame.maxY,
                        width: screen.frame.width,
                        height: screen.frame.height
                    )
                }
                return HelperDisplayDTO(
                    displayID: displayID,
                    frame: HelperRectDTO(frame),
                    backingScaleFactor: Double(max(1.0, screen.backingScaleFactor)),
                    isMain: displayID == mainID
                )
            }
        }
    }

    private func fetchDisplays() async throws -> [HelperDisplayDTO] {
        let scaleMap = await currentDisplayScaleLookup()
        if CGPreflightScreenCaptureAccess(),
           let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
           !content.displays.isEmpty {
            let mainID = CGMainDisplayID()
            return content.displays.map { scDisplay in
                let scale = scaleMap[scDisplay.displayID] ?? 2.0
                return HelperDisplayDTO(
                    displayID: scDisplay.displayID,
                    frame: HelperRectDTO(scDisplay.frame),
                    backingScaleFactor: Double(max(1.0, scale)),
                    isMain: scDisplay.displayID == mainID
                )
            }
        }
        return await fallbackDisplaysFromNSScreen()
    }

    private func fetchWindows(excludingSelf: Bool, callerPID: Int32) async throws -> [HelperWindowDTO] {
        let excludedPIDs: Set<pid_t> = excludingSelf ? [selfPID, callerPID] : []
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        let rawList = (CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]]) ?? []

        var result: [HelperWindowDTO] = []
        var seen = Set<UInt32>()

        for dict in rawList {
            guard let windowNumber = dict[kCGWindowNumber as String] as? UInt32,
                  let ownerPIDNum = dict[kCGWindowOwnerPID as String] as? Int32,
                  let boundsDict = dict[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else {
                continue
            }
            let layer = (dict[kCGWindowLayer as String] as? Int) ?? 0
            let alpha = (dict[kCGWindowAlpha as String] as? Double) ?? 1.0
            let isOnScreen = (dict[kCGWindowIsOnscreen as String] as? Bool) ?? true
            let sharingState = (dict[kCGWindowSharingState as String] as? Int) ?? 1

            guard isOnScreen,
                  sharingState != 0,
                  alpha > 0.05,
                  bounds.width >= 20,
                  bounds.height >= 20,
                  layer >= 0,
                  layer < 1000,
                  !excludedPIDs.contains(ownerPIDNum) else {
                continue
            }

            let ownerName = (dict[kCGWindowOwnerName as String] as? String) ?? ""
            let title = (dict[kCGWindowName as String] as? String) ?? ""
            let bundleID = NSRunningApplication(processIdentifier: ownerPIDNum)?.bundleIdentifier

            seen.insert(windowNumber)
            result.append(
                HelperWindowDTO(
                    windowID: windowNumber,
                    title: title,
                    ownerName: ownerName,
                    ownerPID: ownerPIDNum,
                    bundleIdentifier: bundleID,
                    frame: HelperRectDTO(bounds),
                    layer: layer,
                    isOnScreen: isOnScreen
                )
            )
        }

        // Enrich with ScreenCaptureKit windows when Screen Recording is granted (catches missing titles/windows).
        if CGPreflightScreenCaptureAccess(),
           let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true) {
            var scByID: [UInt32: SCWindow] = [:]
            for win in content.windows {
                scByID[win.windowID] = win
            }
            for i in 0..<result.count {
                let id = result[i].windowID
                if let scWin = scByID[id] {
                    let enrichedTitle = result[i].title.isEmpty ? (scWin.title ?? "") : result[i].title
                    let enrichedOwner = result[i].ownerName.isEmpty ? (scWin.owningApplication?.applicationName ?? "") : result[i].ownerName
                    let enrichedBundle = result[i].bundleIdentifier ?? scWin.owningApplication?.bundleIdentifier
                    result[i] = HelperWindowDTO(
                        windowID: id,
                        title: enrichedTitle,
                        ownerName: enrichedOwner,
                        ownerPID: result[i].ownerPID,
                        bundleIdentifier: enrichedBundle,
                        frame: result[i].frame,
                        layer: result[i].layer,
                        isOnScreen: result[i].isOnScreen
                    )
                }
            }
            for scWin in content.windows {
                guard !seen.contains(scWin.windowID),
                      scWin.isOnScreen,
                      scWin.frame.width >= 20,
                      scWin.frame.height >= 20,
                      scWin.windowLayer >= 0,
                      scWin.windowLayer < 1000 else { continue }
                let ownerPID = scWin.owningApplication?.processID ?? 0
                guard !excludedPIDs.contains(ownerPID) else { continue }
                result.append(
                    HelperWindowDTO(
                        windowID: scWin.windowID,
                        title: scWin.title ?? "",
                        ownerName: scWin.owningApplication?.applicationName ?? "",
                        ownerPID: ownerPID,
                        bundleIdentifier: scWin.owningApplication?.bundleIdentifier,
                        frame: HelperRectDTO(scWin.frame),
                        layer: scWin.windowLayer,
                        isOnScreen: scWin.isOnScreen
                    )
                )
            }
        }

        return result
    }

    // MARK: - Screen & Window Capture

    private func ensureScreenRecording() throws {
        guard CGPreflightScreenCaptureAccess() else {
            throw HelperEngineError(code: "screen_recording_denied", message: "Screen Recording permission is not granted to JiestHelper.")
        }
    }

    private func captureDisplay(
        displayID: UInt32,
        includeCursor: Bool,
        excludeSelfWindows: Bool,
        callerPID: Int32,
        additionalExcluded: Set<UInt32>
    ) async throws -> HelperCapturedDisplayDTO {
        try ensureScreenRecording()
        let scaleMap = await currentDisplayScaleLookup()
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let scDisplay = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
            throw HelperEngineError(code: "no_display", message: "No display available.")
        }

        let excludedPIDs: Set<pid_t> = excludeSelfWindows ? [selfPID, callerPID] : []
        let excluded = content.windows.filter { win in
            additionalExcluded.contains(win.windowID) || excludedPIDs.contains(win.owningApplication?.processID ?? 0)
        }

        let filter = SCContentFilter(display: scDisplay, excludingWindows: excluded)
        let fallbackScale = scaleMap[scDisplay.displayID] ?? 2.0
        let effectiveScale = max(1.0, max(CGFloat(filter.pointPixelScale), fallbackScale))
        let config = SCStreamConfiguration()
        config.width = max(1, Int((scDisplay.frame.width * effectiveScale).rounded()))
        config.height = max(1, Int((scDisplay.frame.height * effectiveScale).rounded()))
        config.showsCursor = includeCursor
        config.captureResolution = .best
        config.scalesToFit = false

        let image: CGImage
        do {
            image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        } catch {
            if #available(macOS 15.2, *) {
                image = try await SCScreenshotManager.captureImage(in: scDisplay.frame)
            } else {
                throw error
            }
        }

        let frameFile = try HelperFrameStore.writeFrame(image)
        let actualScale = scDisplay.frame.width > 0
            ? max(1.0, CGFloat(image.width) / scDisplay.frame.width)
            : effectiveScale
        let displayDTO = HelperDisplayDTO(
            displayID: scDisplay.displayID,
            frame: HelperRectDTO(scDisplay.frame),
            backingScaleFactor: Double(actualScale),
            isMain: scDisplay.displayID == CGMainDisplayID()
        )
        return HelperCapturedDisplayDTO(display: displayDTO, frameFile: frameFile)
    }

    private func captureAllDisplays(
        includeCursor: Bool,
        excludeSelfWindows: Bool,
        callerPID: Int32,
        additionalExcluded: Set<UInt32>
    ) async throws -> [HelperCapturedDisplayDTO] {
        try ensureScreenRecording()
        let scaleMap = await currentDisplayScaleLookup()
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard !content.displays.isEmpty else {
            throw HelperEngineError(code: "no_display", message: "No display available.")
        }

        let excludedPIDs: Set<pid_t> = excludeSelfWindows ? [selfPID, callerPID] : []
        let excluded = content.windows.filter { win in
            additionalExcluded.contains(win.windowID) || excludedPIDs.contains(win.owningApplication?.processID ?? 0)
        }

        let mainID = CGMainDisplayID()
        var results: [HelperCapturedDisplayDTO] = []
        results.reserveCapacity(content.displays.count)

        for scDisplay in content.displays {
            let filter = SCContentFilter(display: scDisplay, excludingWindows: excluded)
            let fallbackScale = scaleMap[scDisplay.displayID] ?? 2.0
            let effectiveScale = max(1.0, max(CGFloat(filter.pointPixelScale), fallbackScale))
            let config = SCStreamConfiguration()
            config.width = max(1, Int((scDisplay.frame.width * effectiveScale).rounded()))
            config.height = max(1, Int((scDisplay.frame.height * effectiveScale).rounded()))
            config.showsCursor = includeCursor
            config.captureResolution = .best
            config.scalesToFit = false

            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            let frameFile = try HelperFrameStore.writeFrame(image)
            let actualScale = scDisplay.frame.width > 0
                ? max(1.0, CGFloat(image.width) / scDisplay.frame.width)
                : effectiveScale
            let displayDTO = HelperDisplayDTO(
                displayID: scDisplay.displayID,
                frame: HelperRectDTO(scDisplay.frame),
                backingScaleFactor: Double(actualScale),
                isMain: scDisplay.displayID == mainID
            )
            results.append(HelperCapturedDisplayDTO(display: displayDTO, frameFile: frameFile))
        }
        return results
    }

    private func captureScreenRect(
        quartzRect: CGRect,
        includeCursor: Bool,
        excludeSelfWindows: Bool,
        callerPID: Int32,
        additionalExcluded: Set<UInt32>
    ) async throws -> HelperCapturedRectDTO {
        try ensureScreenRecording()
        let standardized = quartzRect.standardized
        guard standardized.width > 0, standardized.height > 0 else {
            throw HelperEngineError(code: "invalid_rect", message: "Invalid capture rectangle.")
        }

        let scaleMap = await currentDisplayScaleLookup()
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard !content.displays.isEmpty else {
            throw HelperEngineError(code: "no_display", message: "No display available.")
        }

        let intersecting = content.displays.filter {
            let inter = standardized.intersection($0.frame)
            return !inter.isNull && inter.width > 0 && inter.height > 0
        }
        guard !intersecting.isEmpty else {
            throw HelperEngineError(code: "invalid_rect", message: "Rectangle does not intersect any display.")
        }

        let excludedPIDs: Set<pid_t> = excludeSelfWindows ? [selfPID, callerPID] : []
        let excluded = content.windows.filter { win in
            additionalExcluded.contains(win.windowID) || excludedPIDs.contains(win.owningApplication?.processID ?? 0)
        }

        if intersecting.count == 1, let scDisplay = intersecting.first {
            let inter = standardized.intersection(scDisplay.frame)
            let filter = SCContentFilter(display: scDisplay, excludingWindows: excluded)
            let fallbackScale = scaleMap[scDisplay.displayID] ?? 2.0
            let effectiveScale = max(1.0, max(CGFloat(filter.pointPixelScale), fallbackScale))
            let localRect = CGRect(
                x: inter.minX - scDisplay.frame.minX,
                y: inter.minY - scDisplay.frame.minY,
                width: inter.width,
                height: inter.height
            )
            let config = SCStreamConfiguration()
            config.sourceRect = localRect
            config.width = max(1, Int((inter.width * effectiveScale).rounded()))
            config.height = max(1, Int((inter.height * effectiveScale).rounded()))
            config.showsCursor = includeCursor
            config.captureResolution = .best
            config.scalesToFit = false

            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            let frameFile = try HelperFrameStore.writeFrame(image)
            return HelperCapturedRectDTO(
                frameFile: frameFile,
                scaleFactor: Double(effectiveScale),
                displayID: scDisplay.displayID
            )
        }

        // Multi-display composite
        var snapshots: [(frame: CGRect, scale: CGFloat, displayID: UInt32, image: CGImage)] = []
        for scDisplay in intersecting {
            let filter = SCContentFilter(display: scDisplay, excludingWindows: excluded)
            let fallbackScale = scaleMap[scDisplay.displayID] ?? 2.0
            let effectiveScale = max(1.0, max(CGFloat(filter.pointPixelScale), fallbackScale))
            let config = SCStreamConfiguration()
            config.width = max(1, Int((scDisplay.frame.width * effectiveScale).rounded()))
            config.height = max(1, Int((scDisplay.frame.height * effectiveScale).rounded()))
            config.showsCursor = includeCursor
            config.captureResolution = .best
            config.scalesToFit = false

            let img = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            let actualScale = scDisplay.frame.width > 0 ? max(1.0, CGFloat(img.width) / scDisplay.frame.width) : effectiveScale
            snapshots.append((scDisplay.frame, actualScale, scDisplay.displayID, img))
        }

        let maxScale = snapshots.map(\.scale).max() ?? 2.0
        let outW = max(1, Int((standardized.width * maxScale).rounded()))
        let outH = max(1, Int((standardized.height * maxScale).rounded()))
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: outW * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            throw HelperEngineError(code: "capture_failed", message: "Failed to create composite context.")
        }

        for snap in snapshots {
            let inter = standardized.intersection(snap.frame)
            guard !inter.isNull, inter.width > 0, inter.height > 0 else { continue }
            let srcRect = CGRect(
                x: (inter.minX - snap.frame.minX) * snap.scale,
                y: (inter.minY - snap.frame.minY) * snap.scale,
                width: inter.width * snap.scale,
                height: inter.height * snap.scale
            ).integral
            guard let cropped = snap.image.cropping(to: srcRect) else { continue }
            let dstX = (inter.minX - standardized.minX) * maxScale
            let dstY = (standardized.maxY - inter.maxY) * maxScale
            let dstRect = CGRect(
                x: dstX,
                y: dstY,
                width: inter.width * maxScale,
                height: inter.height * maxScale
            )
            ctx.draw(cropped, in: dstRect)
        }

        guard let composited = ctx.makeImage() else {
            throw HelperEngineError(code: "capture_failed", message: "Failed to produce composited image.")
        }
        let frameFile = try HelperFrameStore.writeFrame(composited)
        return HelperCapturedRectDTO(
            frameFile: frameFile,
            scaleFactor: Double(maxScale),
            displayID: snapshots.first?.displayID
        )
    }

    private func captureWindow(
        windowID: UInt32,
        trimShadow: Bool,
        includeWallpaper: Bool,
        wallpaperPaddingPoints: CGFloat,
        includeCursor: Bool
    ) async throws -> HelperCapturedWindowDTO {
        try ensureScreenRecording()
        let scaleMap = await currentDisplayScaleLookup()
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let scWindow = content.windows.first(where: { $0.windowID == windowID }) else {
            throw HelperEngineError(code: "no_window", message: "Window is no longer available.")
        }

        let owningDisplay = resolveOwningDisplay(windowFrame: scWindow.frame, displays: content.displays)
        let isFullscreen = isFullscreenWindow(windowFrame: scWindow.frame, displayFrame: owningDisplay?.frame)

        let filter: SCContentFilter
        if isFullscreen, let owningDisplay {
            filter = SCContentFilter(display: owningDisplay, including: [scWindow])
        } else {
            filter = SCContentFilter(desktopIndependentWindow: scWindow)
        }

        let owningScale = owningDisplay.flatMap { scaleMap[$0.displayID] }
        let scale: CGFloat
        if let owningScale, owningScale > 0 {
            scale = owningScale
        } else if filter.pointPixelScale > 0 {
            scale = CGFloat(filter.pointPixelScale)
        } else {
            scale = 2.0
        }

        let contentRect: CGRect
        if isFullscreen, let displayFrame = owningDisplay?.frame {
            contentRect = scWindow.frame.intersection(displayFrame)
        } else if trimShadow {
            contentRect = scWindow.frame
        } else if filter.contentRect.width > 0,
                  filter.contentRect.height > 0,
                  filter.contentRect.width <= scWindow.frame.width + 240,
                  filter.contentRect.height <= scWindow.frame.height + 240 {
            contentRect = filter.contentRect
        } else {
            contentRect = scWindow.frame
        }

        let config = SCStreamConfiguration()
        config.width = max(1, Int((contentRect.width * scale).rounded()))
        config.height = max(1, Int((contentRect.height * scale).rounded()))
        config.showsCursor = includeCursor
        config.captureResolution = .best
        config.scalesToFit = false
        config.shouldBeOpaque = isFullscreen
        config.backgroundColor = Self.transparentBackgroundColor
        config.ignoreShadowsSingleWindow = isFullscreen || trimShadow

        let windowImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        let frameFile = try HelperFrameStore.writeFrame(windowImage)

        var wallpaperFile: HelperFrameFileDTO?
        if includeWallpaper, let scDisplay = owningDisplay {
            let nonDesktopWindows = content.windows.filter { $0.windowLayer >= 0 }
            let wallpaperFilter = SCContentFilter(display: scDisplay, excludingWindows: nonDesktopWindows)
            if #available(macOS 14.2, *) {
                wallpaperFilter.includeMenuBar = false
            }
            let paddedRect = scWindow.frame
                .insetBy(dx: -wallpaperPaddingPoints, dy: -wallpaperPaddingPoints)
                .intersection(scDisplay.frame)
            if !paddedRect.isNull, paddedRect.width > 2, paddedRect.height > 2 {
                let wpConfig = SCStreamConfiguration()
                wpConfig.sourceRect = CGRect(
                    x: paddedRect.minX - scDisplay.frame.minX,
                    y: paddedRect.minY - scDisplay.frame.minY,
                    width: paddedRect.width,
                    height: paddedRect.height
                )
                wpConfig.width = max(1, Int((paddedRect.width * scale).rounded()))
                wpConfig.height = max(1, Int((paddedRect.height * scale).rounded()))
                wpConfig.showsCursor = false
                wpConfig.captureResolution = .best
                wpConfig.scalesToFit = false
                if let wpImage = try? await SCScreenshotManager.captureImage(contentFilter: wallpaperFilter, configuration: wpConfig) {
                    wallpaperFile = try? HelperFrameStore.writeFrame(wpImage)
                }
            }
        }

        let infoDTO = HelperWindowDTO(
            windowID: scWindow.windowID,
            title: scWindow.title ?? "",
            ownerName: scWindow.owningApplication?.applicationName ?? "",
            ownerPID: scWindow.owningApplication?.processID ?? 0,
            bundleIdentifier: scWindow.owningApplication?.bundleIdentifier,
            frame: HelperRectDTO(scWindow.frame),
            layer: scWindow.windowLayer,
            isOnScreen: scWindow.isOnScreen
        )

        let owningPixelW = owningDisplay.map { Double(($0.frame.width * scale).rounded()) }
        let owningPixelH = owningDisplay.map { Double(($0.frame.height * scale).rounded()) }

        return HelperCapturedWindowDTO(
            frameFile: frameFile,
            wallpaperFile: wallpaperFile,
            windowInfo: infoDTO,
            scaleFactor: Double(scale),
            displayID: owningDisplay?.displayID,
            owningDisplayPixelWidth: owningPixelW,
            owningDisplayPixelHeight: owningPixelH,
            isFullscreen: isFullscreen
        )
    }

    private func captureWallpaperRegion(quartzRect: CGRect, scaleFactor: CGFloat) async -> HelperFrameFileDTO? {
        guard CGPreflightScreenCaptureAccess() else { return nil }
        let standardized = quartzRect.standardized
        guard !standardized.isNull, !standardized.isInfinite, standardized.width > 2, standardized.height > 2 else {
            return nil
        }
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
              !content.displays.isEmpty else {
            return nil
        }
        let scaleMap = await currentDisplayScaleLookup()
        let nonDesktopWindows = content.windows.filter { $0.windowLayer >= 0 }
        guard let scDisplay = content.displays.first(where: {
            let inter = standardized.intersection($0.frame)
            return !inter.isNull && inter.width > 1 && inter.height > 1
        }) else {
            return nil
        }

        let clipped = standardized.intersection(scDisplay.frame)
        guard !clipped.isNull, clipped.width > 2, clipped.height > 2 else { return nil }
        let wallpaperFilter = SCContentFilter(display: scDisplay, excludingWindows: nonDesktopWindows)
        if #available(macOS 14.2, *) {
            wallpaperFilter.includeMenuBar = false
        }
        let effectiveScale = max(1.0, max(scaleFactor, scaleMap[scDisplay.displayID] ?? 1.0))
        let wpConfig = SCStreamConfiguration()
        wpConfig.sourceRect = CGRect(
            x: clipped.minX - scDisplay.frame.minX,
            y: clipped.minY - scDisplay.frame.minY,
            width: clipped.width,
            height: clipped.height
        )
        wpConfig.width = max(1, Int((clipped.width * effectiveScale).rounded()))
        wpConfig.height = max(1, Int((clipped.height * effectiveScale).rounded()))
        wpConfig.showsCursor = false
        wpConfig.captureResolution = .best
        wpConfig.scalesToFit = false
        guard let img = try? await SCScreenshotManager.captureImage(contentFilter: wallpaperFilter, configuration: wpConfig) else {
            return nil
        }
        return try? HelperFrameStore.writeFrame(img)
    }

    private func resolveOwningDisplay(windowFrame: CGRect, displays: [SCDisplay]) -> SCDisplay? {
        guard !displays.isEmpty else { return nil }
        var best: SCDisplay?
        var bestArea: CGFloat = 0
        for display in displays {
            let inter = display.frame.intersection(windowFrame)
            guard !inter.isNull else { continue }
            let area = inter.width * inter.height
            if area > bestArea {
                bestArea = area
                best = display
            }
        }
        return best ?? displays.min {
            hypot(windowFrame.midX - $0.frame.midX, windowFrame.midY - $0.frame.midY)
                < hypot(windowFrame.midX - $1.frame.midX, windowFrame.midY - $1.frame.midY)
        }
    }

    private func isFullscreenWindow(windowFrame: CGRect, displayFrame: CGRect?) -> Bool {
        guard let displayFrame else { return false }
        let inter = windowFrame.intersection(displayFrame)
        guard !inter.isNull, abs(inter.width - displayFrame.width) <= 4.0 else { return false }
        if abs(inter.height - displayFrame.height) <= 4.0 { return true }
        let topInset = inter.minY - displayFrame.minY
        let flushBottom = abs(inter.maxY - displayFrame.maxY) <= 4.0
        return topInset >= 0 && topInset <= 120.0 && flushBottom && inter.height >= displayFrame.height * 0.85
    }

    // MARK: - Accessibility & Event Injection

    private func postScrollWheel(at quartzPoint: CGPoint, deltaX: Int32, deltaY: Int32, moveCursorFirst: Bool) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        if moveCursorFirst,
           let moveEvent = CGEvent(
            mouseEventSource: nil,
            mouseType: .mouseMoved,
            mouseCursorPosition: quartzPoint,
            mouseButton: .left
           ) {
            moveEvent.post(tap: .cghidEventTap)
        }

        let wheelCount: UInt32 = (deltaX != 0) ? 2 : 1
        guard let scrollEvent = CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: wheelCount,
            wheel1: deltaY,
            wheel2: deltaX,
            wheel3: 0
        ) else {
            return false
        }
        scrollEvent.location = quartzPoint
        scrollEvent.post(tap: .cghidEventTap)
        return true
    }

    private func detectAXElementChain(
        appKitPoint: CGPoint,
        primaryDisplayHeight: CGFloat,
        minElementDimension: CGFloat,
        maxChainDepth: Int,
        callerPID: pid_t
    ) -> [HelperDetectedElementDTO] {
        guard AXIsProcessTrusted() else { return [] }
        let startTime = CFAbsoluteTimeGetCurrent()
        let timeout: Float = 0.05
        let quartzPoint = CGPoint(x: appKitPoint.x, y: primaryDisplayHeight - appKitPoint.y)

        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, timeout)

        var hitElementRef: AXUIElement?
        let hitError = AXUIElementCopyElementAtPosition(
            systemWide,
            Float(quartzPoint.x),
            Float(quartzPoint.y),
            &hitElementRef
        )
        guard hitError == .success, let hitElement = hitElementRef else { return [] }

        var pid: pid_t = 0
        guard AXUIElementGetPid(hitElement, &pid) == .success,
              pid > 0,
              pid != selfPID,
              pid != callerPID else {
            return []
        }

        if axBackoffTracker.isBlacklisted(pid, now: startTime) {
            return []
        }

        AXUIElementSetMessagingTimeout(hitElement, timeout)
        var chain: [HelperDetectedElementDTO] = []
        var current: AXUIElement? = hitElement
        var depth = 0
        var lastError: AXError = .success

        while let element = current, depth < maxChainDepth {
            AXUIElementSetMessagingTimeout(element, timeout)
            if let detected = makeDetectedElement(
                from: element,
                pid: pid,
                depthFromLeaf: depth,
                primaryDisplayHeight: primaryDisplayHeight,
                minElementDimension: minElementDimension,
                lastError: &lastError
            ) {
                let duplicate = chain.contains {
                    abs($0.screenFrame.x - detected.screenFrame.x) <= 2.0 &&
                    abs($0.screenFrame.y - detected.screenFrame.y) <= 2.0 &&
                    abs($0.screenFrame.width - detected.screenFrame.width) <= 2.0 &&
                    abs($0.screenFrame.height - detected.screenFrame.height) <= 2.0
                }
                if !duplicate {
                    chain.append(detected)
                }
            }
            if lastError == .cannotComplete { break }

            var parentRef: CFTypeRef?
            let parentError = AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &parentRef)
            if parentError == .cannotComplete {
                lastError = .cannotComplete
                break
            }
            guard parentError == .success,
                  let parentValue = parentRef,
                  CFGetTypeID(parentValue) == AXUIElementGetTypeID() else {
                break
            }
            let nextEl = unsafeDowncast(parentValue, to: AXUIElement.self)
            let nextRole = copyStringAttribute(nextEl, attribute: kAXRoleAttribute as CFString)
            if nextRole == (kAXApplicationRole as String) || nextRole == "AXSystemWide" {
                break
            }
            current = nextEl
            depth += 1
            if CFAbsoluteTimeGetCurrent() - startTime > TimeInterval(timeout) { break }
        }

        axBackoffTracker.recordOutcome(
            pid: pid,
            elapsed: CFAbsoluteTimeGetCurrent() - startTime,
            error: lastError
        )
        return chain
    }

    private func makeDetectedElement(
        from element: AXUIElement,
        pid: pid_t,
        depthFromLeaf: Int,
        primaryDisplayHeight: CGFloat,
        minElementDimension: CGFloat,
        lastError: inout AXError
    ) -> HelperDetectedElementDTO? {
        var posRef: CFTypeRef?
        let posErr = AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef)
        if posErr == .cannotComplete { lastError = .cannotComplete; return nil }

        var sizeRef: CFTypeRef?
        let sizeErr = AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef)
        if sizeErr == .cannotComplete { lastError = .cannotComplete; return nil }

        guard posErr == .success, sizeErr == .success,
              let posVal = posRef, let sizeVal = sizeRef,
              CFGetTypeID(posVal) == AXValueGetTypeID(),
              CFGetTypeID(sizeVal) == AXValueGetTypeID() else {
            return nil
        }

        var quartzOrigin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(unsafeDowncast(posVal, to: AXValue.self), .cgPoint, &quartzOrigin),
              AXValueGetValue(unsafeDowncast(sizeVal, to: AXValue.self), .cgSize, &size),
              size.width.isFinite, size.height.isFinite,
              size.width >= minElementDimension, size.height >= minElementDimension else {
            return nil
        }

        let appKitFrame = CGRect(
            x: quartzOrigin.x,
            y: primaryDisplayHeight - quartzOrigin.y - size.height,
            width: size.width,
            height: size.height
        )
        let role = copyStringAttribute(element, attribute: kAXRoleAttribute as CFString) ?? "AXElement"
        let subrole = copyStringAttribute(element, attribute: kAXSubroleAttribute as CFString)
        let title = copyStringAttribute(element, attribute: kAXTitleAttribute as CFString)
            ?? copyStringAttribute(element, attribute: kAXDescriptionAttribute as CFString)

        return HelperDetectedElementDTO(
            role: role,
            subrole: subrole,
            title: title,
            screenFrame: HelperRectDTO(appKitFrame),
            ownerPID: pid,
            depthFromLeaf: depthFromLeaf
        )
    }

    private func copyStringAttribute(_ element: AXUIElement, attribute: CFString) -> String? {
        var valueRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &valueRef) == .success,
              let str = valueRef as? String else {
            return nil
        }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func resolveBrowserWebAreaOriginQuartz(ownerPID: pid_t) -> CGPoint? {
        guard AXIsProcessTrusted() else { return nil }
        let appElem = AXUIElementCreateApplication(ownerPID)
        var focusedWindowRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElem, kAXFocusedWindowAttribute as CFString, &focusedWindowRef) == .success,
              let windowElem = focusedWindowRef,
              CFGetTypeID(windowElem) == AXUIElementGetTypeID() else {
            return nil
        }
        return findAXWebAreaPosition(in: unsafeDowncast(windowElem, to: AXUIElement.self), depth: 0)
    }

    private func findAXWebAreaPosition(in element: AXUIElement, depth: Int) -> CGPoint? {
        guard depth < 8 else { return nil }
        var roleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef) == .success,
           let role = roleRef as? String,
           role == "AXWebArea" {
            var posRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
               let posVal = posRef,
               CFGetTypeID(posVal) == AXValueGetTypeID() {
                var point = CGPoint.zero
                if AXValueGetValue(unsafeDowncast(posVal, to: AXValue.self), .cgPoint, &point) {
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

    private func isExternalTextInputFocused() -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let systemWide = AXUIElementCreateSystemWide()
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focusedObj = focusedRef,
              CFGetTypeID(focusedObj) == AXUIElementGetTypeID() else {
            return false
        }
        let focusedElement = unsafeDowncast(focusedObj, to: AXUIElement.self)

        var roleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(focusedElement, kAXRoleAttribute as CFString, &roleRef) == .success,
           let role = roleRef as? String {
            let textRoles: Set<String> = [
                kAXTextFieldRole as String,
                kAXTextAreaRole as String,
                "AXSearchField",
                kAXComboBoxRole as String
            ]
            if textRoles.contains(role) { return true }
        }
        var editableRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(focusedElement, "AXEditable" as CFString, &editableRef) == .success,
           let editable = editableRef as? Bool, editable {
            return true
        }
        return false
    }

    private func isPasswordInputFocused() -> Bool {
        if IsSecureEventInputEnabled() { return true }
        guard AXIsProcessTrusted() else { return false }
        let systemWide = AXUIElementCreateSystemWide()
        var focusedObj: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedObj) == .success,
              let focused = focusedObj,
              CFGetTypeID(focused) == AXUIElementGetTypeID() else {
            return false
        }
        let element = unsafeDowncast(focused, to: AXUIElement.self)
        var subroleObj: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleObj) == .success,
           let subrole = subroleObj as? String,
           subrole == (kAXSecureTextFieldSubrole as String) {
            return true
        }
        var roleObj: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleObj) == .success,
           let role = roleObj as? String,
           role.localizedCaseInsensitiveContains("secure") {
            return true
        }
        return false
    }
}

private struct HelperEngineError: Error {
    let code: String
    let message: String
}

private final class HelperPIDBackoffTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var consecutiveFailures: [pid_t: Int] = [:]
    private var blacklistUntil: [pid_t: CFAbsoluteTime] = [:]

    func isBlacklisted(_ pid: pid_t, now: CFAbsoluteTime) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let expiry = blacklistUntil[pid] else { return false }
        if now >= expiry {
            blacklistUntil.removeValue(forKey: pid)
            consecutiveFailures.removeValue(forKey: pid)
            return false
        }
        return true
    }

    func recordOutcome(pid: pid_t, elapsed: TimeInterval, error: AXError) {
        guard pid > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        if elapsed > 0.045 || error == .cannotComplete {
            let next = (consecutiveFailures[pid] ?? 0) + 1
            if next >= 2 {
                blacklistUntil[pid] = CFAbsoluteTimeGetCurrent() + 5.0
                consecutiveFailures[pid] = 0
            } else {
                consecutiveFailures[pid] = next
            }
        } else {
            consecutiveFailures[pid] = 0
        }
    }
}

// MARK: - Helper-Side Screen Recorder (MP4 / GIF)

private actor HelperScreenRecorder {
    private var activeStream: SCStream?
    private var streamOutput: HelperRecordingOutput?
    private var activeOutputURL: URL?
    private var startup = RecordingStartup()
    private var sessionID: UUID? { startup.sessionID }
    private var target: RecordingTarget?
    private var shuttingDown = false
    private var streamDelegate: RecordingStreamDelegate?
    private var monitor: Task<Void, Never>?
    private var heartbeat = ContinuousClock.now
    private var interruption: RecordingInterruption?
    private var finalization: Task<String, Error>?
    private var finished = false

    private func check(_ id: UUID) throws {
        guard sessionID == id else {
            throw HelperEngineError(code: "recording_session_lost", message: "Recording session unavailable.")
        }
    }

    func status(_ id: UUID) throws -> HelperRecordingStatusDTO {
        try check(id)
        heartbeat = .now
        let snap = streamOutput?.snapshotStatus()
        return HelperRecordingStatusDTO(
            sessionID: id,
            interruption: interruption,
            isRecording: activeStream != nil && finalization == nil,
            isPaused: snap?.isPaused ?? false,
            frameCount: snap?.frameCount ?? 0,
            elapsedSeconds: snap?.elapsedSeconds ?? 0
        )
    }

    func setPaused(_ paused: Bool, for id: UUID) throws {
        try check(id)
        if paused { streamOutput?.pause() } else { streamOutput?.resume() }
    }

    func start(request: HelperRecordingStartRequestDTO) async throws {
        guard !shuttingDown, sessionID == nil || finished else {
            throw HelperEngineError(code: "recording_active", message: "A screen recording is already in progress.")
        }
        guard CGPreflightScreenCaptureAccess() else {
            throw HelperEngineError(code: "screen_recording_denied", message: "Screen Recording permission is required.")
        }
        let id = request.sessionID
        startup.begin(id)
        finished = false
        finalization = nil
        interruption = nil
        defer {
            if activeStream == nil && finalization == nil { startup.cancel(id) }
        }

        let shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        try startup.checkPending(id)
        let streamConfig = SCStreamConfiguration()
        let (filter, targetPointSize) = try request.target.resolve(in: shareable, config: streamConfig)
        let scaleFactor = await MainActor.run {
            NSScreen.screens.first {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == request.target.displayID
            }?.backingScaleFactor ?? 1
        }
        try startup.checkPending(id)

        let isGIF = request.format.lowercased() == "gif"
        let effectiveFPS = isGIF ? min(max(1, request.fps), 15) : max(1, request.fps)
        streamConfig.showsCursor = request.showCursor
        streamConfig.pixelFormat = kCVPixelFormatType_32BGRA
        streamConfig.colorSpaceName = CGColorSpace.sRGB
        streamConfig.preservesAspectRatio = false
        streamConfig.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(effectiveFPS))

        var pixelWidth = max(16, Int((targetPointSize.width * scaleFactor).rounded()))
        var pixelHeight = max(16, Int((targetPointSize.height * scaleFactor).rounded()))
        if let maxDim = request.maxDimension, max(pixelWidth, pixelHeight) > maxDim {
            let ratio = Double(maxDim) / Double(max(pixelWidth, pixelHeight))
            pixelWidth = max(16, Int((Double(pixelWidth) * ratio).rounded()))
            pixelHeight = max(16, Int((Double(pixelHeight) * ratio).rounded()))
        }
        pixelWidth = max(16, (pixelWidth / 2) * 2)
        pixelHeight = max(16, (pixelHeight / 2) * 2)
        streamConfig.width = pixelWidth
        streamConfig.height = pixelHeight

        let captureAudio = !isGIF && request.captureSystemAudio
        if captureAudio {
            streamConfig.capturesAudio = true
            streamConfig.sampleRate = 48_000
            streamConfig.channelCount = 2
        }

        let outputURL = URL(fileURLWithPath: request.outputPath)
        let output = HelperRecordingOutput(
            outputURL: outputURL,
            width: pixelWidth,
            height: pixelHeight,
            fps: effectiveFPS,
            isGIF: isGIF,
            captureSystemAudio: captureAudio,
            maxDurationSeconds: request.maxDurationSeconds
        )

        let delegate = RecordingStreamDelegate { [weak self] in
            Task { await self?.interrupt(id, reason: .streamFailed) }
        }
        let stream = SCStream(filter: filter, configuration: streamConfig, delegate: delegate)
        let videoQueue = DispatchQueue(label: "com.jiest.helper.recording.video", qos: .userInitiated)
        try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: videoQueue)
        if captureAudio {
            let audioQueue = DispatchQueue(label: "com.jiest.helper.recording.audio", qos: .userInitiated)
            try? stream.addStreamOutput(output, type: .audio, sampleHandlerQueue: audioQueue)
        }
        guard request.target.isAvailable() else { throw RecordingTarget.Missing() }
        do {
            try await stream.startCapture()
        } catch {
            guard request.target.isAvailable() else { throw RecordingTarget.Missing() }
            throw error
        }
        do {
            try startup.checkPending(id)
            guard request.target.isAvailable() else { throw RecordingTarget.Missing() }
        } catch {
            try? await stream.stopCapture()
            throw error
        }
        target = request.target
        self.activeStream = stream
        self.streamOutput = output
        self.activeOutputURL = outputURL
        self.streamDelegate = delegate
        heartbeat = .now
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, let self else { return }
                await self.checkStream(id)
            }
        }
        if let interruption { await interrupt(id, reason: interruption) }
    }

    func confirm(_ id: UUID) throws {
        try check(id)
        guard let output = streamOutput, activeStream != nil, target?.isAvailable() == true else {
            throw RecordingTarget.Missing()
        }
        try startup.confirm(id) { try output.openWriter() }
    }

    private func checkStream(_ id: UUID) async {
        guard sessionID == id, finalization == nil else { return }
        if !startup.confirmed, (try? startup.checkPending(id)) == nil {
            try? await discard(id)
        } else if streamOutput?.hasReachedGIFLimit == true {
            await interrupt(id, reason: .gifLimit)
        } else if target?.isAvailable() != true {
            await interrupt(id, reason: .targetLost)
        } else if heartbeat.duration(to: .now) > .seconds(10) {
            await interrupt(id, reason: .disconnected)
        }
    }

    private func interrupt(_ id: UUID, reason: RecordingInterruption) async {
        guard sessionID == id, finalization == nil else { return }
        guard startup.confirmed else {
            try? await discard(id)
            return
        }
        interruption = reason
        if activeStream != nil { _ = try? await stop(id) }
    }

    func stop(_ id: UUID) async throws -> (String, RecordingInterruption?) {
        try check(id)
        let reason = interruption
        if let finalization { return (try await finalization.value, reason) }
        guard startup.confirmed, let stream = activeStream, let output = streamOutput, let outputURL = activeOutputURL else {
            throw HelperEngineError(code: "no_recording", message: "No active screen recording to stop.")
        }
        monitor?.cancel()
        monitor = nil
        let work = Task {
            try? await stream.stopCapture()
            try await output.finish()
            return outputURL.path
        }
        finalization = work
        defer { releaseResources() }
        return (try await work.value, reason)
    }

    func discard(_ id: UUID) async throws {
        try check(id)
        guard finalization == nil else {
            throw HelperEngineError(code: "no_recording", message: "No active recording to discard.")
        }
        let stream = activeStream
        let output = streamOutput
        let url = startup.confirmed ? activeOutputURL : nil
        startup.cancel(id)
        releaseResources()
        output?.cancel()
        try? await stream?.stopCapture()
        if let url, FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }

    private func releaseResources() {
        monitor?.cancel()
        monitor = nil
        streamDelegate = nil
        activeStream = nil
        streamOutput = nil
        activeOutputURL = nil
        target = nil
        finished = true
    }

    func shutdown() async {
        shuttingDown = true
        guard let id = sessionID else { return }
        if startup.confirmed { _ = try? await stop(id) }
        else { try? await discard(id) }
    }
}

private final class HelperRecordingOutput: NSObject, SCStreamOutput, @unchecked Sendable {
    private let outputURL: URL
    private let isGIF: Bool
    private let fps: Int
    private let pixelWidth: Int
    private let pixelHeight: Int
    private let captureSystemAudio: Bool
    private let maxGIFDurationSeconds: TimeInterval
    private let gifFrameCapacity: Int
    private let maxGIFEstimatedBytes: Int = 50 * 1024 * 1024

    private let lock = NSLock()
    private var isStopped = false
    private var isPausedFlag = false
    private var pauseStartedPTS: CMTime = .invalid
    private var accumulatedPaused: CMTime = .zero
    private var needsPauseOffsetUpdate = false
    private var lastRawVideoPTS: CMTime = .invalid
    private var firstAdjustedPTS: CMTime = .invalid
    private var lastAppendedVideoPTS: CMTime = .invalid
    private var lastAppendedAudioPTS: CMTime = .invalid
    private var frameCount = 0
    private var elapsedSeconds: TimeInterval = 0

    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var hasStartedSession = false
    private var lastWriteError: Error?

    private var gifDestination: CGImageDestination?
    private let gifEncodeQueue = DispatchQueue(label: "com.jiest.helper.recording.gif", qos: .utility)
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private var isEncodingGIFFrame = false
    private var gifLimitReached = false
    private var gifEstimatedBytes = 0

    init(
        outputURL: URL,
        width: Int,
        height: Int,
        fps: Int,
        isGIF: Bool,
        captureSystemAudio: Bool,
        maxDurationSeconds: Int
    ) {
        self.outputURL = outputURL
        self.isGIF = isGIF
        self.captureSystemAudio = captureSystemAudio
        self.fps = max(1, fps)
        self.pixelWidth = width
        self.pixelHeight = height
        let resolvedMaxGIF = TimeInterval(min(max(maxDurationSeconds, 5), 60))
        self.maxGIFDurationSeconds = resolvedMaxGIF
        self.gifFrameCapacity = max(1, self.fps * Int(resolvedMaxGIF.rounded(.up)) + self.fps)
        super.init()
    }

    var hasReachedGIFLimit: Bool { lock.withLock { gifLimitReached } }

    func openWriter() throws {
        lock.lock()
        defer { lock.unlock() }
        let width = pixelWidth
        let height = pixelHeight
        guard !FileManager.default.fileExists(atPath: outputURL.path) else { throw CocoaError(.fileWriteFileExists) }
        try FileManager.default.createDirectory(
            at: outputURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        if !isGIF {
            let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
            writer.movieFragmentInterval = CMTime(seconds: 1, preferredTimescale: 600)
            let settings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
                AVVideoColorPropertiesKey: [
                    AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                    AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
                ],
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: max(2_000_000, width * height * 4),
                    AVVideoExpectedSourceFrameRateKey: self.fps
                ]
            ]
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
            input.expectsMediaDataInRealTime = true
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: input,
                sourcePixelBufferAttributes: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferWidthKey as String: width,
                    kCVPixelBufferHeightKey as String: height,
                    kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
                    kCVPixelBufferCGImageCompatibilityKey as String: true,
                    kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
                ]
            )
            writer.add(input)
            if captureSystemAudio {
                let audioSettings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 48_000,
                    AVNumberOfChannelsKey: 2,
                    AVEncoderBitRateKey: 128_000
                ]
                let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
                aInput.expectsMediaDataInRealTime = true
                if writer.canAdd(aInput) {
                    writer.add(aInput)
                    self.audioInput = aInput
                }
            }
            self.assetWriter = writer
            self.videoInput = input
            self.pixelBufferAdaptor = adaptor
        } else {
            guard let dest = CGImageDestinationCreateWithURL(
                outputURL as CFURL,
                UTType.gif.identifier as CFString,
                gifFrameCapacity,
                nil
            ) else {
                throw HelperEngineError(code: "gif_init_failed", message: "Failed to initialize GIF destination.")
            }
            let props: [CFString: Any] = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]]
            CGImageDestinationSetProperties(dest, props as CFDictionary)
            self.gifDestination = dest
        }
    }

    func snapshotStatus() -> (isPaused: Bool, frameCount: Int, elapsedSeconds: TimeInterval) {
        lock.withLock {
            (isPausedFlag, frameCount, elapsedSeconds)
        }
    }

    func pause() {
        lock.withLock {
            guard !isStopped, !isPausedFlag else { return }
            isPausedFlag = true
            pauseStartedPTS = lastRawVideoPTS.isValid ? lastRawVideoPTS : .invalid
        }
    }

    func resume() {
        lock.withLock {
            guard !isStopped, isPausedFlag else { return }
            isPausedFlag = false
            needsPauseOffsetUpdate = true
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard CMSampleBufferIsValid(sampleBuffer), CMSampleBufferDataIsReady(sampleBuffer) else { return }
        if type == .audio {
            handleAudio(sampleBuffer)
            return
        }
        guard type == .screen,
              Self.isCompleteFrame(sampleBuffer),
              let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }
        let rawPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard rawPTS.isValid else { return }
        if isGIF {
            handleGIF(imageBuffer, rawPTS: rawPTS)
        } else {
            handleMP4(imageBuffer, rawPTS: rawPTS)
        }
    }

    private func nextVideoPTSLocked(_ rawPTS: CMTime) -> CMTime? {
        guard !isPausedFlag, rawPTS.isValid else { return nil }
        lastRawVideoPTS = rawPTS
        if needsPauseOffsetUpdate {
            if pauseStartedPTS.isValid {
                let minFrame = CMTime(value: 1, timescale: CMTimeScale(max(1, fps)))
                let delta = CMTimeSubtract(CMTimeSubtract(rawPTS, pauseStartedPTS), minFrame)
                if delta.seconds > 0 {
                    accumulatedPaused = CMTimeAdd(accumulatedPaused, delta)
                }
            }
            pauseStartedPTS = .invalid
            needsPauseOffsetUpdate = false
        }
        let adjusted = CMTimeSubtract(rawPTS, accumulatedPaused)
        if lastAppendedVideoPTS.isValid, CMTimeCompare(adjusted, lastAppendedVideoPTS) <= 0 {
            return nil
        }
        if !firstAdjustedPTS.isValid {
            firstAdjustedPTS = adjusted
        }
        return adjusted
    }

    private func handleMP4(_ imageBuffer: CVPixelBuffer, rawPTS: CMTime) {
        lock.withLock {
            guard !isStopped,
                  let writer = assetWriter,
                  let input = videoInput,
                  let adaptor = pixelBufferAdaptor,
                  let adjustedPTS = nextVideoPTSLocked(rawPTS) else {
                return
            }
            if !hasStartedSession {
                guard writer.startWriting() else {
                    lastWriteError = writer.error
                    return
                }
                writer.startSession(atSourceTime: adjustedPTS)
                hasStartedSession = true
            }
            guard writer.status == .writing, input.isReadyForMoreMediaData else { return }
            guard let copied = copyFrame(imageBuffer) else { return }
            if adaptor.append(copied, withPresentationTime: adjustedPTS) {
                lastAppendedVideoPTS = adjustedPTS
                frameCount += 1
                elapsedSeconds = max(0, CMTimeSubtract(adjustedPTS, firstAdjustedPTS).seconds)
            } else if lastWriteError == nil {
                lastWriteError = writer.error
            }
        }
    }

    private func handleAudio(_ sampleBuffer: CMSampleBuffer) {
        lock.withLock {
            guard !isStopped, hasStartedSession, !isPausedFlag, !needsPauseOffsetUpdate, firstAdjustedPTS.isValid,
                  let writer = assetWriter, writer.status == .writing,
                  let aInput = audioInput, aInput.isReadyForMoreMediaData else { return }
            let rawPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            guard rawPTS.isValid else { return }
            let adjusted = accumulatedPaused == .zero ? rawPTS : CMTimeSubtract(rawPTS, accumulatedPaused)
            guard CMTimeCompare(adjusted, firstAdjustedPTS) >= 0 else { return }
            if lastAppendedAudioPTS.isValid, CMTimeCompare(adjusted, lastAppendedAudioPTS) <= 0 { return }
            if accumulatedPaused == .zero {
                if aInput.append(sampleBuffer) { lastAppendedAudioPTS = adjusted }
            } else if let shifted = Self.offsetAudio(sampleBuffer, by: accumulatedPaused), aInput.append(shifted) {
                lastAppendedAudioPTS = adjusted
            }
        }
    }

    private func handleGIF(_ imageBuffer: CVPixelBuffer, rawPTS: CMTime) {
        let shouldEncode: (TimeInterval, Int)? = lock.withLock {
            guard !isStopped, gifDestination != nil, !gifLimitReached, !isEncodingGIFFrame,
                  let adjustedPTS = nextVideoPTSLocked(rawPTS) else { return nil }
            lastAppendedVideoPTS = adjustedPTS
            let elapsed = max(0, CMTimeSubtract(adjustedPTS, firstAdjustedPTS).seconds)
            if elapsed >= maxGIFDurationSeconds || gifEstimatedBytes >= maxGIFEstimatedBytes || frameCount >= gifFrameCapacity {
                gifLimitReached = true
                return nil
            }
            isEncodingGIFFrame = true
            return (elapsed, fps)
        }
        guard let (elapsed, targetFPS) = shouldEncode else { return }
        let ciImage = CIImage(cvPixelBuffer: imageBuffer)
        let extent = ciImage.extent
        guard !extent.isInfinite, !extent.isNull, extent.width > 1, extent.height > 1,
              let cgImage = ciContext.createCGImage(ciImage, from: extent) else {
            lock.withLock { isEncodingGIFFrame = false }
            return
        }
        let delay = 1.0 / Double(targetFPS)
        gifEncodeQueue.async { [weak self] in
            guard let self else { return }
            self.lock.withLock {
                defer { self.isEncodingGIFFrame = false }
                guard !self.isStopped, let dest = self.gifDestination, self.frameCount < self.gifFrameCapacity else { return }
                let props: [CFString: Any] = [
                    kCGImagePropertyGIFDictionary: [
                        kCGImagePropertyGIFDelayTime: delay,
                        kCGImagePropertyGIFUnclampedDelayTime: delay
                    ]
                ]
                CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
                self.frameCount += 1
                self.elapsedSeconds = elapsed
                self.gifEstimatedBytes += max(4096, Int(Double(cgImage.width * cgImage.height) * 0.35))
                if self.gifEstimatedBytes >= self.maxGIFEstimatedBytes || self.frameCount >= self.gifFrameCapacity {
                    self.gifLimitReached = true
                }
            }
        }
    }

    private func copyFrame(_ source: CVPixelBuffer) -> CVPixelBuffer? {
        var dest: CVPixelBuffer?
        if let pool = pixelBufferAdaptor?.pixelBufferPool {
            CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &dest)
        }
        if dest == nil {
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: pixelWidth,
                kCVPixelBufferHeightKey as String: pixelHeight,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
                kCVPixelBufferCGImageCompatibilityKey as String: true,
                kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
            ]
            CVPixelBufferCreate(kCFAllocatorDefault, pixelWidth, pixelHeight, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &dest)
        }
        guard let destination = dest else { return nil }
        if let cs = CGColorSpace(name: CGColorSpace.sRGB) {
            CVBufferSetAttachment(destination, kCVImageBufferCGColorSpaceKey, cs, .shouldPropagate)
        }
        if CVPixelBufferGetWidth(source) == pixelWidth,
           CVPixelBufferGetHeight(source) == pixelHeight,
           CVPixelBufferGetPixelFormatType(source) == CVPixelBufferGetPixelFormatType(destination),
           CVPixelBufferGetPlaneCount(source) == 0,
           CVPixelBufferLockBaseAddress(source, .readOnly) == kCVReturnSuccess {
            defer { CVPixelBufferUnlockBaseAddress(source, .readOnly) }
            if CVPixelBufferLockBaseAddress(destination, []) == kCVReturnSuccess {
                defer { CVPixelBufferUnlockBaseAddress(destination, []) }
                if let src = CVPixelBufferGetBaseAddress(source), let dst = CVPixelBufferGetBaseAddress(destination) {
                    let srcRow = CVPixelBufferGetBytesPerRow(source)
                    let dstRow = CVPixelBufferGetBytesPerRow(destination)
                    let bytes = min(pixelWidth * 4, min(srcRow, dstRow))
                    for row in 0..<pixelHeight {
                        memcpy(dst.advanced(by: row * dstRow), src.advanced(by: row * srcRow), bytes)
                    }
                    return destination
                }
            }
        }
        let img = CIImage(cvPixelBuffer: source)
        let ext = img.extent
        guard !ext.isInfinite, !ext.isNull, ext.width > 0, ext.height > 0 else { return nil }
        let scaled = img.transformed(by: CGAffineTransform(scaleX: CGFloat(pixelWidth) / ext.width, y: CGFloat(pixelHeight) / ext.height))
        ciContext.render(scaled, to: destination, bounds: CGRect(x: 0, y: 0, width: CGFloat(pixelWidth), height: CGFloat(pixelHeight)), colorSpace: CGColorSpaceCreateDeviceRGB())
        return destination
    }

    private static func isCompleteFrame(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let attachments = attachmentsArray.first,
              let raw = attachments[.status] else { return false }
        let code = (raw as? NSNumber)?.intValue ?? (raw as? Int) ?? -1
        return SCFrameStatus(rawValue: code) == .complete
    }

    private static func offsetAudio(_ sampleBuffer: CMSampleBuffer, by offset: CMTime) -> CMSampleBuffer? {
        var count: CMItemCount = 0
        guard CMSampleBufferGetSampleTimingInfoArray(sampleBuffer, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count) == noErr, count > 0 else { return nil }
        var infos = Array(repeating: CMSampleTimingInfo(), count: count)
        guard CMSampleBufferGetSampleTimingInfoArray(sampleBuffer, entryCount: count, arrayToFill: &infos, entriesNeededOut: &count) == noErr else { return nil }
        for i in 0..<infos.count {
            infos[i].presentationTimeStamp = CMTimeSubtract(infos[i].presentationTimeStamp, offset)
            if infos[i].decodeTimeStamp.isValid {
                infos[i].decodeTimeStamp = CMTimeSubtract(infos[i].decodeTimeStamp, offset)
            }
        }
        var out: CMSampleBuffer?
        guard CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault, sampleBuffer: sampleBuffer, sampleTimingEntryCount: count, sampleTimingArray: &infos, sampleBufferOut: &out) == noErr else { return nil }
        return out
    }

    func finish() async throws {
        if isGIF {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                gifEncodeQueue.async { cont.resume() }
            }
        }
        let (writer, vIn, aIn, gif, started, count, err) = lock.withLock {
            isStopped = true
            return (assetWriter, videoInput, audioInput, gifDestination, hasStartedSession, frameCount, lastWriteError)
        }
        if !isGIF {
            guard let writer else { throw CocoaError(.fileWriteUnknown) }
            if started, count > 0 {
                guard writer.status == .writing else {
                    throw writer.error ?? err ?? CocoaError(.fileWriteUnknown)
                }
                vIn?.markAsFinished()
                aIn?.markAsFinished()
                await writer.finishWriting()
                if writer.status != .completed {
                    throw HelperEngineError(code: "mp4_finish_failed", message: writer.error?.localizedDescription ?? err?.localizedDescription ?? "MP4 finalization failed.")
                }
            } else {
                writer.cancelWriting()
                throw HelperEngineError(code: "no_frames", message: err?.localizedDescription ?? "No video frames were captured.")
            }
        } else {
            guard let gif, count > 0, CGImageDestinationFinalize(gif) else {
                throw HelperEngineError(code: "gif_finish_failed", message: "GIF finalization failed.")
            }
        }
    }

    func cancel() {
        lock.withLock {
            isStopped = true
            assetWriter?.cancelWriting()
            assetWriter = nil
            videoInput = nil
            audioInput = nil
            pixelBufferAdaptor = nil
            gifDestination = nil
        }
    }
}
