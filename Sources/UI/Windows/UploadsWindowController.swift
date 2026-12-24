import AppKit
import Combine
import Foundation
import SwiftUI

// MARK: - Uploads History ViewModel

@MainActor
final class UploadsViewModel: ObservableObject {
    @Published var records: [UploadRecord] = []
    @Published var searchQuery: String = ""
    @Published var isLoading: Bool = false
    @Published var isDeletingRemote: Bool = false

    private let system: SystemModuleServices
    private weak var coordinator: (any AppCoordinating)?

    init(system: SystemModuleServices, coordinator: (any AppCoordinating)?) {
        self.system = system
        self.coordinator = coordinator
    }

    var filteredRecords: [UploadRecord] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return records }
        return records.filter {
            $0.filename.lowercased().contains(q)
                || $0.publicURL.absoluteString.lowercased().contains(q)
                || $0.bucket.lowercased().contains(q)
        }
    }

    var isSearching: Bool {
        !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func reload() {
        let service = system.s3Upload
        isLoading = true
        Task { @MainActor [weak self] in
            let fetched = await service.listUploadRecords()
            guard let self else { return }
            self.records = fetched.sorted { $0.uploadedAt > $1.uploadedAt }
            self.isLoading = false
        }
    }

    func copyLink(for record: UploadRecord, template: UploadCopyTemplate = .rawURL) {
        let formatted = template.format(url: record.publicURL, filename: record.filename)
        system.exportClipboard.copyTextToClipboard(formatted)
        coordinator?.uiServices.editorWindows.showHUDNotification(
            title: L10n.tr("hud.copied_upload_link"),
            subtitle: formatted,
            systemImage: "link",
            actionTitle: nil,
            onAction: nil
        )
    }

    func openInBrowser(_ record: UploadRecord) {
        guard !UIRuntimeEnvironment.isUnitTestHost else { return }
        NSWorkspace.shared.open(record.publicURL)
    }

    func deleteRecord(_ record: UploadRecord, deleteRemote: Bool = false) {
        let router = system.cloudUploadRouter
        let service = system.s3Upload
        let config = coordinator?.preferencesStore.preferences.cloudUploadConfig ?? CloudUploadConfig()

        if deleteRemote {
            isDeletingRemote = true
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if deleteRemote {
                    self.isDeletingRemote = false
                }
            }
            if deleteRemote {
                do {
                    try await router.deleteUpload(record: record, deleteRemote: true, config: config)
                    self.records.removeAll { $0.id == record.id }
                    self.coordinator?.uiServices.editorWindows.showHUDNotification(
                        title: L10n.tr("uploads.remote_delete_success"),
                        subtitle: record.filename,
                        systemImage: "trash.fill",
                        actionTitle: nil,
                        onAction: nil
                    )
                } catch {
                    self.coordinator?.uiServices.editorWindows.showHUDNotification(
                        title: L10n.tr("uploads.remote_delete_failed"),
                        subtitle: error.localizedDescription,
                        systemImage: "exclamationmark.triangle",
                        actionTitle: nil,
                        onAction: nil
                    )
                }
            } else {
                await service.deleteUploadRecord(id: record.id)
                self.records.removeAll { $0.id == record.id }
            }
        }
    }

    func clearAllRecords() {
        let service = system.s3Upload
        let ids = records.map(\.id)
        records.removeAll()
        Task { @MainActor in
            if let concreteS3 = service as? S3UploadService {
                await concreteS3.clearUploadRecords()
            } else {
                for id in ids {
                    await service.deleteUploadRecord(id: id)
                }
            }
        }
    }

    func openS3Preferences() {
        coordinator?.showPreferences(tab: .saveAndExport)
    }
}

// MARK: - Uploads Window Controller (`jiest://uploads`, SPEC §11.5)

@MainActor
final class UploadsWindowController: NSWindowController, NSWindowDelegate {
    static let defaultContentSize = NSSize(width: 640, height: 420)

    let viewModel: UploadsViewModel
    private weak var coordinator: (any AppCoordinating)?
    private var languageCancellable: AnyCancellable?
    private(set) var isWindowOpen: Bool = false

    var isOpenForReopen: Bool {
        if UIRuntimeEnvironment.isUnitTestHost {
            return isWindowOpen
        }
        return window?.isVisible == true || window?.isMiniaturized == true
    }

