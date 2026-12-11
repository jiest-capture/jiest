import Foundation
import XCTest
@testable import Jiest

private actor MockS3HTTPTransport: S3HTTPTransport {
    struct CapturedRequest: Sendable {
        let request: URLRequest
        let body: Data?
    }

    var capturedRequests: [CapturedRequest] = []
    var nextStatusCode: Int = 200
    var nextResponseBody: Data = Data()

    func setResponse(statusCode: Int, body: Data = Data()) {
        nextStatusCode = statusCode
        nextResponseBody = body
    }

    func send(_ request: URLRequest, body: Data?) async throws -> (data: Data, response: HTTPURLResponse) {
        capturedRequests.append(CapturedRequest(request: request, body: body))
        let url = request.url ?? URL(string: "https://example.com/")!
        let response = HTTPURLResponse(
            url: url,
            statusCode: nextStatusCode,
            httpVersion: "HTTP/1.1",
            headerFields: ["ETag": "\"mock-etag\""]
        )!
        return (nextResponseBody, response)
    }
}

final class AWSSigV4AndS3UploadTests: XCTestCase {
    private static func utcDate(_ iso: String) throws -> Date {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return try XCTUnwrap(formatter.date(from: iso))
    }

    // MARK: - Official AWS S3 SigV4 Test Vectors

    func testAWSSigV4OfficialS3GetObjectVector() throws {
        let signer = AWSSigV4Signer()
        let credentials = AWSSigV4Credentials(
            accessKeyID: "AKIAIOSFODNN7EXAMPLE",
            secretAccessKey: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
            region: "us-east-1",
            service: "s3"
        )
        let date = try Self.utcDate("2013-05-24T00:00:00Z")
        let url = try XCTUnwrap(URL(string: "https://examplebucket.s3.amazonaws.com/test.txt"))

        let artifacts = signer.computeSignature(
            method: "GET",
            url: url,
            headers: ["Range": "bytes=0-9"],
            payload: Data(),
            credentials: credentials,
            date: date
        )

        XCTAssertEqual(artifacts.amzDate, "20130524T000000Z")
        XCTAssertEqual(artifacts.dateStamp, "20130524")
        XCTAssertEqual(artifacts.canonicalURI, "/test.txt")
        XCTAssertEqual(artifacts.canonicalQueryString, "")
        XCTAssertEqual(artifacts.signedHeaders, "host;range;x-amz-content-sha256;x-amz-date")
        XCTAssertEqual(
            artifacts.payloadSHA256,
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        )
        XCTAssertEqual(
            artifacts.stringToSign,
            """
            AWS4-HMAC-SHA256
            20130524T000000Z
            20130524/us-east-1/s3/aws4_request
            7344ae5b7ee6c3e7e6b0fe0640412a37625d1fbfff95c48bbb2dc43964946972
            """
        )
        XCTAssertEqual(
            artifacts.signature,
            "f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41"
        )
        XCTAssertEqual(
            artifacts.authorizationHeader,
            "AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request, SignedHeaders=host;range;x-amz-content-sha256;x-amz-date, Signature=f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41"
        )
    }

    func testAWSSigV4OfficialS3PutObjectVector() throws {
        let signer = AWSSigV4Signer()
        let credentials = AWSSigV4Credentials(
            accessKeyID: "AKIAIOSFODNN7EXAMPLE",
            secretAccessKey: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
            region: "us-east-1",
            service: "s3"
        )
        let date = try Self.utcDate("2013-05-24T00:00:00Z")
        let url = try XCTUnwrap(URL(string: "https://examplebucket.s3.amazonaws.com/test$file.text"))
        let payload = Data("Welcome to Amazon S3.".utf8)

        let artifacts = signer.computeSignature(
            method: "PUT",
            url: url,
            headers: [
                "Date": "Fri, 24 May 2013 00:00:00 GMT",
                "x-amz-storage-class": "REDUCED_REDUNDANCY"
            ],
            payload: payload,
            credentials: credentials,
            date: date
        )

        XCTAssertEqual(artifacts.canonicalURI, "/test%24file.text")
        XCTAssertEqual(
            artifacts.payloadSHA256,
            "44ce7dd67c959e0d3524ffac1771dfbba87d2b6b4b4e99e42034a8b803f8b072"
        )
        XCTAssertEqual(
            artifacts.signedHeaders,
            "date;host;x-amz-content-sha256;x-amz-date;x-amz-storage-class"
        )
        XCTAssertEqual(
            artifacts.signature,
            "98ad721746da40c64f1a55b78f14c238d841ea1380cd77a1b5971af0ece108bd"
        )

        // Verify already-percent-encoded URL produces identical signature without double-encoding.
        let encodedURL = try XCTUnwrap(URL(string: "https://examplebucket.s3.amazonaws.com/test%24file.text"))
        let artifactsEncoded = signer.computeSignature(
            method: "PUT",
            url: encodedURL,
            headers: [
                "Date": "Fri, 24 May 2013 00:00:00 GMT",
                "x-amz-storage-class": "REDUCED_REDUNDANCY"
            ],
            payload: payload,
            credentials: credentials,
            date: date
        )
        XCTAssertEqual(artifactsEncoded.signature, artifacts.signature)
    }

