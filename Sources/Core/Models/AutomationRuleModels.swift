import CoreGraphics
import Foundation

// MARK: - M3-7: Post-Capture Automation Rule Engine Models

/// Capture mode categories selectable as automation rule conditions.
public enum AutomationCaptureModeFilter: String, Sendable, Codable, CaseIterable, Hashable {
    case area
    case fullscreen
    case activeWindow
    case anyWindow
    case scrolling
    case delayed

    public var displayName: String {
        switch self {
        case .area: return L10n.tr("capture_mode.area")
        case .fullscreen: return L10n.tr("capture_mode.fullscreen")
        case .activeWindow: return L10n.tr("capture_mode.active_window")
        case .anyWindow: return L10n.tr("capture_mode.any_window")
        case .scrolling: return L10n.tr("capture_mode.scrolling_down")
        case .delayed: return L10n.tr("capture_mode.delayed")
        }
    }

    public func matches(_ mode: CaptureMode) -> Bool {
        switch (self, mode) {
        case (.area, .area), (.area, .repeatArea): return true
        case (.fullscreen, .fullscreen): return true
        case (.activeWindow, .activeWindow): return true
        case (.anyWindow, .anyWindow): return true
        case (.scrolling, .scrollingDown), (.scrolling, .scrollingUp): return true
        case (.delayed, .delayed): return true
        default: return false
        }
    }
}

/// Matching predicates evaluated against a `CaptureMetadata` + pixel size after screenshot capture.
public struct CaptureRuleCondition: Sendable, Codable, Equatable, Hashable {
    public var sourceBundleIDPrefix: String?
    public var sourceAppNameContains: String?
    public var windowTitleRegex: String?
    public var minPixelWidth: Int?
    public var minPixelHeight: Int?
    public var captureModes: [AutomationCaptureModeFilter]?

    private enum CodingKeys: String, CodingKey {
        case sourceBundleIDPrefix
        case sourceAppNameContains
        case windowTitleRegex
        case minPixelWidth
        case minPixelHeight
        case captureModes
    }

    public init(
        sourceBundleIDPrefix: String? = nil,
        sourceAppNameContains: String? = nil,
        windowTitleRegex: String? = nil,
        minPixelWidth: Int? = nil,
        minPixelHeight: Int? = nil,
        captureModes: [AutomationCaptureModeFilter]? = nil
    ) {
        self.sourceBundleIDPrefix = sourceBundleIDPrefix
        self.sourceAppNameContains = sourceAppNameContains
        self.windowTitleRegex = windowTitleRegex
        self.minPixelWidth = minPixelWidth
        self.minPixelHeight = minPixelHeight
        self.captureModes = captureModes
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            sourceBundleIDPrefix: try container.decodeIfPresent(String.self, forKey: .sourceBundleIDPrefix),
            sourceAppNameContains: try container.decodeIfPresent(String.self, forKey: .sourceAppNameContains),
            windowTitleRegex: try container.decodeIfPresent(String.self, forKey: .windowTitleRegex),
            minPixelWidth: try container.decodeIfPresent(Int.self, forKey: .minPixelWidth),
            minPixelHeight: try container.decodeIfPresent(Int.self, forKey: .minPixelHeight),
            captureModes: try container.decodeIfPresent([AutomationCaptureModeFilter].self, forKey: .captureModes)
        )
    }

    public func matches(metadata: CaptureMetadata, pixelSize: CGSize) -> Bool {
        if let prefix = sourceBundleIDPrefix, !prefix.isEmpty {
            guard let bundleID = metadata.sourceBundleID,
                  bundleID.lowercased().hasPrefix(prefix.lowercased()) else {
                return false
            }
        }
        if let appSub = sourceAppNameContains, !appSub.isEmpty {
            guard let appName = metadata.sourceAppName,
                  appName.localizedCaseInsensitiveContains(appSub) else {
                return false
            }
        }
        if let pattern = windowTitleRegex, !pattern.isEmpty {
            guard let title = metadata.sourceWindowTitle,
                  let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
                return false
            }
            let range = NSRange(title.startIndex..<title.endIndex, in: title)
            guard regex.firstMatch(in: title, range: range) != nil else {
                return false
            }
        }
        if let minW = minPixelWidth, Int(pixelSize.width) < minW {
            return false
        }
        if let minH = minPixelHeight, Int(pixelSize.height) < minH {
            return false
        }
        if let modes = captureModes, !modes.isEmpty {
            guard modes.contains(where: { $0.matches(metadata.mode) }) else {
                return false
            }
        }
        return true
    }
}

/// Automated post-capture actions executed when a `CaptureAutomationRule` matches.
public enum CaptureRuleAction: Sendable, Codable, Equatable, Hashable {
    case autoRedact
    case saveToFolder(path: String)
    case copyToClipboard
    case pinToScreen
    case uploadToCloud
    case copyOCRText
}

/// Declarative automation rule evaluated after capture completion.
public struct CaptureAutomationRule: Sendable, Codable, Identifiable, Equatable {
    public let id: UUID
    public var name: String
    public var isEnabled: Bool
    public var condition: CaptureRuleCondition
    public var actions: [CaptureRuleAction]
    public var stopProcessingSubsequentRules: Bool

