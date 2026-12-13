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
    /// How long the API asked to wait (seconds, at most an hour), from `Retry-After`; nil when it didn't.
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

/// The most of an answer's body read (10 MB); past it the request fails as the network does.
let maxResponseBody = 10_485_760

/// The longest wait a `Retry-After` is taken for (seconds).
let maxRetryAfter: TimeInterval = 3_600

/// `URLSession.shared`: the client's default ``Transport``. A body over 10 MB isn't read.
public let urlSessionTransport: Transport = { request in
    let (bytes, response) = try await URLSession.shared.bytes(for: request)
    guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
    if http.expectedContentLength > maxResponseBody { throw URLError(.dataLengthExceedsMaximum) }
    var data = Data()
    for try await byte in bytes {
        data.append(byte)
        if data.count > maxResponseBody { throw URLError(.dataLengthExceedsMaximum) }
    }
    return (data, http)
}

/// A `Retry-After` worth waiting for: a finite number of seconds above 0, at most an hour; nil otherwise.
func retryWait(_ seconds: TimeInterval?) -> TimeInterval? {
    guard let seconds, seconds.isFinite, seconds > 0 else { return nil }
    return min(seconds, maxRetryAfter)
}

/// Sends `request` through `transport`, the whole exchange within `timeout` seconds, body included.
func send(_ transport: @escaping Transport, _ request: URLRequest, timeout: TimeInterval) async throws -> HTTPResult {
    let answer = await within(timeout, otherwise: Result<(Data, HTTPURLResponse), Error>.failure(URLError(.timedOut))) {
        do { return .success(try await transport(request)) } catch { return .failure(error) }
    }
    let data: Data
    let response: HTTPURLResponse
    switch answer {
    case let .success(it): (data, response) = it
    case let .failure(error): throw ViaVeritasError(message: "network: \(error.localizedDescription)", status: 0, code: nil, retryAfter: nil)
    }
    if data.count > maxResponseBody { throw ViaVeritasError(message: "network: the answer is over 10 MB", status: 0, code: nil, retryAfter: nil) }
    let etag = response.value(forHTTPHeaderField: "ETag")
    if response.statusCode == 304 { return HTTPResult(status: 304, body: nil, etag: etag) }
    let body = data.isEmpty ? nil : try? JSONValue.parse(data)
    if (200..<300).contains(response.statusCode) { return HTTPResult(status: response.statusCode, body: body, etag: etag) }
    throw ViaVeritasError(
        message: body?["message"]?.stringValue ?? "HTTP \(response.statusCode)",
        status: response.statusCode,
        code: body?["message_code"]?.stringValue,
        retryAfter: retryWait(response.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init))
    )
}
