import Foundation

struct LibraryFileState: Sendable, Equatable {
    let identity: String
    var managed: Bool
    var hidden: Bool

    static func identity(at url: URL) throws -> String {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular,
              let volume = attrs[.systemNumber] as? NSNumber,
              let inode = attrs[.systemFileNumber] as? NSNumber,
              let size = attrs[.size] as? NSNumber,
              let modified = attrs[.modificationDate] as? Date else {
            throw LibraryRemovalError.changed
        }
        return "\(volume):\(inode):\(size):\(modified.timeIntervalSince1970.bitPattern)"
    }
}

extension CaptureHistoryEntry {
    var matchesCurrentFile: Bool {
        guard let libraryFile else { return true }
        return libraryFile.identity == (try? LibraryFileState.identity(at: fileURL))
    }
}

public enum LibraryRemovalAction: Sendable {
    case removeFromLibrary
    case moveToTrash
}

public struct LibraryRemovalReceipt: Sendable {
    let entry: CaptureHistoryEntry
    let previousState: LibraryFileState
    let record: LibrarySQLiteStore.StoredRecord?
    let trashedURL: URL?
}

enum LibraryRemovalError: LocalizedError {
    case changed, external, conflict, storage, unavailable

    var errorDescription: String? {
        switch self {
        case .changed: return L10n.tr("library.removal.changed")
        case .external: return L10n.tr("library.removal.external")
        case .conflict: return L10n.tr("library.removal.conflict")
        case .storage: return L10n.tr("library.removal.storage")
        case .unavailable: return L10n.tr("library.removal.unavailable")
        }
    }
}
