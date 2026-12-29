import CryptoKit
import Foundation

struct MinIOConfig {
    let endpoint: String
    let bucket: String
    let prefix: String
    let region: String
    let accessKey: String
    let secretKey: String
}

struct S3UploadRecord: Codable {
    let key: String
    let size: Int64
}

struct S3ListedObject {
    let key: String
    let size: Int64
    let lastModified: String
}

enum S3ClientError: LocalizedError {
    case invalidConfiguration(String)
    case invalidURL
    case invalidResponse
    case unauthorized
    case notFound
    case httpError(Int, String)
    case missingFile
    case verificationFailed

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let message):
            return message
        case .invalidURL:
            return "MinIO 地址无效"
        case .invalidResponse:
            return "MinIO 响应无效"
        case .unauthorized:
            return "MinIO 返回 403，请检查 Access Key、Secret Key、bucket 和 Region"
        case .notFound:
            return "MinIO bucket 或对象不存在"
        case .httpError(let status, let code):
            return code.isEmpty ? "MinIO 返回 HTTP \(status)" : "MinIO 返回 HTTP \(status)：\(code)"
        case .missingFile:
            return "待上传的临时文件不存在"
        case .verificationFailed:
            return "MinIO 上传后大小校验失败"
        }
    }
}

enum S3Client {
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 24 * 60 * 60
        configuration.waitsForConnectivity = false
        configuration.httpMaximumConnectionsPerHost = 2
        return URLSession(configuration: configuration)
    }()

    private static let emptySHA256 = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    private static let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    private struct Endpoint {
        let scheme: String
        let host: String
        let port: Int?
        let hostHeader: String
    }

    // MARK: - Configuration

    static func normalizedPrefix(_ prefix: String) -> String {
        return prefix
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    private static func parseEndpoint(_ raw: String) throws -> Endpoint {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard
            let components = URLComponents(string: trimmed),
            let scheme = components.scheme?.lowercased(),
            scheme == "http" || scheme == "https",
            let host = components.host,
            !host.isEmpty
        else {
            throw S3ClientError.invalidConfiguration("MinIO Endpoint 示例：http://192.168.31.111:9000")
        }
        if !components.path.isEmpty && components.path != "/" {
            throw S3ClientError.invalidConfiguration("MinIO Endpoint 请不要带路径")
        }

        let port = components.port
        var hostHeader = host
        if host.contains(":") && !host.hasPrefix("[") {
            hostHeader = "[\(host)]"
        }
        if let port = port {
            hostHeader += ":\(port)"
        }
        return Endpoint(scheme: scheme, host: host, port: port, hostHeader: hostHeader)
    }

    private static func canonicalPath(bucket: String) -> String {
        return "/" + encodeSegment(bucket)
    }

    private static func canonicalPath(bucket: String, key: String) -> String {
        let encodedKey = key
            .split(separator: "/", omittingEmptySubsequences: false)
            .map { encodeSegment(String($0)) }
            .joined(separator: "/")
        return "/" + encodeSegment(bucket) + "/" + encodedKey
    }

    private static func encodeSegment(_ value: String) -> String {
        return value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? value
    }

    // MARK: - Hashing and signing

    static func sha256Hex(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func sha256Hex(fileURL: URL) throws -> String {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw S3ClientError.missingFile
        }
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let data = try handle.read(upToCount: 1024 * 1024) ?? Data()
            if data.isEmpty { break }
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func hmacSHA256(key: Data, message: String) -> Data {
        let symmetricKey = SymmetricKey(data: key)
        let code = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: symmetricKey)
        return Data(code)
    }

    private static func canonicalQuery(_ items: [(String, String)]) -> String {
        return items
            .sorted { $0.0 < $1.0 }
            .map { "\(encodeSegment($0.0))=\(encodeSegment($0.1))" }
            .joined(separator: "&")
    }

    private static func makeRequest(
        method: String,
        config: MinIOConfig,
        canonicalURI: String,
        queryItems: [(String, String)] = [],
        payloadHash: String,
        timeout: TimeInterval,
        date: Date = Date()
    ) throws -> URLRequest {
        let endpoint = try parseEndpoint(config.endpoint)
        let bucket = config.bucket.trimmingCharacters(in: .whitespacesAndNewlines)
        let region = config.region.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "us-east-1"
            : config.region.trimmingCharacters(in: .whitespacesAndNewlines)
        let accessKey = config.accessKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let secretKey = config.secretKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bucket.isEmpty, !accessKey.isEmpty, !secretKey.isEmpty else {
            throw S3ClientError.invalidConfiguration("请填写 bucket、Access Key 和 Secret Key")
        }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let amzDate = formatter.string(from: date)
        let dateStamp = String(amzDate.prefix(8))

        let canonicalHeaders = "host:\(endpoint.hostHeader)\n"
            + "x-amz-content-sha256:\(payloadHash)\n"
            + "x-amz-date:\(amzDate)\n"
        let signedHeaders = "host;x-amz-content-sha256;x-amz-date"
        let query = canonicalQuery(queryItems)
        let canonicalRequest = "\(method)\n\(canonicalURI)\n\(query)\n\(canonicalHeaders)\n\(signedHeaders)\n\(payloadHash)"
        let scope = "\(dateStamp)/\(region)/s3/aws4_request"
        let stringToSign = "AWS4-HMAC-SHA256\n\(amzDate)\n\(scope)\n\(sha256Hex(canonicalRequest))"

        let kDate = hmacSHA256(key: Data(("AWS4" + secretKey).utf8), message: dateStamp)
        let kRegion = hmacSHA256(key: kDate, message: region)
        let kService = hmacSHA256(key: kRegion, message: "s3")
        let kSigning = hmacSHA256(key: kService, message: "aws4_request")
        let signature = hmacSHA256(key: kSigning, message: stringToSign)
            .map { String(format: "%02x", $0) }
            .joined()
        let authorization = "AWS4-HMAC-SHA256 Credential=\(accessKey)/\(scope), "
            + "SignedHeaders=\(signedHeaders), Signature=\(signature)"

        var components = URLComponents()
        components.scheme = endpoint.scheme
        components.host = endpoint.host
        components.port = endpoint.port
        components.percentEncodedPath = canonicalURI
        if !query.isEmpty {
            components.percentEncodedQuery = query
        }
        guard let url = components.url else {
            throw S3ClientError.invalidURL
        }

        let mutable = NSMutableURLRequest(url: url)
        mutable.httpMethod = method
        mutable.timeoutInterval = timeout
        mutable.setValue(payloadHash, forHTTPHeaderField: "x-amz-content-sha256")
        mutable.setValue(amzDate, forHTTPHeaderField: "x-amz-date")
        mutable.setValue(authorization, forHTTPHeaderField: "Authorization")
        return mutable as URLRequest
    }

    private static func errorCode(from data: Data) -> String {
        guard let body = String(data: data, encoding: .utf8),
              let start = body.range(of: "<Code>"),
              let end = body.range(of: "</Code>", range: start.upperBound..<body.endIndex)
        else {
            return ""
        }
        return String(body[start.upperBound..<end.lowerBound])
    }

    // MARK: - S3 operations

    static func testConnection(config: MinIOConfig) async throws {
        let bucket = config.bucket.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bucket.isEmpty else {
            throw S3ClientError.invalidConfiguration("请填写 bucket")
        }
        let request = try makeRequest(
            method: "HEAD",
            config: config,
            canonicalURI: canonicalPath(bucket: bucket),
            payloadHash: emptySHA256,
            timeout: 20
        )
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw S3ClientError.invalidResponse
        }
        if http.statusCode == 403 {
            throw S3ClientError.unauthorized
        }
        if http.statusCode == 404 {
            throw S3ClientError.notFound
        }
        guard (200...299).contains(http.statusCode) else {
            throw S3ClientError.httpError(http.statusCode, errorCode(from: data))
        }
    }

    static func putObject(
        config: MinIOConfig,
        fileURL: URL,
        key: String,
        payloadSHA256: String
    ) async throws {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw S3ClientError.missingFile
        }
        let bucket = config.bucket.trimmingCharacters(in: .whitespacesAndNewlines)
        let request = try makeRequest(
            method: "PUT",
            config: config,
            canonicalURI: canonicalPath(bucket: bucket, key: key),
            payloadHash: payloadSHA256,
            timeout: 6 * 60 * 60
        )
        let (data, response) = try await session.upload(for: request, fromFile: fileURL)
        guard let http = response as? HTTPURLResponse else {
            throw S3ClientError.invalidResponse
        }
        if http.statusCode == 403 {
            throw S3ClientError.unauthorized
        }
        guard (200...299).contains(http.statusCode) else {
            throw S3ClientError.httpError(http.statusCode, errorCode(from: data))
        }
    }

    /// Returns the object size in bytes, or nil when the object does not exist.
    static func headObject(config: MinIOConfig, key: String) async throws -> Int64? {
        let bucket = config.bucket.trimmingCharacters(in: .whitespacesAndNewlines)
        let request = try makeRequest(
            method: "HEAD",
            config: config,
            canonicalURI: canonicalPath(bucket: bucket, key: key),
            payloadHash: emptySHA256,
            timeout: 20
        )
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw S3ClientError.invalidResponse
        }
        if http.statusCode == 403 {
            throw S3ClientError.unauthorized
        }
        if http.statusCode == 404 {
            return nil
        }
        guard (200...299).contains(http.statusCode) else {
            throw S3ClientError.httpError(http.statusCode, errorCode(from: data))
        }
        if let raw = http.value(forHTTPHeaderField: "Content-Length"), let value = Int64(raw) {
            return value
        }
        if http.expectedContentLength >= 0 {
            return http.expectedContentLength
        }
        return -1
    }

    static func listObjects(config: MinIOConfig, prefix: String) async throws -> [S3ListedObject] {
        let bucket = config.bucket.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bucket.isEmpty else {
            throw S3ClientError.invalidConfiguration("请填写 bucket")
        }
        let basePrefix = prefix.trimmingCharacters(in: CharacterSet(charactersIn: "/")).isEmpty
            ? ""
            : normalizedPrefix(prefix) + "/"
        var result: [S3ListedObject] = []
        var token: String?
        var pages = 0

        while pages < 200 {
            var query: [(String, String)] = [("list-type", "2")]
            if !basePrefix.isEmpty {
                query.append(("prefix", basePrefix))
            }
            if let token = token, !token.isEmpty {
                query.append(("continuation-token", token))
            }
            let request = try makeRequest(
                method: "GET",
                config: config,
                canonicalURI: canonicalPath(bucket: bucket),
                queryItems: query,
                payloadHash: emptySHA256,
                timeout: 60
            )
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw S3ClientError.invalidResponse
            }
            if http.statusCode == 403 {
                throw S3ClientError.unauthorized
            }
            guard (200...299).contains(http.statusCode) else {
                throw S3ClientError.httpError(http.statusCode, errorCode(from: data))
            }
            let delegate = S3ListParser()
            let parser = XMLParser(data: data)
            parser.delegate = delegate
            guard parser.parse() else {
                throw S3ClientError.invalidResponse
            }
            result.append(contentsOf: delegate.objects)
            pages += 1
            if !delegate.isTruncated {
                break
            }
            guard let next = delegate.nextToken, !next.isEmpty else {
                break
            }
            token = next
        }
        return result
    }

    static func presignedGetURL(
        config: MinIOConfig,
        key: String,
        expiresIn: Int = 3600,
        date: Date = Date()
    ) throws -> URL {
        let endpoint = try parseEndpoint(config.endpoint)
        let bucket = config.bucket.trimmingCharacters(in: .whitespacesAndNewlines)
        let region = config.region.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "us-east-1"
            : config.region.trimmingCharacters(in: .whitespacesAndNewlines)
        let accessKey = config.accessKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let secretKey = config.secretKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bucket.isEmpty, !accessKey.isEmpty, !secretKey.isEmpty else {
            throw S3ClientError.invalidConfiguration("请填写 bucket、Access Key 和 Secret Key")
        }

        let canonicalURI = canonicalPath(bucket: bucket, key: key)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let amzDate = formatter.string(from: date)
        let dateStamp = String(amzDate.prefix(8))
        let scope = "\(dateStamp)/\(region)/s3/aws4_request"

        let query = canonicalQuery([
            ("X-Amz-Algorithm", "AWS4-HMAC-SHA256"),
            ("X-Amz-Credential", "\(accessKey)/\(scope)"),
            ("X-Amz-Date", amzDate),
            ("X-Amz-Expires", String(expiresIn)),
            ("X-Amz-SignedHeaders", "host")
        ])
        let canonicalHeaders = "host:\(endpoint.hostHeader)\n"
        let canonicalRequest = "GET\n\(canonicalURI)\n\(query)\n\(canonicalHeaders)\nhost\nUNSIGNED-PAYLOAD"
        let stringToSign = "AWS4-HMAC-SHA256\n\(amzDate)\n\(scope)\n\(sha256Hex(canonicalRequest))"

        let kDate = hmacSHA256(key: Data(("AWS4" + secretKey).utf8), message: dateStamp)
        let kRegion = hmacSHA256(key: kDate, message: region)
        let kService = hmacSHA256(key: kRegion, message: "s3")
        let kSigning = hmacSHA256(key: kService, message: "aws4_request")
        let signature = hmacSHA256(key: kSigning, message: stringToSign)
            .map { String(format: "%02x", $0) }
            .joined()

        var components = URLComponents()
        components.scheme = endpoint.scheme
        components.host = endpoint.host
        components.port = endpoint.port
        components.percentEncodedPath = canonicalURI
        components.percentEncodedQuery = query + "&X-Amz-Signature=" + signature
        guard let url = components.url else {
            throw S3ClientError.invalidURL
        }
        return url
    }
}

