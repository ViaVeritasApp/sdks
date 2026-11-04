import Foundation
#if canImport(UIKit) && !os(watchOS)
import UIKit
#endif

/// When the app comes back to the screen (values are read again) and leaves it (events are sent first).
public protocol Lifecycle: AnyObject {
    func onForeground(_ listener: @escaping @Sendable () -> Void) -> () -> Void
    func onBackground(_ listener: @escaping @Sendable () -> Void) -> () -> Void
}

/// Nothing comes or goes: a server, a test.
public final class NoLifecycle: Lifecycle {
    public init() {}
    public func onForeground(_ listener: @escaping @Sendable () -> Void) -> () -> Void { {} }
    public func onBackground(_ listener: @escaping @Sendable () -> Void) -> () -> Void { {} }
}

/// The app's own: UIKit's foreground and background notifications where there are any.
public final class SystemLifecycle: Lifecycle {
    public init() {}

    public func onForeground(_ listener: @escaping @Sendable () -> Void) -> () -> Void {
        #if canImport(UIKit) && !os(watchOS)
        return observe(UIApplication.willEnterForegroundNotification, listener)
        #else
        return {}
        #endif
    }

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