    func testAWSSigV4OfficialS3ListBucketQueryVector() throws {
        let signer = AWSSigV4Signer()
        let credentials = AWSSigV4Credentials(
            accessKeyID: "AKIAIOSFODNN7EXAMPLE",
            secretAccessKey: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
            region: "us-east-1",
            service: "s3"
        )
        let date = try Self.utcDate("2013-05-24T00:00:00Z")
        // Intentionally provide query params in unsorted order to verify canonical sorting.
        let url = try XCTUnwrap(URL(string: "https://examplebucket.s3.amazonaws.com/?prefix=J&max-keys=2"))

        let artifacts = signer.computeSignature(
            method: "GET",
            url: url,
            headers: [:],
            payload: Data(),
            credentials: credentials,
            date: date
        )

        XCTAssertEqual(artifacts.canonicalURI, "/")
        XCTAssertEqual(artifacts.canonicalQueryString, "max-keys=2&prefix=J")
        XCTAssertEqual(
            artifacts.signature,
            "34b48302e7b5fa45bde8084f4b7868a86f0a534bc59db6670ed5711ef69dc6f7"
        )
    }

    // MARK: - Multi-Provider S3 URL Formatting

    func testS3URLBuilderAcrossProvidersAndCustomDomain() throws {
        let builder = S3URLBuilder()

        // 1. Cloudflare R2 with custom public domain & prefix
        let r2Config = S3UploadConfig(
            isEnabled: true,
            endpointURL: "https://acct123.r2.cloudflarestorage.com/",
            region: "auto",
            bucket: "shots-bucket",
            accessKeyID: "R2KEY",
            keyPrefix: "/team/2026/",
            customPublicBaseURL: "https://cdn.example.com/media/"
        )
        let r2Key = builder.buildObjectKey(prefix: r2Config.keyPrefix, filename: "SCR 1.png")
        XCTAssertEqual(r2Key, "team/2026/SCR 1.png")
        XCTAssertEqual(
            try builder.buildUploadURL(config: r2Config, objectKey: r2Key).absoluteString,
            "https://acct123.r2.cloudflarestorage.com/shots-bucket/team/2026/SCR%201.png"
        )
        XCTAssertEqual(
            try builder.buildPublicURL(config: r2Config, objectKey: r2Key).absoluteString,
            "https://cdn.example.com/media/team/2026/SCR%201.png"
        )

        // 2. MinIO on custom HTTP port (no custom public domain)
        let minioConfig = S3UploadConfig(
            isEnabled: true,
            endpointURL: "http://127.0.0.1:9000",
            region: "us-east-1",
            bucket: "local-shots",
            accessKeyID: "minioadmin",
            keyPrefix: "",
            customPublicBaseURL: ""
        )
        let minioURL = try builder.buildUploadURL(config: minioConfig, objectKey: "shot.webp")
        XCTAssertEqual(minioURL.absoluteString, "http://127.0.0.1:9000/local-shots/shot.webp")
        XCTAssertEqual(try builder.buildPublicURL(config: minioConfig, objectKey: "shot.webp"), minioURL)

        // 3. AWS S3 virtual-hosted endpoint (does not duplicate bucket in path)
        let awsVirtualConfig = S3UploadConfig(
            isEnabled: true,
            endpointURL: "my-shots.s3.us-west-2.amazonaws.com",
            region: "us-west-2",
            bucket: "my-shots",
            accessKeyID: "AKIA",
            keyPrefix: "daily"
        )
        XCTAssertEqual(
            try builder.buildUploadURL(config: awsVirtualConfig, objectKey: "daily/img.png").absoluteString,
            "https://my-shots.s3.us-west-2.amazonaws.com/daily/img.png"
        )
        XCTAssertEqual(
            try builder.buildBucketURL(config: awsVirtualConfig).absoluteString,
            "https://my-shots.s3.us-west-2.amazonaws.com/"
        )

        // 4. DigitalOcean Spaces & Backblaze B2 path-style
        let spacesConfig = S3UploadConfig(
            isEnabled: true,
            endpointURL: "https://nyc3.digitaloceanspaces.com",
            region: "nyc3",
            bucket: "design-assets",
            accessKeyID: "DOKEY"
        )
        XCTAssertEqual(
            try builder.buildUploadURL(config: spacesConfig, objectKey: "mock.png").absoluteString,
            "https://nyc3.digitaloceanspaces.com/design-assets/mock.png"
        )

        let b2Config = S3UploadConfig(
            isEnabled: true,
            endpointURL: "https://s3.us-west-004.backblazeb2.com",
            region: "us-west-004",
            bucket: "b2-shots",
            accessKeyID: "B2KEY"
        )
        XCTAssertEqual(
            try builder.buildUploadURL(config: b2Config, objectKey: "clip.heic").absoluteString,
            "https://s3.us-west-004.backblazeb2.com/b2-shots/clip.heic"
        )
    }

