/// Where the SDK says what went wrong; errors only, unless the app passes its own.
public protocol ViaVeritasLogger: Sendable {
    func debug(_ message: String)
    func warn(_ message: String)
    func error(_ message: String)
}

public struct QuietLogger: ViaVeritasLogger {
    public init() {}
    public func debug(_ message: String) {}
    public func warn(_ message: String) {}
    public func error(_ message: String) { print("[viaveritas] \(message)") }
}
