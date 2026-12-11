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
    }

    func closeAllPinnedWindows() {
        let all = Array(controllers.values)
        controllers.removeAll()
        pinnedWindowIDs.removeAll()
        for controller in all {
            controller.dismissWindow()
        }
        persistSessionIfEnabled()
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
    }

    func disableAllClickThrough() {
        var changed = false
        for controller in controllers.values where controller.viewModel.isClickThrough {
            controller.setClickThrough(false)
            changed = true
        }
        if changed {
            persistSessionIfEnabled()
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

        // Clean up orphaned PNG files from closed pinned windows.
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
    @Published var isHovering: Bool = false
    @Published var showStatusBadge: Bool = false
    @Published var statusBadgeText: String = "100%"

    var formattedZoomPercentage: String {
        "\(Int((zoomScale * 100.0).rounded()))%"
    }

    var formattedOpacityPercentage: String {
        "\(Int((opacity * 100.0).rounded()))%"
    }
}

// MARK: - Custom Borderless Pinned NSPanel (Scroll Zoom, Option+Scroll Opacity, Esc, Cmd+C, Cmd+W, Double-Click, Right-Click Menu)

@MainActor
final class PinnedFloatingPanel: NSPanel {
    var onScrollZoom: (@MainActor (CGFloat) -> Void)?
    var onScrollOpacity: (@MainActor (CGFloat) -> Void)?
    var onEscapeOrClose: (@MainActor () -> Void)?
    var onCopyShortcut: (@MainActor () -> Void)?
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
        if flags == [.command], let key = event.charactersIgnoringModifiers?.lowercased() {
            if key == "w" {
                onEscapeOrClose?()
                return
            }
            if key == "c" {
                onCopyShortcut?()
                return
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
final class PinnedFloatingWindowController: NSWindowController {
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

    var onCloseRequested: (@MainActor (UUID) -> Void)?
    var onStateChanged: (@MainActor () -> Void)?

    static let minZoomScale: CGFloat = 0.2
    static let maxZoomScale: CGFloat = 4.0
    static let minOpacity: CGFloat = 0.15
    static let maxOpacity: CGFloat = 1.0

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
            onRunOCR: { [weak self] in self?.runOCR() },
            onEdit: { [weak self] in self?.openInEditor() },
            onCopy: { [weak self] in self?.copyImage() },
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
    }

    func hideWindow() {
        window?.orderOut(nil)
    }

    func dismissWindow() {
        statusBadgeHideTask?.cancel()
        window?.orderOut(nil)
        window?.close()
    }

    // MARK: - Zoom, Continuous Opacity & Ghost Mode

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

    func setClickThrough(_ enabled: Bool) {
        viewModel.isClickThrough = enabled
        window?.ignoresMouseEvents = enabled
        if enabled {
            viewModel.isHovering = false
        }
    }

    func toggleClickThrough() {
        setClickThrough(!viewModel.isClickThrough)
        onStateChanged?()
        if viewModel.isClickThrough {
            coordinator?.uiServices.editorWindows.showHUDNotification(
                title: L10n.tr("pinned.hud.ghost_enabled"),
                subtitle: L10n.tr("pinned.hud.ghost_enabled_subtitle"),
                systemImage: "cursorarrow.rays",
                actionTitle: nil,
                onAction: nil
            )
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
        coordinator?.performOCR(on: image, region: nil)
    }

    func copyImage() {
        do {
            try coordinator?.copyRenderedImage(image, scaleFactor: scaleFactor)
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

    func openInEditor() {
        let meta = CaptureMetadata(
            capturedAt: Date(),
            mode: .area,
            sourceWindowTitle: titleText,
            backingScaleFactor: scaleFactor
        )
        let result = CaptureResult(image: image, scaleFactor: scaleFactor, metadata: meta)
        coordinator?.uiServices.editorWindows.openEditor(for: result)
    }

    private func makeDragOutPayload() -> (provider: NSFilePromiseProvider, previewImage: NSImage?) {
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
    @objc private func menuOCR() { runOCR() }
    @objc private func menuZoom50() { setZoomScale(0.5) }
    @objc private func menuZoom100() { setZoomScale(1.0) }
    @objc private func menuZoom200() { setZoomScale(2.0) }
    @objc private func menuToggleOpacity() { toggleSemiTransparent() }
    @objc private func menuToggleClickThrough() { toggleClickThrough() }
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
    let onRunOCR: () -> Void
    let onEdit: () -> Void
    let onCopy: () -> Void
    let onClose: () -> Void

    var body: some View {
        ZStack {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fill)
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
                    hoverActionBar
                        .padding(8)
                    Spacer()
                }
                .transition(.opacity)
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
        } else {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.white.opacity(0.28), lineWidth: 1)
        }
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
