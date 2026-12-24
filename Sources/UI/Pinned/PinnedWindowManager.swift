import AppKit
import Carbon.HIToolbox
import Combine
import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Borderless Always-On-Top Pinned Window Manager (`SPEC §8` + M1-3 Ghost Mode & Persistence)

@MainActor
final class PinnedWindowManager: PinnedWindowManaging {
    private let preferencesStore: PreferencesStore
    private let system: SystemModuleServices
    private weak var coordinator: (any AppCoordinating)?

    private var controllers: [UUID: PinnedFloatingWindowController] = [:]
    private(set) var pinnedWindowIDs: [UUID] = []
    private(set) var arePinnedWindowsVisible: Bool = true
    private var languageCancellable: AnyCancellable?

    var activeClickThroughCount: Int {
        controllers.values.filter(\.viewModel.isClickThrough).count
    }

    func arrangeInGrid() {
        let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let columns = 3
        let gap: CGFloat = 16
        var index = 0
        for id in pinnedWindowIDs {
            guard let window = controllers[id]?.window else { continue }
            let size = window.frame.size
            let column = index % columns
            let row = index / columns
            let origin = CGPoint(
                x: visible.minX + 20 + CGFloat(column) * (size.width + gap),
                y: visible.maxY - 20 - CGFloat(row + 1) * (size.height + gap)
            )
            window.setFrame(NSRect(origin: origin, size: size), display: true)
            index += 1
        }
    }

