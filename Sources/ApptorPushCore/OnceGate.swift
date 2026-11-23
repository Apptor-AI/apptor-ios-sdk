import Foundation

/// Resumes a continuation once; later results are dropped.
package final class OnceGate<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?
    private var result: T?
    private var done = false

    package init() {}

    package func set(_ continuation: CheckedContinuation<T, Never>) {
        lock.lock()
        if done, let result { lock.unlock(); continuation.resume(returning: result); return }
        self.continuation = continuation
        lock.unlock()
    }

    package func resume(_ value: T) {
        lock.lock()
        guard !done else { lock.unlock(); return }
        done = true
        if let continuation {
            self.continuation = nil
            lock.unlock()
            continuation.resume(returning: value)
        } else {
            result = value
            lock.unlock()
        }
    }
}

/// `work`'s result, or nil when it gives none within `timeout`. The work runs
/// unstructured, so work that ignores cancellation and never returns cannot
/// hold the caller past the timeout.
package func withTimeout<T: Sendable>(
    _ timeout: TimeInterval, _ work: @escaping @Sendable () async -> T?
) async -> T? {
    let gate = OnceGate<T?>()
    return await withCheckedContinuation { continuation in
        gate.set(continuation)
        let task = Task { gate.resume(await work()) }
        Task {
            try? await Task.sleep(nanoseconds: UInt64(max(timeout, 0) * 1_000_000_000))
            gate.resume(nil)
            task.cancel()
        }
    }
}