    init(system: SystemModuleServices, coordinator: (any AppCoordinating)?) {
        let vm = UploadsViewModel(system: system, coordinator: coordinator)
        self.viewModel = vm
        self.coordinator = coordinator

        let contentRect = NSRect(origin: .zero, size: Self.defaultContentSize)
        let window = NSWindow(
            contentRect: contentRect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: true
        )
        window.title = L10n.tr("uploads.window_title")
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 520, height: 320)

        super.init(window: window)
        window.delegate = self
        let hosting = NSHostingController(rootView: UploadsWindowView(viewModel: vm))
        hosting.sizingOptions = []
        window.contentViewController = hosting
        window.setContentSize(Self.defaultContentSize)
        window.center()

        languageCancellable = NotificationCenter.default.publisher(for: .jiestLanguageDidChange)
            .sink { [weak self] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.updateLocalizedWindowTitle()
                    }
                } else {
                    Task { @MainActor [weak self] in
                        self?.updateLocalizedWindowTitle()
                    }
                }
            }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updateLocalizedWindowTitle() {
        window?.title = L10n.tr("uploads.window_title")
        if !UIRuntimeEnvironment.isUnitTestHost, window?.isKeyWindow == true {
            AppMainMenuBuilder.installDefaultMainMenu(coordinator: coordinator)
        }
    }

    func present() {
        isWindowOpen = true
        updateLocalizedWindowTitle()
        viewModel.reload()
        guard !UIRuntimeEnvironment.isUnitTestHost, let window else { return }
        StandaloneWindowPolicy.shared.presentStandaloneWindow(
            window,
            kind: .uploads,
            installMenu: { [weak self] in
                AppMainMenuBuilder.installDefaultMainMenu(coordinator: self?.coordinator)
            }
        )
    }

    func bringToFront() {
        isWindowOpen = true
        updateLocalizedWindowTitle()
        guard !UIRuntimeEnvironment.isUnitTestHost, let window else { return }
        StandaloneWindowPolicy.shared.presentStandaloneWindow(
            window,
            kind: .uploads,
            installMenu: { [weak self] in
                AppMainMenuBuilder.installDefaultMainMenu(coordinator: self?.coordinator)
            }
        )
    }

    func windowDidBecomeKey(_ notification: Notification) {
        guard !UIRuntimeEnvironment.isUnitTestHost else { return }
        if let keyWindow = (notification.object as? NSWindow) ?? window {
            StandaloneWindowPolicy.shared.registerWindow(keyWindow, kind: .uploads)
        }
        AppMainMenuBuilder.installDefaultMainMenu(coordinator: coordinator)
    }

    func windowWillClose(_ notification: Notification) {
        isWindowOpen = false
        if !UIRuntimeEnvironment.isUnitTestHost,
           let closingWindow = (notification.object as? NSWindow) ?? window {
            StandaloneWindowPolicy.shared.unregisterWindow(closingWindow)
        }
    }
}

// MARK: - Uploads SwiftUI View

private struct UploadsWindowView: View {
    @ObservedObject var viewModel: UploadsViewModel
    @ObservedObject private var localization = LocalizationManager.shared
    @State private var showClearAllConfirm: Bool = false
    @State private var pendingDeleteRecord: UploadRecord? = nil

    @MainActor
    private static var cachedDateFormatters: [String: DateFormatter] = [:]