    private static var sessionDirectoryURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return appSupport
            .appendingPathComponent("Jiest", isDirectory: true)
            .appendingPathComponent("PinnedSession", isDirectory: true)
    }

    init(preferencesStore: PreferencesStore, system: SystemModuleServices) {
        self.preferencesStore = preferencesStore
        self.system = system

        languageCancellable = NotificationCenter.default.publisher(for: .jiestLanguageDidChange)
            .sink { [weak self] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.refreshLocalizationForOpenWindows()
                    }
                } else {
                    Task { @MainActor [weak self] in
                        self?.refreshLocalizationForOpenWindows()
                    }
                }
            }
    }

    private func refreshLocalizationForOpenWindows() {
        for controller in controllers.values {
            controller.refreshLocalization()
        }
    }

    func configure(coordinator: any AppCoordinating) {
        self.coordinator = coordinator
        for controller in controllers.values {
            controller.updateCoordinator(coordinator)
        }
    }

    @discardableResult
    func pinImage(
        _ image: CGImage,
        scaleFactor: CGFloat,
        initialFrame: CGRect?,
        title: String?
    ) -> UUID {
        pinImageInternal(
            id: UUID(),
            image: image,
            scaleFactor: scaleFactor,
            initialFrame: initialFrame,
            title: title,
            zoomScale: 1.0,
            opacity: 1.0,
            isClickThrough: false,
            persistAfter: true
        )
    }

    @discardableResult
    private func pinImageInternal(
        id: UUID,
        image: CGImage,
        scaleFactor: CGFloat,
        initialFrame: CGRect?,
        title: String?,
        zoomScale: CGFloat,
        opacity: CGFloat,
        isClickThrough: Bool,
        persistAfter: Bool
    ) -> UUID {
        let controller = PinnedFloatingWindowController(
            id: id,
            image: image,
            scaleFactor: max(scaleFactor, 1.0),
            initialFrame: initialFrame,
            title: title,
            cascadeOffsetIndex: pinnedWindowIDs.count,
            preferencesStore: preferencesStore,
            system: system,
            coordinator: coordinator
        )
        controller.onCloseRequested = { [weak self] closedID in
            self?.closePinnedWindow(id: closedID)
        }
        controller.onStateChanged = { [weak self] in
            self?.persistSessionIfEnabled()
            self?.coordinator?.uiServices.menuBar.refreshMenu()
        }

        if abs(zoomScale - 1.0) > 0.001 && initialFrame == nil {
            controller.setZoomScale(zoomScale, flashBadge: false)
        } else {
            controller.viewModel.zoomScale = zoomScale
        }
        controller.setOpacity(opacity, flashBadge: false)
        controller.setClickThrough(isClickThrough)

        controllers[id] = controller
        pinnedWindowIDs.append(id)

        if arePinnedWindowsVisible && !UIRuntimeEnvironment.isUnitTestHost {
            controller.present()
        }
        if persistAfter {
            persistSessionIfEnabled()
        }
        return id
    }

    func closePinnedWindow(id: UUID) {
        guard let controller = controllers.removeValue(forKey: id) else { return }
        pinnedWindowIDs.removeAll { $0 == id }
        controller.dismissWindow()
        persistSessionIfEnabled()
        coordinator?.uiServices.menuBar.refreshMenu()
    }

    func closeAllPinnedWindows() {
        let all = Array(controllers.values)
        controllers.removeAll()
        pinnedWindowIDs.removeAll()
        for controller in all {
            controller.dismissWindow()
        }
        persistSessionIfEnabled()
        coordinator?.uiServices.menuBar.refreshMenu()
    }

    func togglePinnedWindowsVisibility() {
        arePinnedWindowsVisible.toggle()
        guard !UIRuntimeEnvironment.isUnitTestHost else { return }
        for id in pinnedWindowIDs {
            if let controller = controllers[id] {
                if arePinnedWindowsVisible {
                    controller.present()
                } else {
                    controller.hideWindow()
                }
            }
        }
    }

    // MARK: - M1-3: Click-Through Ghost Mode, Continuous Opacity & Session Persistence

    func setClickThrough(_ enabled: Bool, for id: UUID) {
        controllers[id]?.setClickThrough(enabled)
        persistSessionIfEnabled()
        coordinator?.uiServices.menuBar.refreshMenu()
    }

    func disableAllClickThrough() {
        var changed = false
        for controller in controllers.values where controller.viewModel.isClickThrough {
            controller.setClickThrough(false)
            changed = true
        }
        if changed {
            persistSessionIfEnabled()
            coordinator?.uiServices.menuBar.refreshMenu()
            coordinator?.uiServices.editorWindows.showHUDNotification(
                title: L10n.tr("pinned.hud.ghost_disabled"),
                subtitle: nil,
                systemImage: "hand.point.up.left.fill",
                actionTitle: nil,
                onAction: nil
            )
        }
    }

    func setOpacity(_ opacity: CGFloat, for id: UUID) {
        controllers[id]?.setOpacity(opacity, flashBadge: true)
        persistSessionIfEnabled()
    }

    func restorePersistedPinnedWindows() async {
        guard !UIRuntimeEnvironment.isUnitTestHost else { return }
        guard preferencesStore.preferences.persistPinnedWindows else { return }

        let sessionDir = Self.sessionDirectoryURL
        let manifestURL = sessionDir.appendingPathComponent("manifest.json")
        guard FileManager.default.fileExists(atPath: manifestURL.path),
              let data = try? Data(contentsOf: manifestURL),
              let snapshots = try? JSONDecoder().decode([PinnedWindowSnapshot].self, from: data) else {
            return
        }

        for snap in snapshots {
            let imageURL = sessionDir.appendingPathComponent(snap.imageFileName)
            guard let source = CGImageSourceCreateWithURL(imageURL as CFURL, nil),
                  let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                continue
            }
            pinImageInternal(
                id: snap.id,
                image: cgImage,
                scaleFactor: snap.scaleFactor,
                initialFrame: snap.frame,
                title: snap.title,
                zoomScale: snap.zoomScale,
                opacity: snap.opacity,
                isClickThrough: snap.isClickThrough,
                persistAfter: false
            )
        }
    }

    private func persistSessionIfEnabled() {
        guard !UIRuntimeEnvironment.isUnitTestHost else { return }
        let sessionDir = Self.sessionDirectoryURL
        let manifestURL = sessionDir.appendingPathComponent("manifest.json")

        guard preferencesStore.preferences.persistPinnedWindows else {
            try? FileManager.default.removeItem(at: manifestURL)
            return
        }

        try? FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)

        var snapshots: [PinnedWindowSnapshot] = []
        var activeImageNames: Set<String> = []

        for id in pinnedWindowIDs {
            guard let controller = controllers[id] else { continue }
            let fileName = "\(id.uuidString).png"
            activeImageNames.insert(fileName)
            let imageURL = sessionDir.appendingPathComponent(fileName)
            if !FileManager.default.fileExists(atPath: imageURL.path) {
                Self.writePNG(controller.image, to: imageURL)
            }
            let frame = controller.window?.frame ?? CGRect(origin: .zero, size: controller.basePointSize)
            snapshots.append(PinnedWindowSnapshot(
                id: id,
                imageFileName: fileName,
                frame: frame,
                scaleFactor: controller.scaleFactor,
                zoomScale: controller.viewModel.zoomScale,
                opacity: controller.viewModel.opacity,
                isClickThrough: controller.viewModel.isClickThrough,
                title: controller.titleText
            ))
        }

        if let data = try? JSONEncoder().encode(snapshots) {
            try? data.write(to: manifestURL, options: .atomic)
        }

        if let contents = try? FileManager.default.contentsOfDirectory(at: sessionDir, includingPropertiesForKeys: nil) {
            for file in contents where file.pathExtension.lowercased() == "png" {
                if !activeImageNames.contains(file.lastPathComponent) {
                    try? FileManager.default.removeItem(at: file)
                }
            }
        }
    }

    private static func writePNG(_ image: CGImage, to url: URL) {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            return
        }
        CGImageDestinationAddImage(dest, image, nil)
        CGImageDestinationFinalize(dest)
    }

    // MARK: - Direct Inspection / Control Helpers (also used by Unit Tests)

    func zoomScale(for id: UUID) -> CGFloat? {
        controllers[id]?.viewModel.zoomScale
    }

    func setZoomScale(_ scale: CGFloat, for id: UUID) {
        controllers[id]?.setZoomScale(scale)
    }

    func isSemiTransparent(for id: UUID) -> Bool? {
        controllers[id]?.viewModel.isSemiTransparent
    }

    func toggleSemiTransparent(for id: UUID) {
        controllers[id]?.toggleSemiTransparent()
    }

    func isClickThrough(for id: UUID) -> Bool? {
        controllers[id]?.viewModel.isClickThrough
    }

    func opacity(for id: UUID) -> CGFloat? {
        controllers[id]?.viewModel.opacity
    }

    func windowController(for id: UUID) -> PinnedFloatingWindowController? {
        controllers[id]
    }
}

