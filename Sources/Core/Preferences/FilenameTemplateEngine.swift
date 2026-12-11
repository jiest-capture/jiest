import CoreGraphics
import Foundation

/// Renders Jiest filename templates (`strftime` + custom tokens) into safe, collision-free file URLs (SPEC §11.4).
///
/// Default template: `JIEST-%Y%m%d-%H%M%S`
///
/// Supported tokens:
/// - Standard `strftime`: `%Y`, `%y`, `%m`, `%d`, `%H`, `%I`, `%M`, `%S`, `%p`, `%b`, `%B`, `%a`, `%A`, `%%`
/// - Jiest custom tokens:
///   - `%Q`: Calendar quarter (`Q1`–`Q4`)
///   - `%n`: Sanitized captured/active application name (or `Screen` if unknown)
///   - `%t`: Unix timestamp (seconds)
///   - `%w`: Exported image pixel width
///   - `%h`: Exported image pixel height
public struct FilenameTemplateEngine: Sendable {
    public static let defaultTemplate = "JIEST-%Y%m%d-%H%M%S"
    public static let legacyDefaultTemplate = "SCR-%Y%m%d-%H%M%S"

    public struct Context: Sendable {
        public var date: Date
        public var metadata: CaptureMetadata
        public var pixelSize: CGSize

        public init(
            date: Date = Date(),
            metadata: CaptureMetadata = CaptureMetadata(),
            pixelSize: CGSize = .zero
        ) {
            self.date = date
            self.metadata = metadata
            self.pixelSize = pixelSize
        }
    }

    public init() {}

    public func renderBaseName(
        template: String,
        context: Context,
        calendar: Calendar = Calendar(identifier: .gregorian),
        timeZone: TimeZone = .current,
        locale: Locale = Locale(identifier: "en_US_POSIX")
    ) -> String {
        var cal = calendar
        cal.timeZone = timeZone
        let comps = cal.dateComponents([.year, .month, .day, .hour, .minute, .second, .weekday], from: context.date)

        let year = comps.year ?? 2026
        let month = comps.month ?? 1
        let day = comps.day ?? 1
        let hour24 = comps.hour ?? 0
        let hour12 = ((hour24 + 11) % 12) + 1
        let minute = comps.minute ?? 0
        let second = comps.second ?? 0
        let quarter = ((month - 1) / 3) + 1

        let formatter = DateFormatter()
        formatter.calendar = cal
        formatter.timeZone = timeZone
        formatter.locale = locale

        func formatDate(_ pattern: String) -> String {
            formatter.dateFormat = pattern
            return formatter.string(from: context.date)
        }

        let appName = sanitizeFilename(context.metadata.sourceAppName ?? "Screen")
        let sourceTemplate = template.isEmpty ? Self.defaultTemplate : template

        var output = ""
        var iterator = sourceTemplate.makeIterator()
        while let ch = iterator.next() {
            guard ch == "%" else {
                output.append(ch)
                continue
            }
            guard let token = iterator.next() else {
                output.append("%")
                break
            }
            switch token {
            case "%": output.append("%")
            case "Y": output.append(String(format: "%04d", year))
            case "y": output.append(String(format: "%02d", year % 100))
            case "m": output.append(String(format: "%02d", month))
            case "d": output.append(String(format: "%02d", day))
            case "H": output.append(String(format: "%02d", hour24))
            case "I": output.append(String(format: "%02d", hour12))
            case "M": output.append(String(format: "%02d", minute))
            case "S": output.append(String(format: "%02d", second))
            case "p": output.append(hour24 < 12 ? "AM" : "PM")
            case "b": output.append(formatDate("MMM"))
            case "B": output.append(formatDate("MMMM"))
            case "a": output.append(formatDate("EEE"))
            case "A": output.append(formatDate("EEEE"))
            case "Q": output.append("Q\(quarter)")
            case "n": output.append(appName.isEmpty ? "Screen" : appName)
            case "t": output.append(String(Int(context.date.timeIntervalSince1970)))
            case "w": output.append(String(Int(context.pixelSize.width.rounded())))
            case "h": output.append(String(Int(context.pixelSize.height.rounded())))
            default:
                output.append("%")
                output.append(token)
            }
        }

        let sanitized = sanitizeFilename(output)
        return sanitized.isEmpty ? "JIEST-\(Int(context.date.timeIntervalSince1970))" : sanitized
    }

    /// Resolves a collision-free file URL, appending `-1`, `-2`, ... if the target file already exists (SPEC §11.4).
    public func makeUniqueFileURL(
        in directoryURL: URL,
        template: String,
        fileExtension: String,
        context: Context,
        fileManager: FileManager = .default
    ) -> URL {
        let baseName = renderBaseName(template: template, context: context)
        let ext = fileExtension.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        var candidate = directoryURL.appendingPathComponent("\(baseName).\(ext)")
        var suffix = 1
        while fileManager.fileExists(atPath: candidate.path) {
            candidate = directoryURL.appendingPathComponent("\(baseName)-\(suffix).\(ext)")
            suffix += 1
        }
        return candidate
    }

    public func makeUniqueFileURL(
        in directoryURL: URL,
        template: String,
        format: ImageExportFormat,
        context: Context,
        fileManager: FileManager = .default
    ) -> URL {
        makeUniqueFileURL(
            in: directoryURL,
            template: template,
            fileExtension: format.fileExtension,
            context: context,
            fileManager: fileManager
        )
    }

    public func sanitizeFilename(_ raw: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/:\\?%*|\"<>")
            .union(.controlCharacters)
            .union(.newlines)
        let parts = raw.components(separatedBy: forbidden)
        let joined = parts.joined(separator: "-")
        let collapsed = joined
            .replacingOccurrences(of: "--+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".-")))
        return String(collapsed.prefix(180))
    }
}