    private func formattedDate(_ date: Date) -> String {
        let locale = localization.resolvedLanguage.locale
        let key = locale.identifier
        let fmt: DateFormatter
        if let existing = Self.cachedDateFormatters[key] {
            fmt = existing
        } else {
            let created = DateFormatter()
            created.dateStyle = .medium
            created.timeStyle = .short
            created.locale = locale
            Self.cachedDateFormatters[key] = created
            fmt = created
        }
        return fmt.string(from: date)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    TextField(L10n.tr("uploads.search_placeholder"), text: $viewModel.searchQuery)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                    if !viewModel.searchQuery.isEmpty {
                        Button {
                            viewModel.searchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: BSTheme.cornerRadiusSmall, style: .continuous)
                        .fill(Color.primary.opacity(0.06))
                )

                Button {
                    viewModel.reload()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(L10n.tr("uploads.refresh_help"))

                if !viewModel.records.isEmpty {
                    Button(role: .destructive) {
                        showClearAllConfirm = true
                    } label: {
                        Text(L10n.tr("uploads.clear_all"))
                    }
                    .controlSize(.small)
                    .fixedSize()
                }

                Button(L10n.tr("uploads.s3_settings")) {
                    viewModel.openS3Preferences()
                }
                .controlSize(.small)
                .fixedSize()
            }
            .padding(12)

            Divider()

            if viewModel.filteredRecords.isEmpty && !viewModel.isLoading {
                emptyStateView
            } else {
                List {
                    ForEach(viewModel.filteredRecords) { record in
                        uploadRow(record)
                    }
                }
                .listStyle(.inset)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .environment(\.locale, localization.resolvedLanguage.locale)
        .confirmationDialog(
            L10n.tr("uploads.clear_all_confirm_title"),
            isPresented: $showClearAllConfirm,
            titleVisibility: .visible
        ) {
            Button(L10n.tr("uploads.clear_all_confirm_button", viewModel.records.count), role: .destructive) {
                viewModel.clearAllRecords()
            }
            Button(L10n.tr("common.cancel"), role: .cancel) {}
        }
        .confirmationDialog(
            L10n.tr("uploads.delete_confirm_title"),
            isPresented: Binding(
                get: { pendingDeleteRecord != nil },
                set: { if !$0 { pendingDeleteRecord = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingDeleteRecord
        ) { record in
            Button(L10n.tr("uploads.delete_record_only"), role: .destructive) {
                pendingDeleteRecord = nil
                viewModel.deleteRecord(record, deleteRemote: false)
            }
            Button(L10n.tr("uploads.delete_record_and_remote"), role: .destructive) {
                pendingDeleteRecord = nil
                viewModel.deleteRecord(record, deleteRemote: true)
            }
            Button(L10n.tr("common.cancel"), role: .cancel) {
                pendingDeleteRecord = nil
            }
        } message: { record in
            Text(L10n.tr("uploads.delete_confirm_message", record.filename))
        }
        .onAppear {
            viewModel.reload()
        }
    }

    @ViewBuilder
    private var emptyStateView: some View {
        if !viewModel.records.isEmpty && viewModel.isSearching {
            VStack(spacing: 10) {
                Spacer()
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 32, weight: .light))
                    .foregroundStyle(.tertiary)
                Text(L10n.tr("uploads.empty_search_title"))
                    .font(.system(size: 14, weight: .semibold))
                Text(L10n.tr("uploads.empty_search_subtitle"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 340)
                Button(L10n.tr("common.clear")) {
                    viewModel.searchQuery = ""
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 10) {
                Spacer()
                Image(systemName: "icloud.and.arrow.up")
                    .font(.system(size: 36, weight: .light))
                    .foregroundStyle(.tertiary)
                Text(L10n.tr("uploads.empty_title"))
                    .font(.system(size: 14, weight: .semibold))
                Text(L10n.tr("uploads.empty_subtitle"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 360)
                Button(L10n.tr("uploads.configure_button")) {
                    viewModel.openS3Preferences()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .fixedSize()
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func uploadRow(_ record: UploadRecord) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.accentColor.opacity(0.12))
                Image(systemName: "photo")
                    .font(.system(size: 15))
                    .foregroundStyle(Color.accentColor)
            }
            .frame(width: 38, height: 34)

            VStack(alignment: .leading, spacing: 2) {
                Text(record.filename)
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
                Text(record.publicURL.absoluteString)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 8) {
                    Text(formattedDate(record.uploadedAt))
                    Text("•")
                    Text(ByteCountFormatter.string(fromByteCount: Int64(record.byteCount), countStyle: .file))
                    Text("•")
                    Text(record.bucket)
                }
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
            }

            Spacer()

            HStack(spacing: 4) {
                Menu {
                    Button(L10n.tr("uploads.copy_raw_url")) {
                        viewModel.copyLink(for: record, template: .rawURL)
                    }
                    Button(L10n.tr("uploads.copy_markdown")) {
                        viewModel.copyLink(for: record, template: .markdown)
                    }
                    Button(L10n.tr("uploads.copy_html")) {
                        viewModel.copyLink(for: record, template: .html)
                    }
                    Button(L10n.tr("uploads.copy_bbcode")) {
                        viewModel.copyLink(for: record, template: .bbcode)
                    }
                } label: {
                    Image(systemName: "link")
                } primaryAction: {
                    viewModel.copyLink(for: record, template: .rawURL)
                }
                .menuStyle(.borderedButton)
                .controlSize(.small)
                .frame(width: 44)
                .help(L10n.tr("uploads.copy_link_help"))

                Button {
                    viewModel.openInBrowser(record)
                } label: {
                    Image(systemName: "safari")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(L10n.tr("uploads.open_browser_help"))

                Button(role: .destructive) {
                    pendingDeleteRecord = record
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(viewModel.isDeletingRemote)
                .help(L10n.tr("uploads.delete_record_help"))
            }
        }
        .padding(.vertical, 4)
    }
}
