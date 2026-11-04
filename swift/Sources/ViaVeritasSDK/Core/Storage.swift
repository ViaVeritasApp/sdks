import Foundation

/// Where the SDK keeps what outlives the process: the device id, the last values, events not sent yet.
///
/// Passed in through ``ViaVeritasOptions/storage``; ``UserDefaultsStorage`` is the default. Its keys are the SDK's own
/// (`vv:device_id`, and `vv:<the key's first 14 characters>:<name>` for the rest), so it can share a store with the app.
/// It is called from any thread, so keep each call quick and thread-safe.
public protocol KeyValueStorage: AnyObject {
    /// The value kept under `key`, or nil when there is none.
    func get(_ key: String) -> String?
    /// Keeps `value` under `key`, replacing what was there.
    func set(_ key: String, _ value: String)
    /// Forgets what is kept under `key`.
    func remove(_ key: String)
}

/// Kept in memory only: a server, or a test. Nothing outlives the process, so a new device id is made on each start
/// unless the app gives its own.
public final class MemoryStorage: KeyValueStorage, @unchecked Sendable {
    private var values: [String: String] = [:]
    private let lock = NSLock()
    /// Makes an empty storage.
    public init() {}
    /// The value kept under `key`, or nil.
    public func get(_ key: String) -> String? { lock.lock(); defer { lock.unlock() }; return values[key] }
    /// Keeps `value` under `key`.
    public func set(_ key: String, _ value: String) { lock.lock(); values[key] = value; lock.unlock() }
    /// Forgets what is kept under `key`.
    public func remove(_ key: String) { lock.lock(); values[key] = nil; lock.unlock() }
}

/// `UserDefaults`, the default on Apple platforms.
public final class UserDefaultsStorage: KeyValueStorage, @unchecked Sendable {
    private let defaults: UserDefaults
    /// Makes a storage over `defaults`.
    ///
    /// - Parameter defaults: Where to keep the values; `.standard` unless an app group's suite should share them.
    public init(_ defaults: UserDefaults = .standard) { self.defaults = defaults }
    /// The text kept under `key`, or nil.
    public func get(_ key: String) -> String? { defaults.string(forKey: key) }
    /// Keeps `value` under `key`.
    public func set(_ key: String, _ value: String) { defaults.set(value, forKey: key) }
    /// Forgets what is kept under `key`.
    public func remove(_ key: String) { defaults.removeObject(forKey: key) }
}
