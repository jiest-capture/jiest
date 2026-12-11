import Foundation

/// Uploads screenshots to any custom HTTP multipart/form-data webhook endpoint (M3-10).
public actor CustomWebhookUploadProvider {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func upload(
        data: Data,
        filename: String,
        contentType: String,
        config: CustomWebhookUploadConfig
    ) async throws -> UploadRecord {
        let trimmedURL = config.endpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmedURL), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else {
            throw JiestError.cloudUploadFailed("Invalid custom webhook endpoint URL.")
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
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        if !config.authorizationHeader.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            request.setValue(config.authorizationHeader, forHTTPHeaderField: "Authorization")
        }
        request.httpBody = body

        let (responseData, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw JiestError.cloudUploadFailed("Invalid HTTP response from webhook.")
        }
        guard (200...299).contains(http.statusCode) else {
            let preview = String(data: responseData, encoding: .utf8) ?? ""
            throw JiestError.cloudUploadFailed("Webhook upload failed (HTTP \(http.statusCode)): \(preview.prefix(200))")
        }

        let extractedURLString = Self.extractURLString(
            from: responseData,
            jsonPath: config.responseURLJSONPath
        )
        guard let urlStr = extractedURLString, let publicURL = URL(string: urlStr) else {
            throw JiestError.cloudUploadFailed("Webhook response did not contain a valid URL at path '\(config.responseURLJSONPath)'.")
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