// MARK: - Pinned Window ViewModel

@MainActor
final class PinnedWindowViewModel: ObservableObject {
    @Published var zoomScale: CGFloat = 1.0
    @Published var opacity: CGFloat = 1.0
    @Published var isSemiTransparent: Bool = false
    @Published var isClickThrough: Bool = false
    @Published var isLocked: Bool = false
    @Published var isFlippedHorizontally: Bool = false
    @Published var isHovering: Bool = false
    @Published var showStatusBadge: Bool = false
    @Published var statusBadgeText: String = "100%"
    @Published var isDoodleMode: Bool = false
    @Published var doodleStrokes: [AreaOverlayAnnotationStroke] = []

    var formattedZoomPercentage: String {
        "\(Int((zoomScale * 100.0).rounded()))%"
    }

    var formattedOpacityPercentage: String {
        "\(Int((opacity * 100.0).rounded()))%"
    }
}

// MARK: - Clickable Floating Ghost-Exit Badge Panel

@MainActor
private final class GhostExitBadgePanel: NSPanel {
    init(onExit: @escaping @MainActor () -> Void) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 108, height: 24),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        ignoresMouseEvents = false
        sharingType = .none
        hidesOnDeactivate = false

        let badge = GhostExitBadgeView(onExit: onExit)
        let hosting = NSHostingController(rootView: badge)
        hosting.sizingOptions = []
        contentViewController = hosting
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func anchor(to parentFrame: NSRect) {
        let size = NSSize(width: 108, height: 24)
        let origin = NSPoint(
            x: parentFrame.maxX - size.width - 6,
            y: parentFrame.maxY - size.height - 6
        )
        setFrame(NSRect(origin: origin, size: size), display: true)
    }
}

private struct GhostExitBadgeView: View {
    let onExit: @MainActor () -> Void

    var body: some View {
        Button(action: onExit) {
            HStack(spacing: 4) {
                Image(systemName: "cursorarrow.rays")
                    .font(.system(size: 10, weight: .semibold))
                Text(L10n.tr("pinned.ghost.exit"))
                    .font(.system(size: 10, weight: .semibold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(Color.accentColor.opacity(0.92), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.28), lineWidth: 0.75))
        }
        .buttonStyle(.plain)
        .help(L10n.tr("pinned.ghost.exit_help"))
    }
}

// MARK: - Custom Borderless Pinned NSPanel

@MainActor
final class PinnedFloatingPanel: NSPanel {
    var onScrollZoom: (@MainActor (CGFloat) -> Void)?
    var onScrollOpacity: (@MainActor (CGFloat) -> Void)?
    var onEscapeOrClose: (@MainActor () -> Void)?
    var onCopyShortcut: (@MainActor () -> Void)?
    var onSaveShortcut: (@MainActor () -> Void)?
    var onZoomPresetShortcut: (@MainActor (CGFloat) -> Void)?
    var onFlipHorizontalShortcut: (@MainActor () -> Void)?
    var onToggleLockShortcut: (@MainActor () -> Void)?
    var onDoubleClickEdit: (@MainActor () -> Void)?
    var contextMenuProvider: (@MainActor () -> NSMenu)?

    override var canBecomeKey: Bool { !ignoresMouseEvents }
    override var canBecomeMain: Bool { false }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if Int(event.keyCode) == kVK_Escape {
            onEscapeOrClose?()
            return
        }
        if let key = event.charactersIgnoringModifiers?.lowercased() {
            if flags == [.command] {
                if key == "w" {
                    onEscapeOrClose?()
                    return
                }
                if key == "c" {
                    onCopyShortcut?()
                    return
                }
                if key == "s" {
                    onSaveShortcut?()
                    return
                }
            } else if flags.isEmpty {
                switch key {
                case "0":
                    onZoomPresetShortcut?(1.0)
                    return
                case "1":
                    onZoomPresetShortcut?(0.5)
                    return
                case "2":
                    onZoomPresetShortcut?(2.0)
                    return
                case "h":
                    onFlipHorizontalShortcut?()
                    return
                case "l":
                    onToggleLockShortcut?()
                    return
                default:
                    break
                }
            }
        }
        super.keyDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        onEscapeOrClose?()
    }

    override func scrollWheel(with event: NSEvent) {
        let delta = event.scrollingDeltaY
        guard abs(delta) > 0.01 else { return }
        if event.modifierFlags.contains(.option) {
            onScrollOpacity?(delta)
        } else {
            onScrollZoom?(delta)
        }
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            onDoubleClickEdit?()
            return
        }
        super.mouseDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        if let menu = contextMenuProvider?(), let content = contentView {
            NSMenu.popUpContextMenu(menu, with: event, for: content)
            return
        }
        super.rightMouseDown(with: event)
    }
}

// MARK: - Single Floating Pinned Window Controller

@MainActor
final class PinnedFloatingWindowController: NSWindowController, NSWindowDelegate {
    let id: UUID
    let image: CGImage
    let scaleFactor: CGFloat
    let basePointSize: CGSize
    let titleText: String?
    let viewModel = PinnedWindowViewModel()