    // MARK: - S3UploadService End-to-End & Persistence

    func testS3UploadServiceUploadsSignsPersistsAndDeletesLog() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Jiest-S3Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let logURL = tempDir.appendingPathComponent("uploads.json")
        let secretStore = InMemorySecretStore()
        let transport = MockS3HTTPTransport()
        let fixedDate = try Self.utcDate("2026-12-06T16:30:00Z")

        let service = S3UploadService(
            secretStore: secretStore,
            transport: transport,
            storageURL: logURL,
            now: { fixedDate }
        )

        let config = S3UploadConfig(
            isEnabled: true,
            endpointURL: "https://acct.r2.cloudflarestorage.com",
            region: "auto",
            bucket: "screenshots",
            accessKeyID: "ACCESS123",
            keyPrefix: "work",
            customPublicBaseURL: "https://i.example.com"
        )

        // Missing secret key throws clearly
        do {
            _ = try await service.upload(data: Data([1, 2, 3]), filename: "a.png", contentType: "image/png", config: config)
            XCTFail("Expected missingSecretAccessKey error")
        } catch let err as S3UploadError {
            XCTAssertEqual(err, .missingSecretAccessKey)
        }

        // Save & verify secret via injectable store (no Keychain prompt!)
        try await service.saveSecretAccessKey("SUPER_SECRET_KEY")
        let loadedSecret = try await service.loadSecretAccessKey()
        XCTAssertEqual(loadedSecret, "SUPER_SECRET_KEY")

        // Test connection sends signed HEAD request
        try await service.testConnection(config: config)
        let headCaptures = await transport.capturedRequests
        XCTAssertEqual(headCaptures.count, 1)
        XCTAssertEqual(headCaptures[0].request.httpMethod, "HEAD")
        XCTAssertEqual(headCaptures[0].request.url?.absoluteString, "https://acct.r2.cloudflarestorage.com/screenshots")
        XCTAssertTrue(headCaptures[0].request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("AWS4-HMAC-SHA256 Credential=ACCESS123/20261206/auto/s3/aws4_request,") == true)

        // Upload sends signed PUT request with payload and records upload history
        let payload = Data("fake-png-bytes".utf8)
        let record = try await service.upload(
            data: payload,
            filename: "SCR-20261206.png",
            contentType: "image/png",
            config: config
        )

        XCTAssertEqual(record.filename, "SCR-20261206.png")
        XCTAssertEqual(record.bucket, "screenshots")
        XCTAssertEqual(record.objectKey, "work/SCR-20261206.png")
        XCTAssertEqual(record.byteCount, payload.count)
        XCTAssertEqual(record.publicURL.absoluteString, "https://i.example.com/work/SCR-20261206.png")

        let allCaptures = await transport.capturedRequests
        XCTAssertEqual(allCaptures.count, 2)
        let putReq = allCaptures[1].request
        XCTAssertEqual(putReq.httpMethod, "PUT")
        XCTAssertEqual(putReq.value(forHTTPHeaderField: "Content-Type"), "image/png")
        XCTAssertEqual(putReq.value(forHTTPHeaderField: "x-amz-date"), "20261206T163000Z")
        XCTAssertEqual(putReq.value(forHTTPHeaderField: "x-amz-content-sha256"), AWSSigV4Signer.sha256Hex(payload))
        XCTAssertEqual(allCaptures[1].body, payload)

        // Verify persistence across fresh S3UploadService instance reading uploads.json
        XCTAssertTrue(FileManager.default.fileExists(atPath: logURL.path))
        let reloadedService = S3UploadService(
            secretStore: secretStore,
            transport: transport,
            storageURL: logURL
        )
        let persistedRecords = await reloadedService.listUploadRecords()
        XCTAssertEqual(persistedRecords.count, 1)
        XCTAssertEqual(persistedRecords.first, record)

        // Delete persists to disk
        await reloadedService.deleteUploadRecord(id: record.id)
        let afterDeleteService = S3UploadService(
            secretStore: secretStore,
            transport: transport,
            storageURL: logURL
        )
        let remaining = await afterDeleteService.listUploadRecords()
        XCTAssertTrue(remaining.isEmpty)

        // HTTP error surfaces cleanly
        await transport.setResponse(
            statusCode: 403,
            body: Data("<Error><Code>AccessDenied</Code><Message>Access Denied</Message></Error>".utf8)
        )
        do {
            _ = try await service.upload(data: payload, filename: "fail.png", contentType: "image/png", config: config)
            XCTFail("Expected HTTP 403 error")
        } catch let err as S3UploadError {
            XCTAssertEqual(err, .httpError(statusCode: 403, message: "Access Denied"))
            XCTAssertTrue(err.errorDescription?.contains("403") == true)
            XCTAssertTrue(err.errorDescription?.contains("Access Denied") == true)
            XCTAssertFalse(err.errorDescription?.contains("error.s3.") == true)
        }
    }
}
