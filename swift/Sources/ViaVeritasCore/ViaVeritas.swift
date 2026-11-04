import Foundation

public struct ViaVeritasOptions {
    /// The API to call; each channel's build has its own (`https://api.viaveritas.app` for a release).
    public var baseURL: String?
    /// The device's id, when the app has its own; else a random one, kept in `storage`.
    public var deviceId: String?
    /// Who uses the device, once known: what a rollout by user counts.
    public var userId: String?
    /// What describes this device beside what the SDK finds itself (`platform`, `os_version`, `app_version`, `language`).
    public var attributes: [String: JSONValue]
    public var storage: KeyValueStorage
    public var lifecycle: Lifecycle
    public var transport: Transport
    /// Sent with every request; an iOS app's `x-ios-bundle-id` is sent by itself.
    public var headers: [String: String]
    /// Events wait at most this long (s); 0 sends them only when `flushAt` wait or on `flush()`.
    public var flushInterval: TimeInterval
    public var flushAt: Int
    public var timeout: TimeInterval
    public var logger: ViaVeritasLogger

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

/// One app's connection to ViaVeritas, shared by every feature module (`ViaVeritasExperiments`, and those to come): its
/// key, the device's id kept on the device, what describes the device, and one queue of events sent in batches.
public final class ViaVeritas: @unchecked Sendable {
    public let key: String
    public let keyKind: AppKey.Kind
    public let environment: AppKey.Environment
    public let baseURL: String
    public let storage: KeyValueStorage
    public let logger: ViaVeritasLogger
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
            send: { [weak self] route, events in
                guard let self else { return }
                _ = try await self.request("POST", route, body: .object(["events": .array(events.map(JSONValue.object))]))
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

    public var userId: String? { lock.lock(); defer { lock.unlock() }; return user }
    public var attributes: [String: JSONValue] { lock.lock(); defer { lock.unlock() }; return attrs }

    /// Who uses the device from now on (nil when they sign out). Feature modules read their values again.
    public func setUserId(_ userId: String?) {
        lock.lock(); user = userId; lock.unlock()
        emit()
    }

    /// Changes what describes the device: a key given `.null` is left out. Feature modules read their values again.
    public func setAttributes(_ patch: [String: JSONValue]) {
        lock.lock()
        for (key, value) in patch {
            if value == .null { attrs.removeValue(forKey: key) } else { attrs[key] = value }
        }
        lock.unlock()
        emit()
    }

    /// The device as the rules see it: its attributes, its user and its id.
    public func context() -> [String: JSONValue] {
        lock.lock(); defer { lock.unlock() }
        var context = attrs
        if let user { context["user_id"] = .string(user) }
        context["device_id"] = .string(deviceId)
        return context
    }

    /// Called when the user or the attributes change.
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

    @discardableResult
    public func onForeground(_ listener: @escaping @Sendable () -> Void) -> () -> Void {
        let cancel = lifecycle.onForeground(listener)
        lock.lock(); unsubscribe.append(cancel); lock.unlock()
        return cancel
    }

    /// A request to the API with the key; a feature module's own route (`experiments/v1/evaluate`).
    public func request(_ method: String, _ path: String, body: JSONValue? = nil, etag: String? = nil) async throws -> HTTPResult {
        let trimmed = path.drop { $0 == "/" }
        guard let url = URL(string: "\(baseURL)/\(trimmed)") else { throw ViaVeritasError(message: "bad URL", status: 0, code: nil, retryAfter: nil) }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        if let etag { request.setValue("\"\(etag)\"", forHTTPHeaderField: "If-None-Match") }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try body.data()
        }
        return try await send(transport, request)
    }

    /// An event for a route, sent with the next batch; it takes the device's id, user and when it happened unless given.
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

    /// Sends every event waiting now.
    public func flush() async { await queue.flush() }

    /// Sends what waits and stops.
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
        await queue.flush()
        queue.persist()
    }

    /// A storage key of this app's key, so two apps (or environments) on one device never share their state.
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
