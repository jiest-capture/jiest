import CryptoKit
import Foundation

/// Credentials & scope parameters for AWS Signature Version 4 (`AWS4-HMAC-SHA256`).
public struct AWSSigV4Credentials: Sendable, Equatable {
    public let accessKeyID: String
    public let secretAccessKey: String
    public let region: String
    public let service: String

    public init(
        accessKeyID: String,
        secretAccessKey: String,
        region: String,
        service: String = "s3"
    ) {
        self.accessKeyID = accessKeyID
        self.secretAccessKey = secretAccessKey
        self.region = region.isEmpty ? "us-east-1" : region
        self.service = service
    }
}

/// Full intermediate and final artifacts of an AWS Signature Version 4 calculation
/// (exposed for deterministic verification against official AWS SigV4 test vectors).
public struct AWSSigV4SignatureArtifacts: Sendable, Equatable {
    public let amzDate: String
    public let dateStamp: String
    public let payloadSHA256: String
    public let canonicalURI: String
    public let canonicalQueryString: String
    public let canonicalHeaders: String
    public let signedHeaders: String
    public let canonicalRequest: String
    public let credentialScope: String
    public let stringToSign: String
    public let signature: String
    public let authorizationHeader: String
    public let hostHeader: String
}

/// Pure `CryptoKit` AWS Signature Version 4 (`AWS4-HMAC-SHA256`) request signer.
public struct AWSSigV4Signer: Sendable {
    public static let algorithm = "AWS4-HMAC-SHA256"
    public static let emptyPayloadSHA256 = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

    public init() {}

    /// Computes canonical request, string-to-sign, HMAC-SHA256 signing key, and `Authorization` header.
    public func computeSignature(
        method: String,
        url: URL,
        headers: [String: String] = [:],
        payload: Data = Data(),
        credentials: AWSSigV4Credentials,
        date: Date = Date()
    ) -> AWSSigV4SignatureArtifacts {
        let (amzDate, dateStamp) = Self.formatDates(date)
        let payloadHash = Self.sha256Hex(payload)
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)

        let hostHeader = Self.canonicalHostHeader(from: components, fallbackHost: url.host ?? "")
        let rawPath = components?.path ?? ""
        let canonicalURI = rawPath.isEmpty ? "/" : Self.awsURIEncode(rawPath, encodeSlash: false)
        let canonicalQueryString = Self.canonicalQueryString(from: components)

        // Normalize and merge required AWS headers with caller-provided headers.
        var normalizedHeaders: [String: [String]] = [:]
        for (key, value) in headers {
            let lower = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !lower.isEmpty, lower != "authorization" else { continue }
            normalizedHeaders[lower, default: []].append(Self.normalizeHeaderValue(value))
        }
        if normalizedHeaders["host"] == nil {
            normalizedHeaders["host"] = [hostHeader]
        }
        if normalizedHeaders["x-amz-content-sha256"] == nil {
            normalizedHeaders["x-amz-content-sha256"] = [payloadHash]
        }
        if normalizedHeaders["x-amz-date"] == nil {
            normalizedHeaders["x-amz-date"] = [amzDate]
        }

        let sortedHeaderKeys = normalizedHeaders.keys.sorted()
        let canonicalHeaders = sortedHeaderKeys.map { key -> String in
            let combined = (normalizedHeaders[key] ?? []).joined(separator: ",")
            return "\(key):\(combined)\n"
        }.joined()
        let signedHeaders = sortedHeaderKeys.joined(separator: ";")

        let canonicalRequest = [
            method.uppercased(),
            canonicalURI,
            canonicalQueryString,
            canonicalHeaders,
            signedHeaders,
            payloadHash
        ].joined(separator: "\n")

        let canonicalRequestHash = Self.sha256Hex(Data(canonicalRequest.utf8))
        let credentialScope = "\(dateStamp)/\(credentials.region)/\(credentials.service)/aws4_request"
        let stringToSign = [
            Self.algorithm,
            amzDate,
            credentialScope,
            canonicalRequestHash
        ].joined(separator: "\n")

        let signingKey = Self.deriveSigningKey(
            secretAccessKey: credentials.secretAccessKey,
            dateStamp: dateStamp,
            region: credentials.region,
            service: credentials.service
        )
        let signatureMAC = HMAC<SHA256>.authenticationCode(
            for: Data(stringToSign.utf8),
            using: signingKey
        )
        let signature = Self.hexString(signatureMAC)
        let authorizationHeader =
            "\(Self.algorithm) Credential=\(credentials.accessKeyID)/\(credentialScope), " +
            "SignedHeaders=\(signedHeaders), " +
            "Signature=\(signature)"