    public init(
        id: UUID = UUID(),
        name: String,
        isEnabled: Bool = true,
        condition: CaptureRuleCondition = CaptureRuleCondition(),
        actions: [CaptureRuleAction] = [],
        stopProcessingSubsequentRules: Bool = false
    ) {
        self.id = id
        self.name = name
        self.isEnabled = isEnabled
        self.condition = condition
        self.actions = actions
        self.stopProcessingSubsequentRules = stopProcessingSubsequentRules
    }
}

// MARK: - M3-10: Multi-Provider Cloud Upload & Copy Link Templates

/// Supported cloud image hosting backends.
public enum UploadProviderKind: String, Sendable, Codable, CaseIterable, Hashable {
    case s3Compatible
    case cloudflareR2
    case githubRepo
    case customWebhook

    public var displayName: String {
        switch self {
        case .s3Compatible: return L10n.tr("upload.provider.s3")
        case .cloudflareR2: return L10n.tr("upload.provider.r2")
        case .githubRepo: return L10n.tr("upload.provider.github")
        case .customWebhook: return L10n.tr("upload.provider.webhook")
        }
    }
}

/// Clipboard output template applied after a cloud upload succeeds.
public enum UploadCopyTemplate: String, Sendable, Codable, CaseIterable, Hashable {
    case rawURL
    case markdown
    case html
    case bbcode
    case custom

    public var displayName: String {
        switch self {
        case .rawURL: return L10n.tr("upload.template.raw_url")
        case .markdown: return L10n.tr("upload.template.markdown")
        case .html: return L10n.tr("upload.template.html")
        case .bbcode: return L10n.tr("upload.template.bbcode")
        case .custom: return L10n.tr("upload.template.custom")
        }
    }

    public func format(url: URL, filename: String, customTemplate: String = "") -> String {
        let urlString = url.absoluteString
        let alt = (filename as NSString).deletingPathExtension
        switch self {
        case .rawURL:
            return urlString
        case .markdown:
            return "![\(alt)](\(urlString))"
        case .html:
            return "<img src=\"\(urlString)\" alt=\"\(alt)\" />"
        case .bbcode:
            return "[img]\(urlString)[/img]"
        case .custom:
            let tpl = customTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !tpl.isEmpty else { return urlString }
            return tpl
                .replacingOccurrences(of: "{url}", with: urlString)
                .replacingOccurrences(of: "{filename}", with: filename)
                .replacingOccurrences(of: "{alt}", with: alt)
        }
    }
}

/// GitHub Contents API (`PUT /repos/{owner}/{repo}/contents/{path}`) configuration.
public struct GitHubUploadConfig: Sendable, Codable, Equatable {
    public var owner: String
    public var repository: String
    public var branch: String
    public var pathPrefix: String
    public var customCDNBaseURL: String

    public init(
        owner: String = "",
        repository: String = "",
        branch: String = "main",
        pathPrefix: String = "screenshots/",
        customCDNBaseURL: String = ""
    ) {
        self.owner = owner
        self.repository = repository
        self.branch = branch
        self.pathPrefix = pathPrefix
        self.customCDNBaseURL = customCDNBaseURL
    }
}

/// Generic HTTP multipart/form-data webhook uploader (PicGo / Chevereto / Imgur / self-hosted APIs).
public struct CustomWebhookUploadConfig: Sendable, Codable, Equatable {
    public var endpointURL: String
    public var httpMethod: String
    public var fileFieldName: String
    public var authorizationHeader: String
    /// Dot-separated JSON key path to extract the returned image URL (e.g. `data.url`).
    public var responseURLJSONPath: String

    public init(
        endpointURL: String = "",
        httpMethod: String = "POST",
        fileFieldName: String = "file",
        authorizationHeader: String = "",
        responseURLJSONPath: String = "data.url"
    ) {
        self.endpointURL = endpointURL
        self.httpMethod = httpMethod
        self.fileFieldName = fileFieldName
        self.authorizationHeader = authorizationHeader
        self.responseURLJSONPath = responseURLJSONPath
    }
}

/// Unified multi-provider cloud upload configuration.
public struct CloudUploadConfig: Sendable, Codable, Equatable {
    public var activeProvider: UploadProviderKind
    public var copyTemplate: UploadCopyTemplate
    public var customCopyTemplate: String
    public var s3Config: S3UploadConfig
    public var githubConfig: GitHubUploadConfig
    public var webhookConfig: CustomWebhookUploadConfig

    public init(
        activeProvider: UploadProviderKind = .s3Compatible,
        copyTemplate: UploadCopyTemplate = .rawURL,
        customCopyTemplate: String = "![{alt}]({url})",
        s3Config: S3UploadConfig = S3UploadConfig(),
        githubConfig: GitHubUploadConfig = GitHubUploadConfig(),
        webhookConfig: CustomWebhookUploadConfig = CustomWebhookUploadConfig()
    ) {
        self.activeProvider = activeProvider
        self.copyTemplate = copyTemplate
        self.customCopyTemplate = customCopyTemplate
        self.s3Config = s3Config
        self.githubConfig = githubConfig
        self.webhookConfig = webhookConfig
    }
}