    private let preferencesStore: PreferencesStore
    private let system: SystemModuleServices
    private weak var coordinator: (any AppCoordinating)?
    private var statusBadgeHideTask: Task<Void, Never>?
    private var ghostExitBadgePanel: GhostExitBadgePanel?
    private var isSnappingMove: Bool = false

    var onCloseRequested: (@MainActor (UUID) -> Void)?
    var onStateChanged: (@MainActor () -> Void)?

    static let minZoomScale: CGFloat = 0.2
    static let maxZoomScale: CGFloat = 4.0
    static let minOpacity: CGFloat = 0.15
    static let maxOpacity: CGFloat = 1.0
    private static let edgeSnapThreshold: CGFloat = 14.0

    init(
        id: UUID,
        image: CGImage,
        scaleFactor: CGFloat,
        initialFrame: CGRect?,
        title: String?,
        cascadeOffsetIndex: Int,
        preferencesStore: PreferencesStore,
        system: SystemModuleServices,
        coordinator: (any AppCoordinating)?
    ) {
        self.id = id
        self.image = image
        self.scaleFactor = max(scaleFactor, 1.0)
        self.basePointSize = CGSize(
            width: max(48, CGFloat(image.width) / max(scaleFactor, 1.0)),
            height: max(48, CGFloat(image.height) / max(scaleFactor, 1.0))
        )
        self.titleText = title
        self.preferencesStore = preferencesStore
        self.system = system
        self.coordinator = coordinator

        let frame = initialFrame ?? Self.defaultFrame(for: self.basePointSize, cascadeIndex: cascadeOffsetIndex)
        let panel = PinnedFloatingPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.title = title ?? L10n.tr("pinned.menu.title")

        super.init(window: panel)
        panel.delegate = self

        panel.onScrollZoom = { [weak self] delta in
            self?.handleScrollDelta(delta)
        }
        panel.onScrollOpacity = { [weak self] delta in
            self?.handleOpacityScrollDelta(delta)
        }
        panel.onEscapeOrClose = { [weak self] in
            guard let self else { return }
            self.onCloseRequested?(self.id)
        }
        panel.onCopyShortcut = { [weak self] in
            self?.copyImage()
        }
        panel.onSaveShortcut = { [weak self] in
            self?.saveImage()
        }
        panel.onZoomPresetShortcut = { [weak self] scale in
            self?.setZoomScale(scale)
        }
        panel.onFlipHorizontalShortcut = { [weak self] in
            self?.toggleHorizontalFlip()
        }
        panel.onToggleLockShortcut = { [weak self] in
            self?.toggleLocked()
        }
        panel.onDoubleClickEdit = { [weak self] in
            self?.openInEditor()
        }
        panel.contextMenuProvider = { [weak self] in
            self?.buildContextMenu() ?? NSMenu()
        }

        let nsImage = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        let contentView = PinnedWindowContentView(
            viewModel: viewModel,
            image: nsImage,
            makeDragPayload: { [weak self] in
                self?.makeDragOutPayload()
            },
            onSetZoomPreset: { [weak self] scale in self?.setZoomScale(scale) },
            onToggleSemiTransparent: { [weak self] in self?.toggleSemiTransparent() },
            onToggleClickThrough: { [weak self] in self?.toggleClickThrough() },
            onToggleLock: { [weak self] in self?.toggleLocked() },
            onToggleFlip: { [weak self] in self?.toggleHorizontalFlip() },
            onRunOCR: { [weak self] in self?.runOCR() },
            onEdit: { [weak self] in self?.openInEditor() },
            onCopy: { [weak self] in self?.copyImage() },
            onSave: { [weak self] in self?.saveImage() },
            onClose: { [weak self] in
                guard let self else { return }
                self.onCloseRequested?(self.id)
            }
        )
        let hosting = NSHostingController(rootView: contentView)
        hosting.sizingOptions = []
        panel.contentViewController = hosting
        panel.setFrame(frame, display: true)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updateCoordinator(_ coordinator: (any AppCoordinating)?) {
        self.coordinator = coordinator
    }

    func refreshLocalization() {
        window?.title = titleText ?? L10n.tr("pinned.menu.title")
        viewModel.objectWillChange.send()
    }

    func present() {
        window?.orderFrontRegardless()
        updateGhostExitBadge()
    }

    func hideWindow() {
        ghostExitBadgePanel?.orderOut(nil)
        window?.orderOut(nil)
    }

    func dismissWindow() {
        statusBadgeHideTask?.cancel()
        ghostExitBadgePanel?.orderOut(nil)
        ghostExitBadgePanel?.close()
        ghostExitBadgePanel = nil
        window?.orderOut(nil)
        window?.close()
    }

    // MARK: - NSWindowDelegate (Magnetic Edge Snap & Frame Persistence)

    func windowDidMove(_ notification: Notification) {
        guard !isSnappingMove, let win = window else { return }
        var frame = win.frame
        let screenVisible = (win.screen ?? NSScreen.main)?.visibleFrame
        if let visible = screenVisible {
            var snapped = false
            if abs(frame.minX - visible.minX) <= Self.edgeSnapThreshold {
                frame.origin.x = visible.minX
                snapped = true
            } else if abs(frame.maxX - visible.maxX) <= Self.edgeSnapThreshold {
                frame.origin.x = visible.maxX - frame.width
                snapped = true
            }
            if abs(frame.minY - visible.minY) <= Self.edgeSnapThreshold {
                frame.origin.y = visible.minY
                snapped = true
            } else if abs(frame.maxY - visible.maxY) <= Self.edgeSnapThreshold {
                frame.origin.y = visible.maxY - frame.height
                snapped = true
            }
            if snapped {
                isSnappingMove = true
                win.setFrameOrigin(frame.origin)
                isSnappingMove = false
            }
        }
        ghostExitBadgePanel?.anchor(to: win.frame)
        onStateChanged?()
    }

    // MARK: - Zoom, Continuous Opacity, Lock, Flip & Ghost Mode

    func setZoomScale(_ rawScale: CGFloat, flashBadge: Bool = true) {
        let clamped = min(max(rawScale, Self.minZoomScale), Self.maxZoomScale)
        viewModel.zoomScale = clamped

        if let window {
            let currentCenter = NSPoint(x: window.frame.midX, y: window.frame.midY)
            let newSize = NSSize(
                width: max(60, (basePointSize.width * clamped).rounded()),
                height: max(48, (basePointSize.height * clamped).rounded())
            )
            let newOrigin = NSPoint(
                x: currentCenter.x - newSize.width / 2,
                y: currentCenter.y - newSize.height / 2
            )
            window.setFrame(NSRect(origin: newOrigin, size: newSize), display: true, animate: false)
            ghostExitBadgePanel?.anchor(to: window.frame)
        }

        if flashBadge {
            flashStatusBadge(viewModel.formattedZoomPercentage)
        }
        onStateChanged?()
    }

    func setOpacity(_ rawOpacity: CGFloat, flashBadge: Bool = true) {
        let clamped = min(max(rawOpacity, Self.minOpacity), Self.maxOpacity)
        viewModel.opacity = clamped
        viewModel.isSemiTransparent = clamped < 0.99
        window?.alphaValue = clamped
        if flashBadge {
            flashStatusBadge(L10n.tr("pinned.badge.opacity", Int((clamped * 100.0).rounded())))
        }
        onStateChanged?()
    }

    func toggleSemiTransparent() {
        if viewModel.opacity < 0.99 {
            setOpacity(1.0, flashBadge: true)
        } else {
            setOpacity(0.5, flashBadge: true)
        }
    }

    func toggleLocked() {
        viewModel.isLocked.toggle()
        window?.isMovableByWindowBackground = !viewModel.isLocked
        flashStatusBadge(viewModel.isLocked ? "Locked" : "Unlocked")
    }

    func toggleHorizontalFlip() {
        viewModel.isFlippedHorizontally.toggle()
        flashStatusBadge(viewModel.isFlippedHorizontally ? "Flipped" : "Normal")
    }

    func setClickThrough(_ enabled: Bool) {
        viewModel.isClickThrough = enabled
        window?.ignoresMouseEvents = enabled
        if enabled {
            viewModel.isHovering = false
        }
        updateGhostExitBadge()
    }

    func toggleClickThrough() {
        setClickThrough(!viewModel.isClickThrough)
        onStateChanged?()
        if viewModel.isClickThrough {
            coordinator?.uiServices.editorWindows.showHUDNotification(
                title: L10n.tr("pinned.hud.ghost_enabled"),
                subtitle: L10n.tr("pinned.hud.ghost_enabled_subtitle"),
                systemImage: "cursorarrow.rays",
                actionTitle: "Restore",
                onAction: { [weak self] in
                    self?.setClickThrough(false)
                    self?.onStateChanged?()
                }
            )
        }
    }

    private func updateGhostExitBadge() {
        guard !UIRuntimeEnvironment.isUnitTestHost else { return }
        if viewModel.isClickThrough, let win = window, win.isVisible {
            let badge: GhostExitBadgePanel
            if let existing = ghostExitBadgePanel {
                badge = existing
            } else {
                badge = GhostExitBadgePanel { [weak self] in
                    self?.setClickThrough(false)
                    self?.onStateChanged?()
                }
                ghostExitBadgePanel = badge
            }
            badge.anchor(to: win.frame)
            badge.orderFrontRegardless()
        } else {
            ghostExitBadgePanel?.orderOut(nil)
        }
    }

    private func handleScrollDelta(_ deltaY: CGFloat) {
        let reversed = preferencesStore.preferences.reverseMouseWheelZoom
        let signed = reversed ? -deltaY : deltaY
        let factor = 1.0 + (signed * 0.012)
        setZoomScale(viewModel.zoomScale * max(0.85, min(1.15, factor)))
    }

    private func handleOpacityScrollDelta(_ deltaY: CGFloat) {
        let step = deltaY * 0.008
        setOpacity(viewModel.opacity + step, flashBadge: true)
    }

    private func flashStatusBadge(_ text: String) {
        viewModel.statusBadgeText = text
        viewModel.showStatusBadge = true
        statusBadgeHideTask?.cancel()
        statusBadgeHideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled else { return }
            self?.viewModel.showStatusBadge = false
        }
    }