        return AWSSigV4SignatureArtifacts(
            amzDate: amzDate,
            dateStamp: dateStamp,
            payloadSHA256: payloadHash,
            canonicalURI: canonicalURI,
            canonicalQueryString: canonicalQueryString,
            canonicalHeaders: canonicalHeaders,
            signedHeaders: signedHeaders,
            canonicalRequest: canonicalRequest,
            credentialScope: credentialScope,
            stringToSign: stringToSign,
            signature: signature,
            authorizationHeader: authorizationHeader,
            hostHeader: hostHeader
        )
    }

    /// Signs a `URLRequest` in place, attaching `Host`, `x-amz-date`, `x-amz-content-sha256`, and `Authorization`.
    public func signedRequest(
        _ request: URLRequest,
        payload: Data = Data(),
        credentials: AWSSigV4Credentials,
        date: Date = Date()
    ) -> (request: URLRequest, artifacts: AWSSigV4SignatureArtifacts) {
        var mutable = request
        let method = (mutable.httpMethod ?? "GET").uppercased()
        mutable.httpMethod = method

        guard let url = mutable.url else {
            let fallbackURL = URL(string: "https://localhost/")!
            let artifacts = computeSignature(
                method: method,
                url: fallbackURL,
                headers: mutable.allHTTPHeaderFields ?? [:],
                payload: payload,
                credentials: credentials,
                date: date
            )
            return (mutable, artifacts)
        }

        let existingHeaders = mutable.allHTTPHeaderFields ?? [:]
        let artifacts = computeSignature(
            method: method,
            url: url,
            headers: existingHeaders,
            payload: payload,
            credentials: credentials,
            date: date
        )

        mutable.setValue(artifacts.hostHeader, forHTTPHeaderField: "Host")
        mutable.setValue(artifacts.amzDate, forHTTPHeaderField: "x-amz-date")
        mutable.setValue(artifacts.payloadSHA256, forHTTPHeaderField: "x-amz-content-sha256")
        mutable.setValue(artifacts.authorizationHeader, forHTTPHeaderField: "Authorization")

        return (mutable, artifacts)
    }

    // MARK: - Static Helpers

    /// AWS RFC 3986 percent-encoding (uppercase hex; unreserved: `A-Z a-z 0-9 - _ . ~`).
    public static func awsURIEncode(_ string: String, encodeSlash: Bool = true) -> String {
        var output = ""
        output.reserveCapacity(string.utf8.count)
        for byte in string.utf8 {
            let isUnreserved = (byte >= 0x41 && byte <= 0x5A) // A-Z
                || (byte >= 0x61 && byte <= 0x7A)             // a-z
                || (byte >= 0x30 && byte <= 0x39)             // 0-9
                || byte == 0x2D                               // -
                || byte == 0x5F                               // _
                || byte == 0x2E                               // .
                || byte == 0x7E                               // ~
                || (!encodeSlash && byte == 0x2F)             // /
            if isUnreserved {
                output.append(Character(UnicodeScalar(byte)))
            } else {
                output.append(String(format: "%%%02X", byte))
            }
        }
        return output
    }

    public static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return hexString(digest)
    }

    public static func deriveSigningKey(
        secretAccessKey: String,
        dateStamp: String,
        region: String,
        service: String
    ) -> SymmetricKey {
        let kSecret = SymmetricKey(data: Data(("AWS4" + secretAccessKey).utf8))
        let kDate = Data(HMAC<SHA256>.authenticationCode(for: Data(dateStamp.utf8), using: kSecret))
        let kRegion = Data(HMAC<SHA256>.authenticationCode(for: Data(region.utf8), using: SymmetricKey(data: kDate)))
        let kService = Data(HMAC<SHA256>.authenticationCode(for: Data(service.utf8), using: SymmetricKey(data: kRegion)))
        let kSigning = Data(HMAC<SHA256>.authenticationCode(for: Data("aws4_request".utf8), using: SymmetricKey(data: kService)))
        return SymmetricKey(data: kSigning)
    }

    public static func hexString<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        var result = ""
        for byte in bytes {
            result.append(String(format: "%02x", byte))
        }
        return result
    }

    private static func formatDates(_ date: Date) -> (amzDate: String, dateStamp: String) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let comps = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = comps.year ?? 1970
        let month = comps.month ?? 1
        let day = comps.day ?? 1
        let hour = comps.hour ?? 0
        let minute = comps.minute ?? 0
        let second = comps.second ?? 0

        let dateStamp = String(format: "%04d%02d%02d", year, month, day)
        let amzDate = String(format: "%04d%02d%02dT%02d%02d%02dZ", year, month, day, hour, minute, second)
        return (amzDate, dateStamp)
    }

    private static func canonicalHostHeader(from components: URLComponents?, fallbackHost: String) -> String {
        let host = (components?.host ?? fallbackHost).lowercased()
        let scheme = (components?.scheme ?? "https").lowercased()
        if let port = components?.port {
            let isDefaultPort = (scheme == "https" && port == 443) || (scheme == "http" && port == 80)
            if !isDefaultPort {
                return "\(host):\(port)"
            }
        }
        return host
    }

    private static func canonicalQueryString(from components: URLComponents?) -> String {
        guard let items = components?.queryItems, !items.isEmpty else {
            return ""
        }
        let encodedPairs: [(String, String)] = items.map { item in
            (
                awsURIEncode(item.name, encodeSlash: true),
                awsURIEncode(item.value ?? "", encodeSlash: true)
            )
        }
        let sorted = encodedPairs.sorted { lhs, rhs in
            if lhs.0 != rhs.0 { return lhs.0 < rhs.0 }
            return lhs.1 < rhs.1
        }
        return sorted.map { "\($0.0)=\($0.1)" }.joined(separator: "&")
    }

    private static func normalizeHeaderValue(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var result = ""
        result.reserveCapacity(trimmed.count)
        var previousWasSpace = false
        for ch in trimmed {
            if ch == " " || ch == "\t" {
                if !previousWasSpace {
                    result.append(" ")
                    previousWasSpace = true
                }
            } else {
                result.append(ch)
                previousWasSpace = false
            }
        }
        return result
    }
}

