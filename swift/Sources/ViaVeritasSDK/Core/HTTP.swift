import Foundation

/// A refusal from the API, or the network failing: its status (0 for the network), its `message_code`, and the wait it
/// asked for when throttled.
///
/// ``ViaVeritas/request(_:_:body:etag:)`` throws it, and so do the initializers given a wrong key (status 0). Features
/// catch it, log it and keep the values they hold.
public struct ViaVeritasError: Error, CustomStringConvertible, Sendable {
    /// The API's `message`, or what went wrong (`network: …`, `HTTP 502`).
    public let message: String
    /// The HTTP status, or 0 when no answer came (the network, a timeout) or the SDK refused a call itself.
    public let status: Int
    /// The API's `message_code` (`app.key-invalid`, `app.key-restricted`, `auth.insufficient-perk`…), or nil.
    public let code: String?
    /// How long the API asked to wait (seconds), from `Retry-After`; nil when it didn't.
    public let retryAfter: TimeInterval?

    /// Makes an error.
    ///
    /// - Parameters:
    ///   - message: What went wrong.
    ///   - status: The HTTP status, or 0.
    ///   - code: The API's `message_code`, if any.
    ///   - retryAfter: How long to wait before trying again (seconds), if said.
    public init(message: String, status: Int, code: String?, retryAfter: TimeInterval?) {
        self.message = message
        self.status = status
        self.code = code
        self.retryAfter = retryAfter
    }

    /// Whether it is worth sending again later: the network, a throttle (429), a timeout (408) or the server's own
    /// failure (5xx). A refusal isn't.
    public var retryable: Bool { status == 0 || status == 408 || status == 429 || status >= 500 }
    /// `ViaVeritasError(<status>, <code>): <message>`.
    public var description: String { "ViaVeritasError(\(status), \(code ?? "-")): \(message)" }
}

/// What ``ViaVeritas/request(_:_:body:etag:)`` returns for a 2xx or a `304`.
public struct HTTPResult: Sendable {
    /// The HTTP status.
    public let status: Int
    /// The body parsed as JSON; nil for a `304`, an empty body, or one that isn't JSON.
    public let body: JSONValue?
    /// The `ETag` header, or nil.
    public let etag: String?
}

/// Sends one request: what the client calls with, and what tests replace. It answers the body and the response whatever
/// the status, and throws only when no answer came (the client turns that into a ``ViaVeritasError`` with status 0).
public typealias Transport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

/// `URLSession.shared`: the client's default ``Transport``.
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