    // MARK: - Actions & Context Menu

    func runOCR() {
        guard let rendered = compositedImage() else { return }
        coordinator?.performOCR(on: rendered, region: nil)
    }

    private func compositedImage() -> CGImage? {
        guard !viewModel.doodleStrokes.isEmpty else { return image }
        do {
            return try AreaMarkupCompositor.apply(
                to: image, selectionPointSize: CGSize(width: image.width, height: image.height),
                shape: .rectangle, lassoLocalPoints: [], strokes: viewModel.doodleStrokes
            )
        } catch {
            coordinator?.uiServices.editorWindows.showHUDNotification(
                title: L10n.tr("redact.output_failed"), subtitle: error.localizedDescription,
                systemImage: "exclamationmark.triangle", actionTitle: nil, onAction: nil
            )
            return nil
        }
    }

    func copyImage() {
        guard let rendered = compositedImage() else { return }
        do {
            try coordinator?.copyRenderedImage(rendered, scaleFactor: scaleFactor)
            coordinator?.uiServices.menuBar.flashConfirmationIcon()
            coordinator?.uiServices.editorWindows.showHUDNotification(
                title: L10n.tr("hud.copied_pinned_image"),
                subtitle: nil,
                systemImage: "doc.on.clipboard",
                actionTitle: nil,
                onAction: nil
            )
        } catch {
            coordinator?.uiServices.editorWindows.showHUDNotification(
                title: L10n.tr("hud.copy_failed"),
                subtitle: error.localizedDescription,
                systemImage: "exclamationmark.triangle",
                actionTitle: nil,
                onAction: nil
            )
        }
    }

