import SwiftUI

struct LibraryRemovalRequest {
    let action: LibraryRemovalAction
    let entries: [CaptureHistoryEntry]
}

struct LibraryRemovalFeedback {
    let title: String
    let failures: [String]
}

extension LibraryRemovalAction {
    func resultTitle(count: Int) -> String {
        switch self {
        case .removeFromLibrary: L10n.tr("library.removal.removed", count)
        case .moveToTrash: L10n.tr("library.removal.trashed", count)
        }
    }
}

struct LibraryRemovalReview: View {
    let request: LibraryRemovalRequest
    @ObservedObject var viewModel: LibraryPopoverViewModel

    var body: some View {
        let trash = request.action == .moveToTrash
        let count = request.entries.count
        VStack(alignment: .leading, spacing: 10) {
            Label(
                trash ? L10n.tr("library.removal.confirm_trash", count) : L10n.tr("library.removal.confirm_remove", count),
                systemImage: trash ? "trash" : "photo.stack"
            )
            .font(.headline)
            Text(trash ? L10n.tr("library.removal.trash_hint") : L10n.tr("library.removal.remove_hint"))
                .font(.callout)
                .foregroundStyle(.secondary)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(request.entries) { entry in
                        Text(entry.fileURL.lastPathComponent)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        Divider()
                    }
                }
            }
            HStack {
                Spacer()
                Button(L10n.tr("common.cancel")) { viewModel.pendingRemoval = nil }
                    .keyboardShortcut(.cancelAction)
                Button(
                    trash ? L10n.tr("library.removal.trash") : L10n.tr("library.removal.remove"),
                    role: trash ? .destructive : nil
                ) {
                    Task { await viewModel.confirmRemoval() }
                }
                .buttonStyle(.borderedProminent)
                .tint(trash ? Color.red : Color.accentColor)
            }
        }
        .padding(16)
    }
}

struct LibraryRemovalBanner: View {
    let feedback: LibraryRemovalFeedback
    @ObservedObject var viewModel: LibraryPopoverViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(feedback.title).fontWeight(.medium)
                if !feedback.failures.isEmpty {
                    Text(L10n.tr("library.removal.failed", feedback.failures.count))
                        .foregroundStyle(.orange)
                }
                Spacer()
                Button { viewModel.removalFeedback = nil } label: {
                    Image(systemName: "xmark.circle")
                }
                .buttonStyle(.plain)
                .help(L10n.tr("common.close"))
            }
            if !feedback.failures.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(feedback.failures.indices, id: \.self) { index in
                            Text(feedback.failures[index]).textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 84)
            }
        }
        .font(.callout)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.secondary.opacity(0.08))
    }
}
