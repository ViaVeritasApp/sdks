import Foundation

/// How a ``ViaVeritas`` client is made, beside its key. Every option has a default.
///
/// Attributes describe the device to the rules. The built-in ones are `device_id`, `user_id`, `platform`, `country`,
/// `language`, `app_version` and `os_version`: the SDK sets `device_id` and `user_id`, and finds `platform` (`ios`,
/// `macos`, `tvos`, `watchos`), `os_version`, `app_version` (the bundle's `CFBundleShortVersionString`) and `language`
/// (the first preferred language) by itself; for a client key the API fills `country` from the caller's address. The
/// app's own attributes (`plan`, `beta_tester`…) are known only when the app sends them, here or with
/// ``ViaVeritas/setAttributes(_:)``. Every attribute goes to the API with each evaluation; events carry only `platform`,
/// `app_version`, `os_version`, `language` and `country`, never the app's own.
public struct ViaVeritasOptions {
    /// The host to call; nil for the channel this build was released on (``ViaVeritasEnvironment/defaultBaseURL``,
    /// `https://edge.viaveritas.app` for a release).
    public var baseURL: String?
    /// The device's id, when the app has its own; nil for a random UUID made on the first start and kept in
    /// ``storage``, the same for every key on the device.
    public var deviceId: String?
    /// Who uses the device, once known: what a rollout or an experiment by user counts. Change it later with
    /// ``ViaVeritas/setUserId(_:)``.
    public var userId: String?
    /// What describes this device beside what the SDK finds itself (`platform`, `os_version`, `app_version`,
    /// `language`); the app's own override those found.
    public var attributes: [String: JSONValue]
    /// Where the device id, the last values and the events not sent yet are kept; `UserDefaults` by default.
    public var storage: KeyValueStorage
    /// When the app comes back to the screen and leaves it; UIKit's notifications by default (``SystemLifecycle``).
    public var lifecycle: Lifecycle
    /// What requests are sent with; `URLSession.shared` by default (``urlSessionTransport``).
    public var transport: Transport
    /// Sent with every request. An iOS, tvOS or watchOS app's `x-ios-bundle-id`, which its key may be restricted to,
    /// is sent by itself; a header given here wins over it.
    public var headers: [String: String]
    /// Events wait at most this long before they are sent (seconds, 10); 0 sends them only when ``flushAt`` wait,
    /// when the app leaves the screen, or on ``ViaVeritas/flush()``.
    public var flushInterval: TimeInterval
    /// Events are sent at once when this many wait (50).
    public var flushAt: Int
    /// A request gives up after this long (seconds, 10), its answer's body included.
    public var timeout: TimeInterval
    /// Where the SDK says what went wrong; ``QuietLogger`` (errors only, printed) by default.
    public var logger: ViaVeritasLogger

    /// Makes the options; leave out what keeps its default.
    ///
    /// - Parameters:
    ///   - baseURL: The host to call; nil for this build's channel's.
    ///   - deviceId: The app's own id for the device; nil for a random one, kept.
    ///   - userId: Who uses the device, once known.
    ///   - attributes: What describes the device, beside what the SDK finds.
    ///   - storage: Where the SDK keeps what outlives the process.
    ///   - lifecycle: When the app comes back to the screen and leaves it.
    ///   - transport: What requests are sent with.
    ///   - headers: Sent with every request.
    ///   - flushInterval: Events wait at most this long (seconds).
    ///   - flushAt: Events are sent at once when this many wait.
    ///   - timeout: A request gives up after this long (seconds).
    ///   - logger: Where the SDK says what went wrong.
    public init(
        baseURL: String? = nil,
        deviceId: String? = nil,
        userId: String? = nil,
        attributes: [String: JSONValue] = [:],
        storage: KeyValueStorage = UserDefaultsStorage(),
        lifecycle: Lifecycle = SystemLifecycle(),
        transport: @escaping Transport = urlSessionTransport,
        headers: [String: String] = [:],
        flushInterval: TimeInterval = 10,
        flushAt: Int = 50,
        timeout: TimeInterval = 10,
        logger: ViaVeritasLogger = QuietLogger()
    ) {
        self.baseURL = baseURL
        self.deviceId = deviceId
        self.userId = userId
        self.attributes = attributes
        self.storage = storage
        self.lifecycle = lifecycle
        self.transport = transport
        self.headers = headers
        self.flushInterval = flushInterval
        self.flushAt = flushAt
        self.timeout = timeout
        self.logger = logger
    }
}

