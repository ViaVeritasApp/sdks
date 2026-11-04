import Foundation
import ViaVeritasCore

/// Stands the API up for a test: answers from a handler and remembers every request.
final class FakeAPI: @unchecked Sendable {
    struct Seen {
        let method: String
        let url: String
        let headers: [String: String]
        let body: JSONValue?
    }

    private let lock = NSLock()
    private var all: [Seen] = []
    private let handler: (Seen) -> (Int, JSONValue?, [String: String])

    init(_ handler: @escaping (Seen) -> (Int, JSONValue?, [String: String])) { self.handler = handler }

    var seen: [Seen] { lock.lock(); defer { lock.unlock() }; return all }

    private func record(_ seen: Seen) { lock.lock(); all.append(seen); lock.unlock() }

    var events: [[String: JSONValue]] {
        seen.filter { $0.url.hasSuffix("/events") }.flatMap { ($0.body?["events"]?.arrayValue ?? []).compactMap(\.objectValue) }
    }

    var transport: Transport {
        { [self] request in
            let seen = Seen(
                method: request.httpMethod ?? "GET",
                url: request.url!.absoluteString,
                headers: request.allHTTPHeaderFields ?? [:],
                body: request.httpBody.flatMap { try? JSONValue.parse($0) }
            )
            record(seen)
            let (status, body, headers) = handler(seen)
            let data = try body?.data() ?? Data()
            return (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!)
        }
    }
}