    func saveImage() {
        guard let rendered = compositedImage() else { return }
        let meta = CaptureMetadata(
            capturedAt: Date(),
            mode: .area,
            sourceWindowTitle: titleText,
            backingScaleFactor: scaleFactor
        )
        do {
            let url = try coordinator?.saveRenderedImage(rendered, metadata: meta, customURL: nil)
            coordinator?.uiServices.menuBar.flashConfirmationIcon()
            coordinator?.uiServices.editorWindows.showHUDNotification(
                title: L10n.tr("hud.saved"),
                subtitle: url?.lastPathComponent,
                systemImage: "checkmark.circle",
                actionTitle: nil,
                onAction: nil
            )
        } catch {
            coordinator?.uiServices.editorWindows.showHUDNotification(
                title: L10n.tr("hud.save_failed"),
                subtitle: error.localizedDescription,
                systemImage: "exclamationmark.triangle",
                actionTitle: nil,
                onAction: nil
            )
        }
    }

    func openInEditor() {
        let meta = CaptureMetadata(
            capturedAt: Date(),
            mode: .area,
            sourceWindowTitle: titleText,
            backingScaleFactor: scaleFactor
        )
        guard let rendered = compositedImage() else { return }
        let result = CaptureResult(image: rendered, scaleFactor: scaleFactor, metadata: meta)
        coordinator?.uiServices.editorWindows.openEditor(for: result)
    }

    private func makeDragOutPayload() -> (provider: NSFilePromiseProvider, previewImage: NSImage?)? {
        guard let image = compositedImage() else { return nil }
        let meta = CaptureMetadata(
            capturedAt: Date(),
            mode: .area,
            sourceWindowTitle: titleText,
            backingScaleFactor: scaleFactor
        )
        let provider = system.exportClipboard.makeFilePromiseProvider(
            for: image,
            metadata: meta,
            preferences: preferencesStore.preferences
        )
        let preview = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        return (provider, preview)
    }

