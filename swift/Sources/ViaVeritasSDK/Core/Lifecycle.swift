import Foundation
#if canImport(UIKit) && !os(watchOS)
import UIKit
#endif

/// When the app comes back to the screen (values are read again) and leaves it (events are sent first).
///
/// Passed in through ``ViaVeritasOptions/lifecycle``; ``SystemLifecycle`` is the default.
public protocol Lifecycle: AnyObject {
    /// Listens for the app coming back to the screen.
    ///
    /// - Parameter listener: Called each time it comes back.
    /// - Returns: A closure that stops listening.
    func onForeground(_ listener: @escaping @Sendable () -> Void) -> () -> Void
    /// Listens for the app leaving the screen, when it may be suspended.
    ///
    /// - Parameter listener: Called each time it leaves.
    /// - Returns: A closure that stops listening.
    func onBackground(_ listener: @escaping @Sendable () -> Void) -> () -> Void
}

/// Nothing comes or goes: a server, a test.
public final class NoLifecycle: Lifecycle {
    /// Makes a lifecycle that never calls its listeners.
    public init() {}
    /// Never calls `listener`.
    public func onForeground(_ listener: @escaping @Sendable () -> Void) -> () -> Void { {} }
    /// Never calls `listener`.
    public func onBackground(_ listener: @escaping @Sendable () -> Void) -> () -> Void { {} }
}

/// The app's own: UIKit's foreground and background notifications where there are any (iOS, iPadOS, tvOS, Mac
/// Catalyst); nothing on macOS and watchOS. The client's default.
public final class SystemLifecycle: Lifecycle {
    /// Makes the app's lifecycle.
    public init() {}

    /// Listens for `UIApplication.willEnterForegroundNotification`.
    public func onForeground(_ listener: @escaping @Sendable () -> Void) -> () -> Void {
        #if canImport(UIKit) && !os(watchOS)
        return observe(UIApplication.willEnterForegroundNotification, listener)
        #else
        return {}
        #endif
    }

    /// Listens for `UIApplication.didEnterBackgroundNotification`.
    public func onBackground(_ listener: @escaping @Sendable () -> Void) -> () -> Void {
        #if canImport(UIKit) && !os(watchOS)
        return observe(UIApplication.didEnterBackgroundNotification, listener)
        #else
        return {}
        #endif
    }

    private func observe(_ name: Notification.Name, _ listener: @escaping @Sendable () -> Void) -> () -> Void {
        let token = NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in listener() }
        return { NotificationCenter.default.removeObserver(token) }
    }
}
