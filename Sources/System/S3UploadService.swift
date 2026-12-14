import Foundation

/// Progress callback reporting normalized upload completion in `0.0...1.0`.
public typealias UploadProgressHandler = @Sendable (_ fractionCompleted: Double) -> Void

/// Task delegate forwarding real-time `URLSession` upload byte progress to a `@Sendable` closure.
final class UploadProgressTaskDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let onProgress: UploadProgressHandler

    init(onProgress: @escaping UploadProgressHandler) {
        self.onProgress = onProgress
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        let expected = max(totalBytesExpectedToSend, 1)
        let fraction = min(max(Double(totalBytesSent) / Double(expected), 0.0), 1.0)
        onProgress(fraction)
    }
}

/// Shared exponential backoff retry policy for transient network / 5xx upload errors.
enum UploadRetryPolicy {
    static func execute<T: Sendable>(
        maxRetries: Int,
        baseDelayNanoseconds: UInt64 = 500_000_000,
        shouldRetry: @Sendable (Error) -> Bool,
        operation: @Sendable () async throws -> T
    ) async throws -> T {
        let clampedRetries = max(0, maxRetries)
        var attempt = 0
        while true {
            try Task.checkCancellation()
            do {
                return try await operation()
            } catch {
                if error is CancellationError {
                    throw error
                }
                guard attempt < clampedRetries, shouldRetry(error) else {
                    throw error
                }
                let shift = UInt64(min(attempt, 6))
                let delay = baseDelayNanoseconds * (UInt64(1) << shift)
                attempt += 1
                try await Task.sleep(nanoseconds: delay)
            }
        }
    }

    static func isRetryableHTTPStatus(_ statusCode: Int) -> Bool {
        statusCode == 408 || statusCode == 429 || (500...599).contains(statusCode)
    }

    static func isRetryableError(_ error: Error) -> Bool {
        if let s3Error = error as? S3UploadError {
            if case let .httpError(statusCode, _) = s3Error {
                return isRetryableHTTPStatus(statusCode)
            }
            return false
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut,
                 .networkConnectionLost,
                 .notConnectedToInternet,
                 .cannotConnectToHost,
                 .cannotFindHost,
                 .dnsLookupFailed,
                 .internationalRoamingOff,
                 .dataNotAllowed,
                 .cannotLoadFromNetwork:
                return true
            default:
                return false
            }
        }
        return false
    }
}

/// Abstraction over HTTP network requests so unit tests can inspect signed requests
/// and simulate S3 responses without making live network calls.
public protocol S3HTTPTransport: Sendable {
    func send(_ request: URLRequest, body: Data?) async throws -> (data: Data, response: HTTPURLResponse)
}

public extension S3HTTPTransport {
    func send(
        _ request: URLRequest,
        body: Data?,
        progress: UploadProgressHandler?
    ) async throws -> (data: Data, response: HTTPURLResponse) {
        if let urlSessionTransport = self as? URLSessionS3Transport {
            return try await urlSessionTransport.sendWithProgress(request, body: body, progress: progress)
        }
        progress?(0.0)
        let result = try await send(request, body: body)
        progress?(1.0)
        return result
    }
}

/// Production `URLSession` HTTP transport for S3 uploads.
public struct URLSessionS3Transport: S3HTTPTransport {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func send(_ request: URLRequest, body: Data?) async throws -> (data: Data, response: HTTPURLResponse) {
        try await sendWithProgress(request, body: body, progress: nil)
    }

    public func sendWithProgress(
        _ request: URLRequest,
        body: Data?,
        progress: UploadProgressHandler?
    ) async throws -> (data: Data, response: HTTPURLResponse) {
        let (data, response): (Data, URLResponse)
        let delegate = progress.map { UploadProgressTaskDelegate(onProgress: $0) }
        if let body, !body.isEmpty {
            (data, response) = try await session.upload(for: request, from: body, delegate: delegate)
        } else {
            (data, response) = try await session.data(for: request, delegate: delegate)
        }
        guard let httpResponse = response as? HTTPURLResponse else {
            throw S3UploadError.invalidResponse
        }
        progress?(1.0)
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
    private let retryBaseDelayNanoseconds: UInt64

    private var cachedRecords: [UploadRecord]?

    public init(
        secretStore: any SecretStoring = KeychainSecretStore(),
        transport: any S3HTTPTransport = URLSessionS3Transport(),
        signer: AWSSigV4Signer = AWSSigV4Signer(),
        urlBuilder: S3URLBuilder = S3URLBuilder(),
        storageURL: URL? = nil,
        secretAccount: String = S3UploadService.defaultSecretAccount,
        now: @escaping @Sendable () -> Date = { Date() },
        retryBaseDelayNanoseconds: UInt64 = 500_000_000
    ) {
        self.secretStore = secretStore
        self.transport = transport
        self.signer = signer
        self.urlBuilder = urlBuilder
        self.storageURL = storageURL ?? Self.defaultUploadsLogURL()
        self.secretAccount = secretAccount
        self.now = now
        self.retryBaseDelayNanoseconds = retryBaseDelayNanoseconds
    }

    public static func defaultUploadsLogURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("Jiest", isDirectory: true)
            .appendingPathComponent("uploads.json", isDirectory: false)
    }