/// Builds S3-compatible upload, bucket-check, and public download URLs across
/// AWS S3 (path-style & virtual-hosted), Cloudflare R2, MinIO, DigitalOcean Spaces, and Backblaze B2.
public struct S3URLBuilder: Sendable {
    public init() {}

    public func normalizeEndpointURL(_ raw: String) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw S3UploadError.notConfigured(L10n.tr("error.s3.field_endpoint"))
        }
        let withScheme: String
        if trimmed.contains("://") {
            withScheme = trimmed
        } else {
            withScheme = "https://\(trimmed)"
        }
        guard let url = URL(string: withScheme),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = url.host,
              !host.isEmpty else {
            throw S3UploadError.invalidEndpointURL(raw)
        }
        return url
    }

    public func buildObjectKey(prefix: String, filename: String) -> String {
        let prefixSegments = prefix
            .split(separator: "/")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let fileSegments = filename
            .split(separator: "/")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return (prefixSegments + fileSegments).joined(separator: "/")
    }

    public func buildUploadURL(config: S3UploadConfig, objectKey: String) throws -> URL {
        let bucket = config.bucket.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "/")))
        guard !bucket.isEmpty else {
            throw S3UploadError.notConfigured(L10n.tr("error.s3.field_bucket"))
        }
        let endpoint = try normalizeEndpointURL(config.endpointURL)
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            throw S3UploadError.invalidEndpointURL(config.endpointURL)
        }

        let baseSegments = components.path
            .split(separator: "/")
            .map(String.init)
            .filter { !$0.isEmpty }

        let host = (components.host ?? "").lowercased()
        let isVirtualHosted = host.hasPrefix("\(bucket.lowercased()).")

        let keySegments = objectKey
            .split(separator: "/")
            .map(String.init)
            .filter { !$0.isEmpty }

        var allSegments = baseSegments
        if !isVirtualHosted {
            allSegments.append(bucket)
        }
        allSegments.append(contentsOf: keySegments)

        let encodedPath = "/" + allSegments.map { AWSSigV4Signer.awsURIEncode($0, encodeSlash: true) }.joined(separator: "/")
        components.percentEncodedPath = encodedPath
        components.query = nil
        components.fragment = nil

        guard let url = components.url else {
            throw S3UploadError.invalidEndpointURL(config.endpointURL)
        }
        return url
    }

    public func buildBucketURL(config: S3UploadConfig) throws -> URL {
        let bucket = config.bucket.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "/")))
        guard !bucket.isEmpty else {
            throw S3UploadError.notConfigured(L10n.tr("error.s3.field_bucket"))
        }
        let endpoint = try normalizeEndpointURL(config.endpointURL)
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            throw S3UploadError.invalidEndpointURL(config.endpointURL)
        }

        let baseSegments = components.path
            .split(separator: "/")
            .map(String.init)
            .filter { !$0.isEmpty }
        let host = (components.host ?? "").lowercased()
        let isVirtualHosted = host.hasPrefix("\(bucket.lowercased()).")

        var allSegments = baseSegments
        if !isVirtualHosted {
            allSegments.append(bucket)
        }

        components.percentEncodedPath = allSegments.isEmpty
            ? "/"
            : "/" + allSegments.map { AWSSigV4Signer.awsURIEncode($0, encodeSlash: true) }.joined(separator: "/")
        components.query = nil
        components.fragment = nil

        guard let url = components.url else {
            throw S3UploadError.invalidEndpointURL(config.endpointURL)
        }
        return url
    }

    public func buildPublicURL(config: S3UploadConfig, objectKey: String) throws -> URL {
        let customBase = config.customPublicBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !customBase.isEmpty else {
            return try buildUploadURL(config: config, objectKey: objectKey)
        }

        let baseURL = try normalizeEndpointURL(customBase)
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw S3UploadError.invalidEndpointURL(customBase)
        }

        let baseSegments = components.path
            .split(separator: "/")
            .map(String.init)
            .filter { !$0.isEmpty }
        let keySegments = objectKey
            .split(separator: "/")
            .map(String.init)
            .filter { !$0.isEmpty }

        let allSegments = baseSegments + keySegments
        components.percentEncodedPath = "/" + allSegments.map { AWSSigV4Signer.awsURIEncode($0, encodeSlash: true) }.joined(separator: "/")
        components.query = nil
        components.fragment = nil

        guard let url = components.url else {
            throw S3UploadError.invalidEndpointURL(customBase)
        }
        return url
    }
}
