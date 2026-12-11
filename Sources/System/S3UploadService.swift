import Foundation

/// Abstraction over HTTP network requests so unit tests can inspect signed requests
/// and simulate S3 responses without making live network calls.
public protocol S3HTTPTransport: Sendable {
    func send(_ request: URLRequest, body: Data?) async throws -> (data: Data, response: HTTPURLResponse)
}

/// Production `URLSession` HTTP transport for S3 uploads.
public struct URLSessionS3Transport: S3HTTPTransport {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func send(_ request: URLRequest, body: Data?) async throws -> (data: Data, response: HTTPURLResponse) {
        let (data, response): (Data, URLResponse)
        if let body, !body.isEmpty {
            (data, response) = try await session.upload(for: request, from: body)
        } else {
            (data, response) = try await session.data(for: request)
        }
        guard let httpResponse = response as? HTTPURLResponse else {
            throw S3UploadError.invalidResponse
        }
        return (data, httpResponse)
    }
}

/// Production S3-compatible upload service using AWS Signature Version 4 (`AWS4-HMAC-SHA256`),
/// macOS Keychain secret storage, and persistent `uploads.json` log in Application Support (SPEC §11.5).
public actor S3UploadService: S3UploadServicing {
    public static let defaultSecretAccount = "s3-secret-access-key"

    private let secretStore: any SecretStoring
    private let transport: any S3HTTPTransport
    private let signer: AWSSigV4Signer
    private let urlBuilder: S3URLBuilder
    private let storageURL: URL
    private let secretAccount: String
    private let now: @Sendable () -> Date

    private var cachedRecords: [UploadRecord]?

    public init(
        secretStore: any SecretStoring = KeychainSecretStore(),
        transport: any S3HTTPTransport = URLSessionS3Transport(),
        signer: AWSSigV4Signer = AWSSigV4Signer(),
        urlBuilder: S3URLBuilder = S3URLBuilder(),
        storageURL: URL? = nil,
        secretAccount: String = S3UploadService.defaultSecretAccount,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.secretStore = secretStore
        self.transport = transport
        self.signer = signer
        self.urlBuilder = urlBuilder
        self.storageURL = storageURL ?? Self.defaultUploadsLogURL()
        self.secretAccount = secretAccount
        self.now = now
    }

    public static func defaultUploadsLogURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("Jiest", isDirectory: true)
            .appendingPathComponent("uploads.json", isDirectory: false)
    }

    // MARK: - Upload & Connection Test

    public func upload(
        data: Data,
        filename: String,
        contentType: String,
        config: S3UploadConfig
    ) async throws -> UploadRecord {
        let credentials = try await resolveCredentials(for: config, requireEnabled: true)
        let objectKey = urlBuilder.buildObjectKey(prefix: config.keyPrefix, filename: filename)
        let uploadURL = try urlBuilder.buildUploadURL(config: config, objectKey: objectKey)
        let publicURL = try urlBuilder.buildPublicURL(config: config, objectKey: objectKey)

        var request = URLRequest(url: uploadURL)
        request.httpMethod = "PUT"
        request.timeoutInterval = 60
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.setValue(String(data.count), forHTTPHeaderField: "Content-Length")

        let (signed, _) = signer.signedRequest(
            request,
            payload: data,
            credentials: credentials,
            date: now()
        )

        let (responseData, httpResponse) = try await transport.send(signed, body: data)
        guard (200...299).contains(httpResponse.statusCode) else {
            let errorSnippet = Self.extractErrorSnippet(from: responseData)
            BSLog.system.error("S3 upload failed (HTTP \(httpResponse.statusCode)): \(errorSnippet, privacy: .public)")
            throw S3UploadError.httpError(statusCode: httpResponse.statusCode, message: errorSnippet)
        }

        let record = UploadRecord(
            id: UUID(),
            filename: filename,
            publicURL: publicURL,
            uploadedAt: now(),
            byteCount: data.count,
            bucket: config.bucket.trimmingCharacters(in: .whitespacesAndNewlines),
            objectKey: objectKey
        )

        var records = loadRecordsIfNeeded()
        records.insert(record, at: 0)
        cachedRecords = records
        persistRecords(records)

        BSLog.system.info("Uploaded \(filename, privacy: .public) (\(data.count) bytes) to S3 bucket \(record.bucket, privacy: .public)")
        return record
    }

    public func testConnection(config: S3UploadConfig) async throws {
        let credentials = try await resolveCredentials(for: config, requireEnabled: false)
        let bucketURL = try urlBuilder.buildBucketURL(config: config)

        var request = URLRequest(url: bucketURL)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 20

        let (signed, _) = signer.signedRequest(
            request,
            payload: Data(),
            credentials: credentials,
            date: now()
        )

        let (responseData, httpResponse) = try await transport.send(signed, body: nil)
        guard (200...299).contains(httpResponse.statusCode) else {
            let errorSnippet = Self.extractErrorSnippet(from: responseData)
            throw S3UploadError.httpError(statusCode: httpResponse.statusCode, message: errorSnippet)
        }
    }

    // MARK: - Keychain Secret Storage

    public func saveSecretAccessKey(_ secret: String) async throws {
        try await secretStore.saveSecret(secret, account: secretAccount)
    }

    public func loadSecretAccessKey() async throws -> String? {
        try await secretStore.loadSecret(account: secretAccount)
    }

    // MARK: - Upload History Persistence

    public func listUploadRecords() async -> [UploadRecord] {
        loadRecordsIfNeeded()
    }

    public func deleteUploadRecord(id: UUID) async {
        var records = loadRecordsIfNeeded()
        let beforeCount = records.count
        records.removeAll { $0.id == id }
        if records.count != beforeCount {
            cachedRecords = records
            persistRecords(records)
        }
    }

    public func clearUploadRecords() async {
        cachedRecords = []
        persistRecords([])
    }

    // MARK: - Private Helpers

    private func resolveCredentials(for config: S3UploadConfig, requireEnabled: Bool) async throws -> AWSSigV4Credentials {
        if requireEnabled && !config.isEnabled {
            throw S3UploadError.notConfigured(L10n.tr("error.s3.field_enabled"))
        }
        let endpoint = config.endpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !endpoint.isEmpty else {
            throw S3UploadError.notConfigured(L10n.tr("error.s3.field_endpoint"))
        }
        let bucket = config.bucket.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bucket.isEmpty else {
            throw S3UploadError.notConfigured(L10n.tr("error.s3.field_bucket"))
        }
        let accessKey = config.accessKeyID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !accessKey.isEmpty else {
            throw S3UploadError.notConfigured(L10n.tr("error.s3.field_access_key"))
        }
        guard let secret = try await secretStore.loadSecret(account: secretAccount), !secret.isEmpty else {
            throw S3UploadError.missingSecretAccessKey
        }
        let region = config.region.trimmingCharacters(in: .whitespacesAndNewlines)
        return AWSSigV4Credentials(
            accessKeyID: accessKey,
            secretAccessKey: secret,
            region: region.isEmpty ? "us-east-1" : region,
            service: "s3"
        )
    }

    private func loadRecordsIfNeeded() -> [UploadRecord] {
        if let cachedRecords {
            return cachedRecords
        }
        let loaded = readRecordsFromDisk()
        cachedRecords = loaded
        return loaded
    }

    private func readRecordsFromDisk() -> [UploadRecord] {
        guard FileManager.default.fileExists(atPath: storageURL.path) else {
            return []
        }
        do {
            let data = try Data(contentsOf: storageURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode([UploadRecord].self, from: data)
        } catch {
            BSLog.system.error("Failed to load S3 upload log from \(self.storageURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return []
        }
    }

    private func persistRecords(_ records: [UploadRecord]) {
        do {
            let parent = storageURL.deletingLastPathComponent()
            if !FileManager.default.fileExists(atPath: parent.path) {
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(records)
            try data.write(to: storageURL, options: .atomic)
        } catch {
            BSLog.system.error("Failed to persist S3 upload log: \(error.localizedDescription, privacy: .public)")
        }
    }

    private static func extractErrorSnippet(from data: Data) -> String {
        guard !data.isEmpty, let raw = String(data: data, encoding: .utf8) else {
            return ""
        }
        // Pull <Message>...</Message> from S3 XML error payloads when present.
        if let start = raw.range(of: "<Message>"),
           let end = raw.range(of: "</Message>", range: start.upperBound..<raw.endIndex) {
            return String(raw[start.upperBound..<end.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return String(raw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
    }
}