    // MARK: - Upload, Remote Delete & Connection Test

    public func upload(
        data: Data,
        filename: String,
        contentType: String,
        config: S3UploadConfig
    ) async throws -> UploadRecord {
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
        config: S3UploadConfig,
        maxRetries: Int = 2,
        progress: UploadProgressHandler? = nil
    ) async throws -> UploadRecord {
        let credentials = try await resolveCredentials(for: config, requireEnabled: true)
        let objectKey = urlBuilder.buildObjectKey(prefix: config.keyPrefix, filename: filename)
        let uploadURL = try urlBuilder.buildUploadURL(config: config, objectKey: objectKey)
        let publicURL = try urlBuilder.buildPublicURL(config: config, objectKey: objectKey)

        var baseRequest = URLRequest(url: uploadURL)
        baseRequest.httpMethod = "PUT"
        baseRequest.timeoutInterval = 60
        baseRequest.setValue(contentType, forHTTPHeaderField: "Content-Type")
        baseRequest.setValue(String(data.count), forHTTPHeaderField: "Content-Length")

        let signer = self.signer
        let transport = self.transport
        let now = self.now
        let requestTemplate = baseRequest

        try await UploadRetryPolicy.execute(
            maxRetries: maxRetries,
            baseDelayNanoseconds: retryBaseDelayNanoseconds,
            shouldRetry: UploadRetryPolicy.isRetryableError
        ) {
            progress?(0.0)
            let (signed, _) = signer.signedRequest(
                requestTemplate,
                payload: data,
                credentials: credentials,
                date: now()
            )
            let (responseData, httpResponse) = try await transport.send(signed, body: data, progress: progress)
            guard (200...299).contains(httpResponse.statusCode) else {
                let errorSnippet = Self.extractErrorSnippet(from: responseData)
                BSLog.system.error("S3 upload failed (HTTP \(httpResponse.statusCode)): \(errorSnippet, privacy: .public)")
                throw S3UploadError.httpError(statusCode: httpResponse.statusCode, message: errorSnippet)
            }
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

    /// Permanently deletes an uploaded object from the S3-compatible bucket using SigV4 `DELETE`.
    public func deleteRemoteObject(for record: UploadRecord, config: S3UploadConfig) async throws {
        let credentials = try await resolveCredentials(for: config, requireEnabled: false)
        let deleteURL = try urlBuilder.buildUploadURL(config: config, objectKey: record.objectKey)

        var request = URLRequest(url: deleteURL)
        request.httpMethod = "DELETE"
        request.timeoutInterval = 30

        let (signed, _) = signer.signedRequest(
            request,
            payload: Data(),
            credentials: credentials,
            date: now()
        )

        let (responseData, httpResponse) = try await transport.send(signed, body: nil)
        guard (200...299).contains(httpResponse.statusCode) || httpResponse.statusCode == 404 else {
            let errorSnippet = Self.extractErrorSnippet(from: responseData)
            BSLog.system.error("S3 delete failed (HTTP \(httpResponse.statusCode)): \(errorSnippet, privacy: .public)")
            throw S3UploadError.httpError(statusCode: httpResponse.statusCode, message: errorSnippet)
        }
        BSLog.system.info("Deleted remote S3 object \(record.objectKey, privacy: .public) from bucket \(record.bucket, privacy: .public)")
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

    public func deleteUploadRecord(id: UUID, deleteRemote: Bool, config: S3UploadConfig?) async throws {
        let records = loadRecordsIfNeeded()
        if deleteRemote, let record = records.first(where: { $0.id == id }) {
            guard let config else {
                throw S3UploadError.notConfigured(L10n.tr("error.s3.field_endpoint"))
            }
            try await deleteRemoteObject(for: record, config: config)
        }
        await deleteUploadRecord(id: id)
    }

    public func recordUpload(_ record: UploadRecord) async {
        var records = loadRecordsIfNeeded()
        guard !records.contains(where: { $0.id == record.id }) else {
            return
        }
        records.insert(record, at: 0)
        cachedRecords = records
        persistRecords(records)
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
        if let start = raw.range(of: "<Message>"),
           let end = raw.range(of: "</Message>", range: start.upperBound..<raw.endIndex) {
            return String(raw[start.upperBound..<end.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return String(raw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
    }
}
