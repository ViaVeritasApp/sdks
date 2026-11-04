/// Where the SDK says what went wrong; errors only, unless the app passes its own.
///
/// Nothing the SDK does after it is made throws into the app: failures land here instead.
public protocol ViaVeritasLogger: Sendable {
    /// What the SDK is doing, for following it closely.
    func debug(_ message: String)
    /// What failed and will be tried again, or was worked around: values not read, events not sent yet.
    func warn(_ message: String)
    /// What failed for good: events the API refused and dropped.
    func error(_ message: String)
}

/// The logger a client uses unless given one: errors printed, prefixed `[viaveritas]`, and nothing else.
public struct QuietLogger: ViaVeritasLogger {
    /// Makes the logger.
    public init() {}
    /// Does nothing.
    public func debug(_ message: String) {}
    /// Does nothing.
    public func warn(_ message: String) {}
    /// Prints `[viaveritas] <message>`.
    public func error(_ message: String) { print("[viaveritas] \(message)") }
}
