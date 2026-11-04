import Foundation

extension NSLock {
    /// Runs `body` holding the lock: safe from async code, which may not hold one across a suspension.
    @discardableResult
    func sync<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}
