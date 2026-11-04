import Foundation

/// A refusal from the API: its status (0 for the network), its `message_code`, and the wait it asked for when throttled.
public struct ViaVeritasError: Error, CustomStringConvertible, Sendable {
    public let message: String
    public let status: Int
    public let code: String?
    public let retryAfter: TimeInterval?

    public init(message: String, status: Int, code: String?, retryAfter: TimeInterval?) {
        self.message = message
        self.status = status
        self.code = code
        self.retryAfter = retryAfter
    }

    /// Worth sending again later: the network, a throttle, a timeout or the server's own failure.
    public var retryable: Bool { status == 0 || status == 408 || status == 429 || status >= 500 }
    public var description: String { "ViaVeritasError(\(status), \(code ?? "-")): \(message)" }
}

public struct HTTPResult: Sendable {
    public let status: Int
    public let body: JSONValue?
    public let etag: String?
}

/// Sends one request: what the client calls with, and what tests replace.
public typealias Transport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

public let urlSessionTransport: Transport = { request in
    let (data, response) = try await URLSession.shared.data(for: request)
    guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
    return (data, http)
}

func send(_ transport: Transport, _ request: URLRequest) async throws -> HTTPResult {
    let data: Data
    let response: HTTPURLResponse
    do {
        (data, response) = try await transport(request)
    } catch {
        throw ViaVeritasError(message: "network: \(error.localizedDescription)", status: 0, code: nil, retryAfter: nil)
    }
    let etag = response.value(forHTTPHeaderField: "ETag")
    if response.statusCode == 304 { return HTTPResult(status: 304, body: nil, etag: etag) }
    let body = data.isEmpty ? nil : try? JSONValue.parse(data)
    if (200..<300).contains(response.statusCode) { return HTTPResult(status: response.statusCode, body: body, etag: etag) }
    let retry = response.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
    throw ViaVeritasError(
        message: body?["message"]?.stringValue ?? "HTTP \(response.statusCode)",
        status: response.statusCode,
        code: body?["message_code"]?.stringValue,
        retryAfter: retry.map { $0 > 0 ? $0 : 0 }
    )
}