    func buildContextMenu() -> NSMenu {
        let menu = NSMenu(title: L10n.tr("pinned.menu.title"))
        menu.addItem(makeMenuItem(L10n.tr("common.edit"), action: #selector(menuEdit)))
        menu.addItem(makeMenuItem(L10n.tr("common.copy"), action: #selector(menuCopy)))
        menu.addItem(makeMenuItem(L10n.tr("common.save"), action: #selector(menuSave)))
        menu.addItem(makeMenuItem(L10n.tr("pinned.menu.ocr"), action: #selector(menuOCR)))
        menu.addItem(.separator())

        let z50 = makeMenuItem("50%", action: #selector(menuZoom50))
        z50.state = abs(viewModel.zoomScale - 0.5) < 0.02 ? .on : .off
        menu.addItem(z50)

        let z100 = makeMenuItem("100%", action: #selector(menuZoom100))
        z100.state = abs(viewModel.zoomScale - 1.0) < 0.02 ? .on : .off
        menu.addItem(z100)

        let z200 = makeMenuItem("200%", action: #selector(menuZoom200))
        z200.state = abs(viewModel.zoomScale - 2.0) < 0.02 ? .on : .off
        menu.addItem(z200)

        let semi = makeMenuItem(L10n.tr("pinned.menu.semi_transparent"), action: #selector(menuToggleOpacity))
        semi.state = viewModel.isSemiTransparent ? .on : .off
        menu.addItem(semi)

        let ghost = makeMenuItem(L10n.tr("pinned.menu.ghost_mode"), action: #selector(menuToggleClickThrough))
        ghost.state = viewModel.isClickThrough ? .on : .off
        menu.addItem(ghost)

        let lock = makeMenuItem(L10n.tr("pinned.menu.lock_position"), action: #selector(menuToggleLock))
        lock.state = viewModel.isLocked ? .on : .off
        menu.addItem(lock)

        let flip = makeMenuItem(L10n.tr("pinned.menu.flip_horizontally"), action: #selector(menuToggleFlip))
        flip.state = viewModel.isFlippedHorizontally ? .on : .off
        menu.addItem(flip)

        menu.addItem(.separator())
        let doodle = makeMenuItem(L10n.tr("pinned.menu.doodle"), action: #selector(menuToggleDoodle))
        doodle.state = viewModel.isDoodleMode ? .on : .off
        menu.addItem(doodle)
        menu.addItem(makeMenuItem(L10n.tr("pinned.menu.arrange"), action: #selector(menuArrange)))
        menu.addItem(.separator())
        menu.addItem(makeMenuItem(L10n.tr("common.close"), action: #selector(menuClose)))
        return menu
    }

    private func makeMenuItem(_ title: String, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    @objc private func menuEdit() { openInEditor() }
    @objc private func menuCopy() { copyImage() }
    @objc private func menuSave() { saveImage() }
    @objc private func menuOCR() { runOCR() }
    @objc private func menuZoom50() { setZoomScale(0.5) }
    @objc private func menuZoom100() { setZoomScale(1.0) }
    @objc private func menuZoom200() { setZoomScale(2.0) }
    @objc private func menuToggleOpacity() { toggleSemiTransparent() }
    @objc private func menuToggleClickThrough() { toggleClickThrough() }
    @objc private func menuToggleLock() { toggleLocked() }
    @objc private func menuToggleFlip() { toggleHorizontalFlip() }
    @objc private func menuToggleDoodle() { viewModel.isDoodleMode.toggle() }
    @objc private func menuArrange() {
        (coordinator?.uiServices.pinnedWindows as? PinnedWindowManager)?.arrangeInGrid()
    }
    @objc private func menuClose() { onCloseRequested?(id) }

    private static func defaultFrame(for pointSize: CGSize, cascadeIndex: Int) -> NSRect {
        let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let maxW = visible.width * 0.72
        let maxH = visible.height * 0.72
        let scale = min(1.0, min(maxW / max(pointSize.width, 1), maxH / max(pointSize.height, 1)))
        let width = max(120, (pointSize.width * scale).rounded())
        let height = max(90, (pointSize.height * scale).rounded())
        let offset = CGFloat((cascadeIndex % 8) * 24)
        let x = visible.midX - width / 2 + offset
        let y = visible.midY - height / 2 - offset
        return NSRect(x: x, y: y, width: width, height: height)
    }
}

// MARK: - SwiftUI Pinned Window Surface & Hover Overlay

private struct PinnedWindowContentView: View {
    @ObservedObject var viewModel: PinnedWindowViewModel
    @ObservedObject private var localization = LocalizationManager.shared
    let image: NSImage
    let makeDragPayload: @MainActor () -> (provider: NSFilePromiseProvider, previewImage: NSImage?)?
    let onSetZoomPreset: (CGFloat) -> Void
    let onToggleSemiTransparent: () -> Void
    let onToggleClickThrough: () -> Void
    let onToggleLock: () -> Void
    let onToggleFlip: () -> Void
    let onRunOCR: () -> Void
    let onEdit: () -> Void
    let onCopy: () -> Void
    let onSave: () -> Void
    let onClose: () -> Void

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .overlay {
                        if viewModel.isDoodleMode {
                            Color.clear
                                .contentShape(Rectangle())
                                .gesture(
                                    DragGesture(minimumDistance: 2)
                                        .onEnded { value in
                                            let width = max(proxy.size.width, 1)
                                            let height = max(proxy.size.height, 1)
                                            let pixelW = image.size.width
                                            let pixelH = image.size.height
                                            viewModel.doodleStrokes.append(AreaOverlayAnnotationStroke(
                                                tool: .arrow,
                                                start: CGPoint(x: value.startLocation.x / width * pixelW, y: value.startLocation.y / height * pixelH),
                                                end: CGPoint(x: value.location.x / width * pixelW, y: value.location.y / height * pixelH)
                                            ))
                                        }
                                )
                        }
                    }
                    .scaleEffect(x: viewModel.isFlippedHorizontally ? -1 : 1, y: 1)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(borderOverlay)

                if viewModel.showStatusBadge {
                    Text(viewModel.statusBadgeText)
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.black.opacity(0.72), in: Capsule())
                        .transition(.opacity)
                }

                if viewModel.isHovering && !viewModel.isClickThrough {
                    VStack {
                        if proxy.size.width < 290 {
                            compactHoverBar
                                .padding(6)
                        } else {
                            hoverActionBar
                                .padding(8)
                        }
                        Spacer()
                    }
                    .transition(.opacity)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .environment(\.locale, localization.resolvedLanguage.locale)
        .animation(.easeInOut(duration: 0.14), value: viewModel.isHovering)
        .animation(.easeInOut(duration: 0.14), value: viewModel.showStatusBadge)
        .onHover { hovering in
            viewModel.isHovering = hovering && !viewModel.isClickThrough
        }
    }

    @ViewBuilder
    private var borderOverlay: some View {
        if viewModel.isClickThrough {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(
                    Color.accentColor.opacity(0.85),
                    style: StrokeStyle(lineWidth: 1.8, dash: [6, 4])
                )
        } else if viewModel.isLocked {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.72), lineWidth: 1.4)
        } else {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.white.opacity(0.28), lineWidth: 1)
        }
    }

    private var compactHoverBar: some View {
        HStack(spacing: 4) {
            PinnedHoverIconButton(systemImage: "doc.on.clipboard", action: onCopy)
                .help(L10n.tr("pinned.tooltip.copy"))
            PinnedHoverIconButton(systemImage: "pencil", action: onEdit)
                .help(L10n.tr("pinned.tooltip.edit"))
            Menu {
                Button("50%") { onSetZoomPreset(0.5) }
                Button("100%") { onSetZoomPreset(1.0) }
                Button("200%") { onSetZoomPreset(2.0) }
                Divider()
                Button(L10n.tr("pinned.menu.semi_transparent"), action: onToggleSemiTransparent)
                Button(L10n.tr("pinned.menu.ghost_mode"), action: onToggleClickThrough)
                Button(viewModel.isLocked ? "Unlock Position" : "Lock Position", action: onToggleLock)
                Button("Flip Horizontally", action: onToggleFlip)
                Divider()
                Button(L10n.tr("pinned.menu.ocr"), action: onRunOCR)
                Button(L10n.tr("common.save"), action: onSave)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 22, height: 22)
            }
            .menuStyle(.borderlessButton)
            .frame(width: 24, height: 22)

            PinnedHoverIconButton(
                systemImage: "xmark",
                fontSize: 10.5,
                weight: .bold,
                action: onClose
            )
            .help(L10n.tr("pinned.tooltip.close"))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color.black.opacity(0.76), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.75))
    }

    private var hoverActionBar: some View {
        HStack(spacing: 4) {
            zoomPresetPill("50%", scale: 0.5)
            zoomPresetPill("100%", scale: 1.0)
            zoomPresetPill("200%", scale: 2.0)

            Divider().frame(height: 14).overlay(Color.white.opacity(0.25))

            PinnedHoverIconButton(
                systemImage: viewModel.isSemiTransparent ? "circle.lefthalf.filled" : "circle.inset.filled",
                foreground: viewModel.isSemiTransparent ? Color.accentColor : .white,
                action: onToggleSemiTransparent
            )
            .help(L10n.tr("pinned.tooltip.semi_transparent"))

            PinnedHoverIconButton(
                systemImage: "cursorarrow.rays",
                foreground: viewModel.isClickThrough ? Color.accentColor : .white,
                action: onToggleClickThrough
            )
            .help(L10n.tr("pinned.tooltip.ghost_mode"))

            PinnedHoverIconButton(
                systemImage: viewModel.isLocked ? "lock.fill" : "lock.open",
                foreground: viewModel.isLocked ? Color.orange : .white,
                action: onToggleLock
            )
            .help("Lock / Unlock Position (L)")

            PinnedHoverIconButton(
                systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right",
                foreground: viewModel.isFlippedHorizontally ? Color.accentColor : .white,
                action: onToggleFlip
            )
            .help("Flip Horizontally (H)")

            PinnedHoverIconButton(systemImage: "text.viewfinder", action: onRunOCR)
                .help(L10n.tr("pinned.tooltip.ocr"))

            ZStack {
                Image(systemName: "hand.draw")
                    .font(.system(size: 11))
                    .foregroundStyle(.white)
                DragOutOverlayRepresentable(
                    tooltip: L10n.tr("pinned.tooltip.drag_out"),
                    providerFactory: makeDragPayload
                )
            }
            .frame(width: 22, height: 22)

            PinnedHoverIconButton(systemImage: "pencil", action: onEdit)
                .help(L10n.tr("pinned.tooltip.edit"))

            PinnedHoverIconButton(systemImage: "doc.on.clipboard", action: onCopy)
                .help(L10n.tr("pinned.tooltip.copy"))

            PinnedHoverIconButton(
                systemImage: "xmark",
                fontSize: 10.5,
                weight: .bold,
                action: onClose
            )
            .help(L10n.tr("pinned.tooltip.close"))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color.black.opacity(0.76), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.75))
    }

    private func zoomPresetPill(_ title: String, scale: CGFloat) -> some View {
        let isActive = abs(viewModel.zoomScale - scale) < 0.02
        return Button(action: { onSetZoomPreset(scale) }) {
            Text(title)
                .font(.system(size: 10, weight: isActive ? .bold : .medium, design: .monospaced))
                .foregroundStyle(isActive ? Color.black : Color.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(
                    Capsule().fill(isActive ? Color.white : Color.white.opacity(0.14))
                )
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

private struct PinnedHoverIconButton: View {
    let systemImage: String
    var fontSize: CGFloat = 11
    var weight: Font.Weight = .regular
    var foreground: Color = .white
    let action: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: fontSize, weight: weight))
                .foregroundStyle(foreground)
                .frame(width: 22, height: 22)
                .background(
                    Circle().fill(isHovered ? Color.white.opacity(0.18) : Color.clear)
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .contentShape(Circle())
        .onHover { hovering in
            isHovered = hovering
        }
        .animation(.easeOut(duration: 0.10), value: isHovered)
    }
}