private final class S3ListParser: NSObject, XMLParserDelegate {
    var objects: [S3ListedObject] = []
    var isTruncated = false
    var nextToken: String?

    private var inContents = false
    private var currentKey: String?
    private var currentSize: Int64 = 0
    private var currentModified = ""
    private var currentText = ""

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        currentText = ""
        if elementName == "Contents" {
            inContents = true
            currentKey = nil
            currentSize = 0
            currentModified = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let value = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        if inContents {
            switch elementName {
            case "Key":
                currentKey = value
            case "Size":
                currentSize = Int64(value) ?? 0
            case "LastModified":
                currentModified = value
            case "Contents":
                if let key = currentKey {
                    objects.append(
                        S3ListedObject(key: key, size: currentSize, lastModified: currentModified)
                    )
                }
                inContents = false
            default:
                break
            }
        } else if elementName == "IsTruncated" {
            isTruncated = value.lowercased() == "true"
        } else if elementName == "NextContinuationToken" {
            nextToken = value
        }
        currentText = ""
    }
}

enum S3KeyBuilder {
    static func objectKey(
        prefix: String,
        createdAt: Date,
        sha256: String,
        originalFilename: String
    ) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone.current
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: createdAt)
        let year = parts.year ?? 1970
        let month = parts.month ?? 1
        let day = parts.day ?? 1
        let hour = parts.hour ?? 0
        let minute = parts.minute ?? 0
        let second = parts.second ?? 0

        let filename = sanitizeFilename(originalFilename, sha256: sha256)
        let relative = String(
            format: "%04d/%02d/%04d%02d%02d-%02d%02d%02d_%@_%@",
            year, month, year, month, day, hour, minute, second, sha256, filename
        )
        let cleanPrefix = S3Client.normalizedPrefix(prefix)
        return cleanPrefix.isEmpty ? relative : cleanPrefix + "/" + relative
    }

    static func sanitizeFilename(_ raw: String, sha256: String) -> String {
        let replaced = raw.replacingOccurrences(of: "\\", with: "/")
        var base = (replaced as NSString).lastPathComponent
        base = base.trimmingCharacters(in: .whitespacesAndNewlines)

        var cleaned = ""
        let forbiddenValues: Set<UInt32> = [60, 62, 58, 34, 47, 92, 124, 63, 42]
        for scalar in base.unicodeScalars {
            if scalar.value < 32 || forbiddenValues.contains(scalar.value) {
                cleaned.append("_")
            } else {
                cleaned.unicodeScalars.append(scalar)
            }
        }
        cleaned = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        if cleaned.isEmpty {
            return String(sha256.prefix(16)) + ".bin"
        }

        var stem = cleaned
        var ext = ""
        if let dot = cleaned.lastIndex(of: ".") {
            stem = String(cleaned[..<dot])
            ext = String(cleaned[dot...])
        }
        stem = String(stem.trimmingCharacters(in: CharacterSet(charactersIn: " .")).prefix(80))
        if stem.isEmpty {
            stem = String(sha256.prefix(16))
        }

        let allowedExt = ext.filter { character in
            guard let scalar = character.unicodeScalars.first else { return false }
            return scalar.value < 128 && (CharacterSet.alphanumerics.contains(scalar) || character == ".")
        }
        let safeExt = String(allowedExt.prefix(16))
        return stem + safeExt
    }
}
