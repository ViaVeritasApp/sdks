import Foundation

/// What `work` answers, or `late` once `seconds` pass first: whichever ends first answers, once, and the other is
/// cancelled. A task `work` waits on is left running.
func within<T: Sendable>(_ seconds: TimeInterval, otherwise late: T, _ work: @escaping @Sendable () async -> T) async -> T {
    await withCheckedContinuation { continuation in
        let gate = Gate(continuation)
        gate.hold(Task { gate.finish(await work()) })
        gate.hold(Task {
            try? await Task.sleep(nanoseconds: nanoseconds(seconds))
            if !Task.isCancelled { gate.finish(late) }
        })
    }
}

func nanoseconds(_ seconds: TimeInterval) -> UInt64 {
    guard seconds.isFinite, seconds > 0 else { return 0 }
    return UInt64(min(seconds, 1e9) * 1_000_000_000)
}

private final class Gate<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?
    private var tasks: [Task<Void, Never>] = []

    init(_ continuation: CheckedContinuation<T, Never>) { self.continuation = continuation }

    func hold(_ task: Task<Void, Never>) {
        let ended = lock.sync { () -> Bool in
            if continuation == nil { return true }
            tasks.append(task)
            return false
        }
        if ended { task.cancel() }
    }

    func finish(_ value: T) {
        let (continuation, tasks) = lock.sync { () -> (CheckedContinuation<T, Never>?, [Task<Void, Never>]) in
            defer { self.continuation = nil; self.tasks = [] }
            return (self.continuation, self.tasks)
        }
        guard let continuation else { return }
        continuation.resume(returning: value)
        tasks.forEach { $0.cancel() }
    }
}
