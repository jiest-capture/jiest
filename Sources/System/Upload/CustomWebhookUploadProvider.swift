import Foundation

/// Uploads screenshots to any custom HTTP multipart/form-data webhook endpoint (M3-10),
/// storing its `Authorization` header securely in Keychain with automatic migration from legacy plaintext preferences.
public actor CustomWebhookUploadProvider {
    public static let defaultSecretAccount = "webhook-authorization-header"

    private struct RetryableHTTPFailure: Error {
        let statusCode: Int
        let message: String
    }

    private let session: URLSession
    private let secretStore: any SecretStoring
    private let secretAccount: String
    private let retryBaseDelayNanoseconds: UInt64
    private var storedAuthorizationHeader: String?

    public init(
        session: URLSession = .shared,
        secretStore: any SecretStoring = KeychainSecretStore(),
        secretAccount: String = CustomWebhookUploadProvider.defaultSecretAccount,
        retryBaseDelayNanoseconds: UInt64 = 500_000_000
    ) {
        self.session = session
        self.secretStore = secretStore
        self.secretAccount = secretAccount
        self.retryBaseDelayNanoseconds = retryBaseDelayNanoseconds
    }

    // MARK: - Keychain Authorization Storage

    public func saveAuthorizationHeader(_ header: String) async throws {
        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            self.storedAuthorizationHeader = nil
            try await secretStore.deleteSecret(account: secretAccount)
        } else {
            try await secretStore.saveSecret(trimmed, account: secretAccount)
            self.storedAuthorizationHeader = trimmed
        }
    }

    public func loadAuthorizationHeader() async -> String? {
        if let storedAuthorizationHeader, !storedAuthorizationHeader.isEmpty {
            return storedAuthorizationHeader
        }
        guard let loaded = try? await secretStore.loadSecret(account: secretAccount) else {
            return nil
        }
        let trimmed = loaded.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }
        storedAuthorizationHeader = trimmed
        return trimmed
    }

    public func hasAuthorizationHeader() async -> Bool {
        guard let header = await loadAuthorizationHeader() else {
            return false
        }
        return !header.isEmpty
    }

    /// Migrates a legacy plaintext `authorizationHeader` into Keychain and returns a sanitized config with empty plaintext.
    public func migratePlaintextAuthorizationIfNeeded(from config: CustomWebhookUploadConfig) async -> CustomWebhookUploadConfig {
        let legacy = config.authorizationHeader.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !legacy.isEmpty else {
            return config
        }
        do {
            try await saveAuthorizationHeader(legacy)
            var sanitized = config
            sanitized.authorizationHeader = ""
            return sanitized
        } catch {
            BSLog.system.error("Failed to migrate webhook authorization header to Keychain: \(error.localizedDescription, privacy: .public)")
            return config
        }
    }

    // MARK: - Upload

    public func upload(
        data: Data,
        filename: String,
        contentType: String,
        config: CustomWebhookUploadConfig,
        maxRetries: Int = 2,
        progress: UploadProgressHandler? = nil
    ) async throws -> UploadRecord {
        let trimmedURL = config.endpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmedURL), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else {
            throw JiestError.cloudUploadFailed(L10n.tr("error.cloud.webhook_invalid_url"))
        }

        // Automatically migrate legacy plaintext header to Keychain on first use.
        let resolvedAuthHeader: String?
        let legacyPlaintext = config.authorizationHeader.trimmingCharacters(in: .whitespacesAndNewlines)
        if !legacyPlaintext.isEmpty {
            try? await saveAuthorizationHeader(legacyPlaintext)
            resolvedAuthHeader = legacyPlaintext
        } else {
            resolvedAuthHeader = await loadAuthorizationHeader()
        }

        let boundary = "JiestBoundary-\(UUID().uuidString)"
        let fieldName = config.fileFieldName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "file"
            : config.fileFieldName

        var body = Data()
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"\(fieldName)\"; filename=\"\(filename)\"\r\n".utf8))
        body.append(Data("Content-Type: \(contentType)\r\n\r\n".utf8))
        body.append(data)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var request = URLRequest(url: url)
        request.httpMethod = config.httpMethod.isEmpty ? "POST" : config.httpMethod.uppercased()
        request.timeoutInterval = 60
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        if let resolvedAuthHeader, !resolvedAuthHeader.isEmpty {
            request.setValue(resolvedAuthHeader, forHTTPHeaderField: "Authorization")
        }

        let session = self.session
        let uploadBody = body
        let requestTemplate = request

        let responseData: Data
        do {
            responseData = try await UploadRetryPolicy.execute(
                maxRetries: maxRetries,
                baseDelayNanoseconds: retryBaseDelayNanoseconds,
                shouldRetry: { error in
                    if error is RetryableHTTPFailure { return true }
                    return UploadRetryPolicy.isRetryableError(error)
                }
            ) {
                progress?(0.0)
                let delegate = progress.map { UploadProgressTaskDelegate(onProgress: $0) }
                let (respData, response) = try await session.upload(for: requestTemplate, from: uploadBody, delegate: delegate)
                guard let http = response as? HTTPURLResponse else {
                    throw JiestError.cloudUploadFailed(L10n.tr("error.cloud.webhook_invalid_response"))
                }
                guard (200...299).contains(http.statusCode) else {
                    let preview = String(data: respData, encoding: .utf8) ?? ""
                    let msg = "Webhook upload failed (HTTP \(http.statusCode)): \(preview.prefix(200))"
                    if UploadRetryPolicy.isRetryableHTTPStatus(http.statusCode) {
                        throw RetryableHTTPFailure(statusCode: http.statusCode, message: msg)
                    }
                    throw JiestError.cloudUploadFailed(msg)
                }
                progress?(1.0)
                return respData
            }
        } catch let retryable as RetryableHTTPFailure {
            throw JiestError.cloudUploadFailed(retryable.message)
        }

        let extractedURLString = Self.extractURLString(
            from: responseData,
            jsonPath: config.responseURLJSONPath
        )
        guard let urlStr = extractedURLString, let publicURL = URL(string: urlStr) else {
            throw JiestError.cloudUploadFailed(
                L10n.tr("error.cloud.webhook_missing_url", config.responseURLJSONPath)
            )
        }

        return UploadRecord(
            filename: filename,
            publicURL: publicURL,
            uploadedAt: Date(),
            byteCount: data.count,
            bucket: url.host ?? "webhook",
            objectKey: filename
        )
    }

    /// Walks a dot-separated JSON key path (e.g. `data.url`) or falls back to plain-text URL response.
    public static func extractURLString(from data: Data, jsonPath: String) -> String? {
        if let json = try? JSONSerialization.jsonObject(with: data) {
            let segments = jsonPath
                .split(separator: ".")
                .map { String($0).trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }

            var cursor: Any = json
            var resolved = !segments.isEmpty
            for seg in segments {
                if let dict = cursor as? [String: Any], let next = dict[seg] {
                    cursor = next
                } else if let arr = cursor as? [Any], let idx = Int(seg), arr.indices.contains(idx) {
                    cursor = arr[idx]
                } else {
                    resolved = false
                    break
                }
            }
            if resolved, let str = cursor as? String, !str.isEmpty {
                return str
            }
        }

        if let raw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           raw.hasPrefix("http://") || raw.hasPrefix("https://") {
            return raw
        }
        return nil
    }
}
