import Foundation

/// Where the SDK keeps what outlives the process: the device id, the last values, events not sent yet.
public protocol KeyValueStorage: AnyObject {
    func get(_ key: String) -> String?
    func set(_ key: String, _ value: String)
    func remove(_ key: String)
}

/// Kept in memory only: a server, or a test.
public final class MemoryStorage: KeyValueStorage, @unchecked Sendable {
    private var values: [String: String] = [:]
    private let lock = NSLock()
    public init() {}
    public func get(_ key: String) -> String? { lock.lock(); defer { lock.unlock() }; return values[key] }
    public func set(_ key: String, _ value: String) { lock.lock(); values[key] = value; lock.unlock() }
    public func remove(_ key: String) { lock.lock(); values[key] = nil; lock.unlock() }
}

/// `UserDefaults`, the default on Apple platforms.
public final class UserDefaultsStorage: KeyValueStorage, @unchecked Sendable {
    private let defaults: UserDefaults
    public init(_ defaults: UserDefaults = .standard) { self.defaults = defaults }
    public func get(_ key: String) -> String? { defaults.string(forKey: key) }
    public func set(_ key: String, _ value: String) { defaults.set(value, forKey: key) }
    public func remove(_ key: String) { defaults.removeObject(forKey: key) }
}
