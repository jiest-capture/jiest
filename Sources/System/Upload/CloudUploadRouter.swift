import Foundation

/// Uploads screenshots to a Git hosting repository Contents REST endpoint (supports GitHub / GHE / Gitea, M3-10).
public actor RepoContentsUploadProvider {
    private let session: URLSession
    private var storedCredential: String?
    private let apiHost: String

    public init(apiHost: String = "api.github.com", session: URLSession = .shared) {
        self.apiHost = apiHost
        self.session = session
    }

    public func setCredential(_ credential: String) {
        self.storedCredential = credential
    }

    public func upload(
        data: Data,
        filename: String,
        config: GitHubUploadConfig,
        credentialOverride: String? = nil
    ) async throws -> UploadRecord {
        let owner = config.owner.trimmingCharacters(in: .whitespacesAndNewlines)
        let repo = config.repository.trimmingCharacters(in: .whitespacesAndNewlines)
        let branch = config.branch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "main" : config.branch
        guard !owner.isEmpty, !repo.isEmpty else {
            throw JiestError.cloudUploadFailed("Repository owner and name are required.")
        }
        guard let credential = (credentialOverride ?? storedCredential), !credential.isEmpty else {
            throw JiestError.cloudUploadFailed("Repository upload credential is missing.")
        }

        let cleanPrefix = config.pathPrefix
            .trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let remotePath = cleanPrefix.isEmpty ? filename : "\(cleanPrefix)/\(filename)"
        let encodedPath = remotePath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? remotePath

        var components = URLComponents()
        components.scheme = "https"
        components.host = apiHost
        components.path = "/repos/\(owner)/\(repo)/contents/\(remotePath)"
        guard let apiURL = components.url else {
            throw JiestError.cloudUploadFailed("Invalid repository contents API URL.")
        }

        var request = URLRequest(url: apiURL)
        request.httpMethod = "PUT"
        request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Jiest-macOS", forHTTPHeaderField: "User-Agent")

        let payload: [String: String] = [
            "message": "Upload \(filename) via Jiest",
            "content": data.base64EncodedString(),
            "branch": branch
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (responseData, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw JiestError.cloudUploadFailed("Invalid HTTP response from repository host.")
        }
        guard (200...299).contains(http.statusCode) else {
            let body = String(data: responseData, encoding: .utf8) ?? ""
            throw JiestError.cloudUploadFailed("Repository upload failed (HTTP \(http.statusCode)): \(body.prefix(200))")
        }

        let publicURL: URL
        let customCDN = config.customCDNBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        if !customCDN.isEmpty, let custom = URL(string: "\(customCDN)/\(encodedPath)") {
            publicURL = custom
        } else {
            var rawComponents = URLComponents()
            rawComponents.scheme = "https"
            rawComponents.host = "raw.githubusercontent.com"
            rawComponents.path = "/\(owner)/\(repo)/\(branch)/\(remotePath)"
            publicURL = rawComponents.url ?? apiURL
        }

        return UploadRecord(
            filename: filename,
            publicURL: publicURL,
            uploadedAt: Date(),
            byteCount: data.count,
            bucket: "\(owner)/\(repo)",
            objectKey: remotePath
        )
    }
}

/// Multi-provider cloud upload router supporting Amazon S3/MinIO, Cloudflare R2, Git Repo,
/// and Custom HTTP Webhooks, with automatic clipboard template formatting (M3-10).
public actor CloudUploadRouter {
    private let s3Service: any S3UploadServicing
    private let repoProvider: RepoContentsUploadProvider
    private let webhookProvider: CustomWebhookUploadProvider

    public init(
        s3Service: any S3UploadServicing,
        repoProvider: RepoContentsUploadProvider = RepoContentsUploadProvider(),
        webhookProvider: CustomWebhookUploadProvider = CustomWebhookUploadProvider()
    ) {
        self.s3Service = s3Service
        self.repoProvider = repoProvider
        self.webhookProvider = webhookProvider
    }

    public func upload(
        data: Data,
        filename: String,
        contentType: String,
        config: CloudUploadConfig
    ) async throws -> (record: UploadRecord, formattedClipboardText: String) {
        let record: UploadRecord
        switch config.activeProvider {
        case .s3Compatible:
            record = try await s3Service.upload(
                data: data,
                filename: filename,
                contentType: contentType,
                config: config.s3Config
            )

        case .cloudflareR2:
            var r2Config = config.s3Config
            if r2Config.region.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                r2Config.region = "auto"
            }
            record = try await s3Service.upload(
                data: data,
                filename: filename,
                contentType: contentType,
                config: r2Config
            )

        case .githubRepo:
            record = try await repoProvider.upload(
                data: data,
                filename: filename,
                config: config.githubConfig
            )

        case .customWebhook:
            record = try await webhookProvider.upload(
                data: data,
                filename: filename,
                contentType: contentType,
                config: config.webhookConfig
            )
        }

        let formatted = config.copyTemplate.format(
            url: record.publicURL,
            filename: record.filename,
            customTemplate: config.customCopyTemplate
        )
        return (record, formatted)
    }
}
