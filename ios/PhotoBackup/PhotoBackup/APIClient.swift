import Foundation

struct UploadMeta: Codable {
    let deviceId: String
    let assetId: String
    let uploadKey: String
    let filename: String
    let resourceKind: String
    let createdAt: Double
}

struct UploadResponse: Codable {
    let status: String
    let sha256: String
    let duplicate: Bool
    let uploadKey: String
    let storedPath: String
    let size: Int64
}

struct VerifyRequest: Codable {
    let keys: [String]
}

struct VerifyResponse: Codable {
    let missing: [String]
}

struct HealthResponse: Codable {
    let ok: Bool
    let version: String
}

private struct ErrorResponse: Codable {
    let error: String
}

enum APIClientError: LocalizedError {
    case invalidURL
    case invalidResponse
    case unauthorized
    case server(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "服务器地址无效"
        case .invalidResponse:
            return "服务器响应无效"
        case .unauthorized:
            return "Token 未通过服务器校验"
        case .server(let message):
            return message
        }
    }
}

enum APIClient {
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 24 * 60 * 60
        configuration.waitsForConnectivity = false
        configuration.httpMaximumConnectionsPerHost = 2
        return URLSession(configuration: configuration)
    }()

    private static func endpoint(base: String, path: String) throws -> URL {
        var trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        guard let url = URL(string: trimmed + path), url.scheme != nil, url.host != nil else {
            throw APIClientError.invalidURL
        }
        return url
    }

    private static func validate(data: Data, response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else {
            throw APIClientError.invalidResponse
        }
        if http.statusCode == 401 {
            throw APIClientError.unauthorized
        }
        guard (200...299).contains(http.statusCode) else {
            if let payload = try? JSONDecoder().decode(ErrorResponse.self, from: data) {
                throw APIClientError.server(payload.error)
            }
            throw APIClientError.server("HTTP \(http.statusCode)")
        }
    }

    static func health(serverURL: String) async throws -> HealthResponse {
        let url = try endpoint(base: serverURL, path: "/api/v1/health")
        let (data, response) = try await session.data(from: url)
        try validate(data: data, response: response)
        return try JSONDecoder().decode(HealthResponse.self, from: data)
    }

    static func upload(
        serverURL: String,
        token: String,
        fileURL: URL,
        meta: UploadMeta
    ) async throws -> UploadResponse {
        let url = try endpoint(base: serverURL, path: "/api/v1/upload")
        // NSMutableURLRequest keeps the request setup on the ObjC Foundation API
        // that exists on iOS 15; the newer URLRequest overlay accessor is not
        // available on older systems.
        let mutableRequest = NSMutableURLRequest(url: url)
        mutableRequest.httpMethod = "POST"
        mutableRequest.timeoutInterval = 60 * 60
        mutableRequest.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        mutableRequest.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let metaData = try JSONEncoder().encode(meta)
        mutableRequest.setValue(metaData.base64EncodedString(), forHTTPHeaderField: "X-Photo-Meta")
        let request = mutableRequest as URLRequest

        let (data, response) = try await session.upload(for: request, fromFile: fileURL)
        try validate(data: data, response: response)
        return try JSONDecoder().decode(UploadResponse.self, from: data)
    }

    static func verify(serverURL: String, token: String, keys: [String]) async throws -> VerifyResponse {
        let url = try endpoint(base: serverURL, path: "/api/v1/verify")
        let mutableRequest = NSMutableURLRequest(url: url)
        mutableRequest.httpMethod = "POST"
        mutableRequest.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        mutableRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        mutableRequest.httpBody = try JSONEncoder().encode(VerifyRequest(keys: keys))
        let request = mutableRequest as URLRequest

        let (data, response) = try await session.data(for: request)
        try validate(data: data, response: response)
        return try JSONDecoder().decode(VerifyResponse.self, from: data)
    }
}
