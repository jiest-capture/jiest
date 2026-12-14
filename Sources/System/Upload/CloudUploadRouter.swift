import Foundation

/// Uploads screenshots to a Git hosting repository Contents REST endpoint (supports GitHub / GHE / Gitea, M3-10).
public actor RepoContentsUploadProvider {
    private struct RetryableHTTPFailure: Error {
        let statusCode: Int
        let message: String
    }

    private let session: URLSession
    private let secretStore: any SecretStoring
    private let secretAccount: String
    private var storedCredential: String?
    private let apiHost: String
    private let retryBaseDelayNanoseconds: UInt64

    public init(
        apiHost: String = "api.github.com",
        session: URLSession = .shared,
        secretStore: any SecretStoring = KeychainSecretStore(),
        secretAccount: String = "github-repo-pat",
        retryBaseDelayNanoseconds: UInt64 = 500_000_000
    ) {
        self.apiHost = apiHost
        self.session = session
        self.secretStore = secretStore
        self.secretAccount = secretAccount
        self.retryBaseDelayNanoseconds = retryBaseDelayNanoseconds
    }

    public func setCredential(_ credential: String) async {
        let trimmed = credential.trimmingCharacters(in: .whitespacesAndNewlines)
        self.storedCredential = trimmed.isEmpty ? nil : trimmed
        if trimmed.isEmpty {
            try? await secretStore.deleteSecret(account: secretAccount)
        } else {
            try? await secretStore.saveSecret(trimmed, account: secretAccount)
        }
    }

    public func saveCredential(_ credential: String) async throws {
        let trimmed = credential.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            self.storedCredential = nil
            try await secretStore.deleteSecret(account: secretAccount)
        } else {
            try await secretStore.saveSecret(trimmed, account: secretAccount)
            self.storedCredential = trimmed
        }
    }

    public func loadCredential() async -> String? {
        if let storedCredential, !storedCredential.isEmpty {
            return storedCredential
        }
        guard let loaded = try? await secretStore.loadSecret(account: secretAccount) else {
            return nil
        }
        let trimmed = loaded.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }
        storedCredential = trimmed
        return trimmed
    }

    public func upload(
        data: Data,
        filename: String,
        config: GitHubUploadConfig,
        credentialOverride: String? = nil,
        maxRetries: Int = 2,
        progress: UploadProgressHandler? = nil
    ) async throws -> UploadRecord {
        let owner = config.owner.trimmingCharacters(in: .whitespacesAndNewlines)
        let repo = config.repository.trimmingCharacters(in: .whitespacesAndNewlines)
        let branch = config.branch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "main" : config.branch
        guard !owner.isEmpty, !repo.isEmpty else {
            throw JiestError.cloudUploadFailed(L10n.tr("error.cloud.repo_missing_owner"))
        }
        let resolvedCredential: String?
        if let credentialOverride, !credentialOverride.isEmpty {
            resolvedCredential = credentialOverride
        } else {
            resolvedCredential = await loadCredential()
        }
        guard let credential = resolvedCredential, !credential.isEmpty else {
            throw JiestError.cloudUploadFailed(L10n.tr("error.cloud.repo_missing_credential"))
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
            throw JiestError.cloudUploadFailed(L10n.tr("error.cloud.repo_invalid_url"))
        }

        var request = URLRequest(url: apiURL)
        request.httpMethod = "PUT"
        request.timeoutInterval = 60
        request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Jiest-macOS", forHTTPHeaderField: "User-Agent")

        let payload: [String: String] = [
            "message": "Upload \(filename) via Jiest",
            "content": data.base64EncodedString(),
            "branch": branch
        ]
        let bodyData = try JSONSerialization.data(withJSONObject: payload)

        let session = self.session
        let requestTemplate = request

        do {
            try await UploadRetryPolicy.execute(
                maxRetries: maxRetries,
                baseDelayNanoseconds: retryBaseDelayNanoseconds,
                shouldRetry: { error in
                    if error is RetryableHTTPFailure { return true }
                    return UploadRetryPolicy.isRetryableError(error)
                }
            ) {
                progress?(0.0)
                let delegate = progress.map { UploadProgressTaskDelegate(onProgress: $0) }
                let (responseData, response) = try await session.upload(for: requestTemplate, from: bodyData, delegate: delegate)
                guard let http = response as? HTTPURLResponse else {
                    throw JiestError.cloudUploadFailed(L10n.tr("error.cloud.repo_invalid_response"))
                }
                guard (200...299).contains(http.statusCode) else {
                    let body = String(data: responseData, encoding: .utf8) ?? ""
                    let msg = "Repository upload failed (HTTP \(http.statusCode)): \(body.prefix(200))"
                    if UploadRetryPolicy.isRetryableHTTPStatus(http.statusCode) {
                        throw RetryableHTTPFailure(statusCode: http.statusCode, message: msg)
                    }
                    throw JiestError.cloudUploadFailed(msg)
                }
                progress?(1.0)
            }
        } catch let retryable as RetryableHTTPFailure {
            throw JiestError.cloudUploadFailed(retryable.message)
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

    /// Deletes an uploaded file from the Git repository via the Contents API (`GET` sha + `DELETE`).
    public func deleteRemoteFile(
        for record: UploadRecord,
        config: GitHubUploadConfig,
        credentialOverride: String? = nil
    ) async throws {
        let owner: String
        let repo: String
        let bucketParts = record.bucket.split(separator: "/", maxSplits: 1).map(String.init)
        if bucketParts.count == 2, !bucketParts[0].isEmpty, !bucketParts[1].isEmpty {
            owner = bucketParts[0]
            repo = bucketParts[1]
        } else {
            owner = config.owner.trimmingCharacters(in: .whitespacesAndNewlines)
            repo = config.repository.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let branch = config.branch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "main" : config.branch
        guard !owner.isEmpty, !repo.isEmpty else {
            throw JiestError.cloudUploadFailed(L10n.tr("error.cloud.repo_missing_owner"))
        }

        let resolvedCredential: String?
        if let credentialOverride, !credentialOverride.isEmpty {
            resolvedCredential = credentialOverride
        } else {
            resolvedCredential = await loadCredential()
        }
        guard let credential = resolvedCredential, !credential.isEmpty else {
            throw JiestError.cloudUploadFailed(L10n.tr("error.cloud.repo_missing_credential"))
        }

        let remotePath = record.objectKey.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        var getComponents = URLComponents()
        getComponents.scheme = "https"
        getComponents.host = apiHost
        getComponents.path = "/repos/\(owner)/\(repo)/contents/\(remotePath)"
        getComponents.queryItems = [URLQueryItem(name: "ref", value: branch)]
        guard let getURL = getComponents.url else {
            throw JiestError.cloudUploadFailed(L10n.tr("error.cloud.repo_invalid_url"))
        }

        var getRequest = URLRequest(url: getURL)
        getRequest.httpMethod = "GET"
        getRequest.timeoutInterval = 30
        getRequest.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
        getRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        getRequest.setValue("Jiest-macOS", forHTTPHeaderField: "User-Agent")

        let (metaData, metaResponse) = try await session.data(for: getRequest)
        guard let metaHTTP = metaResponse as? HTTPURLResponse else {
            throw JiestError.cloudUploadFailed(L10n.tr("error.cloud.repo_invalid_response"))
        }
        if metaHTTP.statusCode == 404 {
            return
        }
        guard (200...299).contains(metaHTTP.statusCode),
              let json = try? JSONSerialization.jsonObject(with: metaData) as? [String: Any],
              let sha = json["sha"] as? String, !sha.isEmpty else {
            let body = String(data: metaData, encoding: .utf8) ?? ""
            throw JiestError.cloudUploadFailed("Repository file lookup failed (HTTP \(metaHTTP.statusCode)): \(body.prefix(200))")
        }

        var deleteComponents = URLComponents()
        deleteComponents.scheme = "https"
        deleteComponents.host = apiHost
        deleteComponents.path = "/repos/\(owner)/\(repo)/contents/\(remotePath)"
        guard let deleteURL = deleteComponents.url else {
            throw JiestError.cloudUploadFailed(L10n.tr("error.cloud.repo_invalid_url"))
        }

        var deleteRequest = URLRequest(url: deleteURL)
        deleteRequest.httpMethod = "DELETE"
        deleteRequest.timeoutInterval = 30
        deleteRequest.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
        deleteRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        deleteRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        deleteRequest.setValue("Jiest-macOS", forHTTPHeaderField: "User-Agent")

        let deletePayload: [String: String] = [
            "message": "Delete \(record.filename) via Jiest",
            "sha": sha,
            "branch": branch
        ]
        deleteRequest.httpBody = try JSONSerialization.data(withJSONObject: deletePayload)

        let (deleteData, deleteResponse) = try await session.data(for: deleteRequest)
        guard let deleteHTTP = deleteResponse as? HTTPURLResponse else {
            throw JiestError.cloudUploadFailed(L10n.tr("error.cloud.repo_invalid_response"))
        }
        guard (200...299).contains(deleteHTTP.statusCode) || deleteHTTP.statusCode == 404 else {
            let body = String(data: deleteData, encoding: .utf8) ?? ""
            throw JiestError.cloudUploadFailed("Repository delete failed (HTTP \(deleteHTTP.statusCode)): \(body.prefix(200))")
        }
    }
}

/// Multi-provider cloud upload router supporting Amazon S3/MinIO, Cloudflare R2, Git Repo,
/// and Custom HTTP Webhooks, with progress reporting, cancellation, retry, and remote deletion.
public actor CloudUploadRouter {
    private let s3Service: any S3UploadServicing
    private let repoProvider: RepoContentsUploadProvider
    private let webhookProvider: CustomWebhookUploadProvider
    private var activeUploadTask: Task<(record: UploadRecord, formattedClipboardText: String), Error>?

    public init(
        s3Service: any S3UploadServicing,
        repoProvider: RepoContentsUploadProvider = RepoContentsUploadProvider(),
        webhookProvider: CustomWebhookUploadProvider = CustomWebhookUploadProvider()
    ) {
        self.s3Service = s3Service
        self.repoProvider = repoProvider
        self.webhookProvider = webhookProvider
    }

    // MARK: - GitHub Credential Storage

    public func setRepoCredential(_ credential: String) async {
        await repoProvider.setCredential(credential)
    }

    public func saveRepoCredential(_ credential: String) async throws {
        try await repoProvider.saveCredential(credential)
    }

    public func loadRepoCredential() async -> String? {
        await repoProvider.loadCredential()
    }

    public func hasRepoCredential() async -> Bool {
        guard let credential = await repoProvider.loadCredential() else {
            return false
        }
        return !credential.isEmpty
    }

    // MARK: - Webhook Keychain Credential Storage

    public func saveWebhookAuthorizationHeader(_ header: String) async throws {
        try await webhookProvider.saveAuthorizationHeader(header)
    }

    public func loadWebhookAuthorizationHeader() async -> String? {
        await webhookProvider.loadAuthorizationHeader()
    }

    public func hasWebhookAuthorizationHeader() async -> Bool {
        await webhookProvider.hasAuthorizationHeader()
    }

    public func migrateWebhookAuthorizationHeaderIfNeeded(in config: CustomWebhookUploadConfig) async -> CustomWebhookUploadConfig {
        await webhookProvider.migratePlaintextAuthorizationIfNeeded(from: config)
    }

    // MARK: - Upload, Cancellable Task & Remote Delete

    public func upload(
        data: Data,
        filename: String,
        contentType: String,
        config: CloudUploadConfig
    ) async throws -> (record: UploadRecord, formattedClipboardText: String) {
        try await upload(
            data: data,
            filename: filename,
            contentType: contentType,
            config: config,
            maxRetries: 2,
            progress: nil
        )
    }

    public func upload(
        data: Data,
        filename: String,
        contentType: String,
        config: CloudUploadConfig,
        maxRetries: Int = 2,
        progress: UploadProgressHandler? = nil
    ) async throws -> (record: UploadRecord, formattedClipboardText: String) {
        let record: UploadRecord
        switch config.activeProvider {
        case .s3Compatible:
            if let concreteS3 = s3Service as? S3UploadService {
                record = try await concreteS3.upload(
                    data: data,
                    filename: filename,
                    contentType: contentType,
                    config: config.s3Config,
                    maxRetries: maxRetries,
                    progress: progress
                )
            } else {
                progress?(0.0)
                record = try await s3Service.upload(
                    data: data,
                    filename: filename,
                    contentType: contentType,
                    config: config.s3Config
                )
                progress?(1.0)
            }

        case .cloudflareR2:
            var r2Config = config.s3Config
            if r2Config.region.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                r2Config.region = "auto"
            }
            if let concreteS3 = s3Service as? S3UploadService {
                record = try await concreteS3.upload(
                    data: data,
                    filename: filename,
                    contentType: contentType,
                    config: r2Config,
                    maxRetries: maxRetries,
                    progress: progress
                )
            } else {
                progress?(0.0)
                record = try await s3Service.upload(
                    data: data,
                    filename: filename,
                    contentType: contentType,
                    config: r2Config
                )
                progress?(1.0)
            }

        case .githubRepo:
            record = try await repoProvider.upload(
                data: data,
                filename: filename,
                config: config.githubConfig,
                maxRetries: maxRetries,
                progress: progress
            )
            await s3Service.recordUpload(record)

        case .customWebhook:
            record = try await webhookProvider.upload(
                data: data,
                filename: filename,
                contentType: contentType,
                config: config.webhookConfig,
                maxRetries: maxRetries,
                progress: progress
            )
            await s3Service.recordUpload(record)
        }

        let formatted = config.copyTemplate.format(
            url: record.publicURL,
            filename: record.filename,
            customTemplate: config.customCopyTemplate
        )
        return (record, formatted)
    }

    /// Launches a tracked cancellable upload `Task` (cancelling any previously active upload task).
    public func startUploadTask(
        data: Data,
        filename: String,
        contentType: String,
        config: CloudUploadConfig,
        maxRetries: Int = 2,
        progress: UploadProgressHandler? = nil
    ) -> Task<(record: UploadRecord, formattedClipboardText: String), Error> {
        activeUploadTask?.cancel()
        let task = Task {
            try await self.upload(
                data: data,
                filename: filename,
                contentType: contentType,
                config: config,
                maxRetries: maxRetries,
                progress: progress
            )
        }
        activeUploadTask = task
        return task
    }

    public func cancelActiveUpload() {
        activeUploadTask?.cancel()
        activeUploadTask = nil
    }

    /// Deletes the remote cloud file associated with `record` using the matching provider (S3/R2 or GitHub).
    public func deleteRemoteObject(for record: UploadRecord, config: CloudUploadConfig) async throws {
        let githubBucket = "\(config.githubConfig.owner.trimmingCharacters(in: .whitespacesAndNewlines))/\(config.githubConfig.repository.trimmingCharacters(in: .whitespacesAndNewlines))"
        let isGitHubRecord = record.bucket.contains("/") && (record.bucket == githubBucket || config.activeProvider == .githubRepo)

        if isGitHubRecord {
            try await repoProvider.deleteRemoteFile(for: record, config: config.githubConfig)
            return
        }

        if let concreteS3 = s3Service as? S3UploadService {
            var effectiveS3 = config.s3Config
            if effectiveS3.bucket.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !record.bucket.isEmpty {
                effectiveS3.bucket = record.bucket
            }
            if config.activeProvider == .cloudflareR2,
               effectiveS3.region.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                effectiveS3.region = "auto"
            }
            guard !effectiveS3.endpointURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !effectiveS3.bucket.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw JiestError.cloudUploadFailed(L10n.tr("error.cloud.remote_delete_unsupported"))
            }
            try await concreteS3.deleteRemoteObject(for: record, config: effectiveS3)
            return
        }

        throw JiestError.cloudUploadFailed(L10n.tr("error.cloud.remote_delete_unsupported"))
    }

    /// Deletes an upload record locally and optionally removes the remote cloud file first.
    public func deleteUpload(
        record: UploadRecord,
        deleteRemote: Bool,
        config: CloudUploadConfig
    ) async throws {
        if deleteRemote {
            try await deleteRemoteObject(for: record, config: config)
        }
        await s3Service.deleteUploadRecord(id: record.id)
    }
}