/// One app's connection to ViaVeritas, shared by every feature it uses (``Experiments``, and those to come): its
/// key, the device's id kept on the device, what describes the device, and one queue of events sent in batches.
///
/// Make one per app and key, and hand it to each feature. Events are queued per route and sent in batches of at most
/// 500 events and 1 MB: every ``ViaVeritasOptions/flushInterval`` (10 s), at once when ``ViaVeritasOptions/flushAt``
/// (50) wait, and when the app goes to the background. They are kept in storage (at most 1000 events and 1 MB per
/// route, none older than 7 days), so a closed app sends them on its next start; a full route drops the new event,
/// never one already waiting. An event without a `device_id` of 1 to 255 characters, that can't be written as JSON, or
/// over 32 KB is dropped (logged), and a `user_id` over 255 characters is left out. A batch the network or the server
/// failed is tried again later (1 s doubling to a minute, or as the API's `Retry-After` says, at most an hour); one the
/// API refuses as malformed is split until the event refused alone is dropped; any other refusal drops the batch.
///
/// It is safe to use from any thread or task. Only the initializer throws: after it, failures are logged and the SDK
/// goes on with what it holds.
///
/// ```swift
/// import ViaVeritasSDK
///
/// let client = try ViaVeritas(key: "vvpk_live_…")
/// let flags = try Experiments(client: client)
///
/// client.setUserId("u-42")                 // a signed-in user; nil on sign-out
/// client.setAttributes(["plan": "pro"])    // the app's own attribute; .null removes one
/// await client.close()                     // sends what waits
/// ```
public final class ViaVeritas: @unchecked Sendable {
    /// The app's key, trimmed.
    public let key: String
    /// Whether ``key`` is a client key (`vvpk_`) or a server key (`vvsk_`).
    public let keyKind: AppKey.Kind
    /// The kind of the app's environment the key serves: production for a `live` key, development for a `test` key.
    public let environment: AppKey.Environment
    /// The API every request goes to, without a trailing slash.
    public let baseURL: String
    /// Where the SDK keeps what outlives the process.
    public let storage: KeyValueStorage
    /// Where the SDK says what went wrong.
    public let logger: ViaVeritasLogger
    /// The device's id: the app's own (``ViaVeritasOptions/deviceId``), or the random one kept on the device.
    public let deviceId: String

    private let transport: Transport
    private let headers: [String: String]
    private let timeout: TimeInterval
    private let lifecycle: Lifecycle
    private var queue: EventQueue!
    private let lock = NSLock()
    private var user: String?
    private var attrs: [String: JSONValue]
    private var listeners: [UUID: @Sendable () -> Void] = [:]
    private var unsubscribe: [() -> Void] = []
    private var timer: Task<Void, Never>?
    private var closed = false

    private static let deviceKey = "vv:device_id"

    /// Makes the app's connection and starts it: the device id is read from storage (or made and kept), the events the
    /// last run left unsent are taken back, and the timer that sends events starts.
    ///
    /// - Parameters:
    ///   - key: The app's key, from the app's Keys tab in the ViaVeritas portal: a client key (`vvpk_live_…`,
    ///     `vvpk_test_…`) in an app, public; a server key (`vvsk_live_…`, `vvsk_test_…`) on a server, secret. A `live`
    ///     key serves one of the app's production environments, a `test` key a development one.
    ///   - options: Whatever differs from the defaults.
    /// - Throws: ``ViaVeritasError`` (status 0) when `key` isn't an app key (`vvpk_` or `vvsk_`, then `live` or `test`,
    ///   then the secret).
    public init(key: String, options: ViaVeritasOptions = ViaVeritasOptions()) throws {
        guard let parsed = AppKey.parse(key) else { throw ViaVeritasError(message: "the key should be an app key, vvpk_… or vvsk_…", status: 0, code: nil, retryAfter: nil) }
        self.key = key.trimmingCharacters(in: .whitespaces)
        keyKind = parsed.kind
        environment = parsed.environment
        var base = options.baseURL ?? ViaVeritasEnvironment.defaultBaseURL
        while base.hasSuffix("/") { base.removeLast() }
        baseURL = base
        storage = options.storage
        logger = options.logger
        transport = options.transport
        timeout = options.timeout
        lifecycle = options.lifecycle
        var headers = Self.detectedHeaders().merging(options.headers) { _, own in own }
        headers["Authorization"] = "Bearer \(self.key)"
        headers["x-viaveritas-sdk"] = "swift/\(ViaVeritasEnvironment.sdkVersion)"
        self.headers = headers
        user = options.userId
        attrs = Self.detectedAttributes().merging(options.attributes) { _, own in own }

        if let own = options.deviceId {
            deviceId = own
        } else if let kept = options.storage.get(Self.deviceKey), !kept.isEmpty {
            deviceId = kept
        } else {
            deviceId = UUID().uuidString.lowercased()
            options.storage.set(Self.deviceKey, deviceId)
        }

        queue = EventQueue(
            send: { [weak self] route, body in
                guard let self else { return }
                _ = try await self.send("POST", route, body: body)
            },
            storage: storage,
            storageKey: storageKey("events"),
            flushAt: options.flushAt,
            maxQueued: 1_000,
            logger: logger
        )
        unsubscribe.append(lifecycle.onBackground { [weak self] in Task { await self?.queue.flush(force: true) } })
        if options.flushInterval > 0 {
            let interval = UInt64(options.flushInterval * 1_000_000_000)
            timer = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: interval)
                    await self?.queue.flush()
                }
            }
        }
    }

    deinit { timer?.cancel() }

    /// Who uses the device, as last set; nil when no one is signed in.
    public var userId: String? { lock.lock(); defer { lock.unlock() }; return user }
    /// What describes this device now: what the SDK found, with the app's own over it.
    public var attributes: [String: JSONValue] { lock.lock(); defer { lock.unlock() }; return attrs }

    /// Sets who uses the device from now on. Every feature reads its values again for them.
    ///
    /// This sends nothing by itself; ``Experiments/identify(_:)`` also tells the API who the user is.
    ///
    /// - Parameter userId: The signed-in user's id, or nil when they sign out.
    public func setUserId(_ userId: String?) {
        lock.lock(); user = userId; lock.unlock()
        emit()
    }

    /// Changes what describes the device: the keys given are set, the others kept. Every feature reads its values
    /// again.
    ///
    /// This is how the app's own attributes (`plan`, `beta_tester`…) reach the rules: the SDK can't know them.
    ///
    /// ```swift
    /// client.setAttributes(["plan": "pro", "beta_tester": true])
    /// client.setAttributes(["beta_tester": .null])   // removes it
    /// ```
    ///
    /// - Parameter patch: The attributes to set; a key given `.null` is removed.
    public func setAttributes(_ patch: [String: JSONValue]) {
        lock.lock()
        for (key, value) in patch {
            if value == .null { attrs.removeValue(forKey: key) } else { attrs[key] = value }
        }
        lock.unlock()
        emit()
    }

    /// The device as the rules see it: what an evaluation sends.
    ///
    /// - Returns: The attributes, with `user_id` when a user is set, and `device_id`.
    public func context() -> [String: JSONValue] {
        lock.lock(); defer { lock.unlock() }
        var context = attrs
        if let user { context["user_id"] = .string(user) }
        context["device_id"] = .string(deviceId)
        return context
    }

    /// Listens for the user or the attributes changing: how a feature knows to read its values again.
    ///
    /// - Parameter listener: Called after each ``setUserId(_:)`` and ``setAttributes(_:)``, on the thread that called it.
    /// - Returns: A closure that stops listening.
    @discardableResult
    public func onContextChange(_ listener: @escaping @Sendable () -> Void) -> () -> Void {
        let id = UUID()
        lock.lock(); listeners[id] = listener; lock.unlock()
        return { [weak self] in self?.lock.lock(); self?.listeners[id] = nil; self?.lock.unlock() }
    }

    private func emit() {
        lock.lock(); let all = Array(listeners.values); lock.unlock()
        all.forEach { $0() }
    }

    /// Listens for the app coming back to the screen, as the client's ``Lifecycle`` tells it.
    ///
    /// - Parameter listener: Called each time the app comes back.
    /// - Returns: A closure that stops listening; ``close()`` stops it too.
    @discardableResult
    public func onForeground(_ listener: @escaping @Sendable () -> Void) -> () -> Void {
        let cancel = lifecycle.onForeground(listener)
        lock.lock(); unsubscribe.append(cancel); lock.unlock()
        return cancel
    }

    /// Sends one request to the API with the app's key: how a feature calls its own routes. Apps don't need it.
    ///
    /// - Parameters:
    ///   - method: `GET` or `POST`.
    ///   - path: The route under the base URL (`experiments/v1/evaluate`).
    ///   - body: Sent as JSON, when given.
    ///   - etag: Sent as `If-None-Match`, when given.
    /// - Returns: The status, the parsed body (nil for a `304` or an empty body) and the `ETag`.
    /// - Throws: ``ViaVeritasError`` for any answer but a 2xx or a `304`, and for the network (status 0).
    public func request(_ method: String, _ path: String, body: JSONValue? = nil, etag: String? = nil) async throws -> HTTPResult {
        try await send(method, path, body: try body?.data(), etag: etag)
    }

    private func send(_ method: String, _ path: String, body: Data?, etag: String? = nil) async throws -> HTTPResult {
        let trimmed = path.drop { $0 == "/" }
        guard let url = URL(string: "\(baseURL)/\(trimmed)") else { throw ViaVeritasError(message: "bad URL", status: 0, code: nil, retryAfter: nil) }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        if let etag { request.setValue("\"\(etag)\"", forHTTPHeaderField: "If-None-Match") }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        return try await ViaVeritasSDK.send(transport, request, timeout: timeout)
    }

    /// Queues an event for a route, sent with the next batch: how a feature records its events. Apps use the feature's
    /// own calls instead (``Experiments/track(_:amount:properties:)``).
    ///
    /// The event is stamped with the device's id, the user's id and the time, unless it carries its own, then checked
    /// against what the API takes: one without a `device_id` of 1 to 255 characters, that can't be written as JSON, or
    /// over 32 KB is dropped (logged), and a `user_id` that isn't text of 1 to 255 characters is left out. Nothing is
    /// queued after ``close()``.
    ///
    /// - Parameters:
    ///   - route: Where the batch goes (`experiments/v1/events`).
    ///   - event: The event's fields, only those the route takes: the API refuses a batch with any other.
    public func enqueue(_ route: String, _ event: QueuedEvent) {
        lock.lock()
        let isClosed = closed
        let user = self.user
        lock.unlock()
        if isClosed { return }
        var stamped: QueuedEvent = ["device_id": .string(deviceId), "timestamp": .string(Self.now())]
        if let user { stamped["user_id"] = .string(user) }
        queue.push(route, stamped.merging(event) { _, own in own })
    }

    /// Sends every event waiting now, without waiting for the interval.
    ///
    /// Returns once they are sent, or once a failure stops it (they stay queued for later). A flush already under way
    /// isn't waited for, and nothing is sent while a failed batch waits to be tried again.
    public func flush() async { await queue.flush() }

    /// Sends what waits and stops: an app closing, a server shutting down. Events that can't be sent are kept for the
    /// next start. Calling it again does nothing.
    ///
    /// Close each feature too (``Experiments/close()``) to stop its own timers.
    public func close() async {
        let cancels = lock.sync { () -> [() -> Void]? in
            if closed { return nil }
            closed = true
            defer { unsubscribe = [] }
            return unsubscribe
        }
        guard let cancels else { return }
        cancels.forEach { $0() }
        timer?.cancel()
        await queue.close()
    }

    /// A storage key of this app's key, so two apps (or environments) on one device never share their state.
    ///
    /// - Parameter name: What is kept (`events`, `experiments`).
    /// - Returns: `vv:<the key's first 14 characters>:<name>`.
    public func storageKey(_ name: String) -> String { "vv:\(key.prefix(14)):\(name)" }

    private static func now() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }

    private static func detectedAttributes() -> [String: JSONValue] {
        var found: [String: JSONValue] = [:]
        #if os(iOS)
        found["platform"] = "ios"
        #elseif os(macOS)
        found["platform"] = "macos"
        #elseif os(tvOS)
        found["platform"] = "tvos"
        #elseif os(watchOS)
        found["platform"] = "watchos"
        #endif
        let os = ProcessInfo.processInfo.operatingSystemVersion
        found["os_version"] = .string("\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)")
        if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String { found["app_version"] = .string(version) }
        if let language = Locale.preferredLanguages.first { found["language"] = .string(language) }
        return found
    }

    private static func detectedHeaders() -> [String: String] {
        #if os(iOS) || os(tvOS) || os(watchOS)
        if let bundle = Bundle.main.bundleIdentifier { return ["x-ios-bundle-id": bundle] }
        #endif
        return [:]
    }
}
