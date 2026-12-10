import Foundation

/// A value built off the main thread from inputs that keep changing, such as
/// the library from the transcript.
///
/// Builds run one at a time. Each starts from a snapshot taken on the main
/// thread and is published in the order it ran. A change that arrives during
/// a build is picked up by one more build straight after, so the last value
/// published always includes the last change.
@MainActor
final class LatestBuild<Value: Sendable> {
    /// Takes a copy of the inputs on the main thread and returns the work
    /// that builds from it, which runs off the main thread.
    var snapshot: () -> @Sendable () -> Value
    /// Called on the main thread with each value built, in order.
    var publish: (Value) -> Void = { _ in }

    private(set) var value: Value
    private let empty: Value
    /// Changes so far, and the last change the published value includes.
    private var changes = 0
    private var includes = 0
    private var released = false
    private var generation = 0
    private var running: Task<Void, Never>?
    private var waiters: [(needs: Int, done: CheckedContinuation<Value, Never>)] = []

    init(_ initial: Value, snapshot: @escaping () -> @Sendable () -> Value = { { fatalError("No snapshot set") } }) {
        value = initial
        empty = initial
        self.snapshot = snapshot
    }

    /// Something the value is built from changed. When `buildNow` is false,
    /// the change is recorded and built lazily the next time `startIfNeeded()`
    /// or `current()` is called.
    func changed(buildNow: Bool = true) {
        changes += 1
        if buildNow {
            released = false
            start()
        }
    }

    /// Starts a build if changes arrived while background building was paused.
    func startIfNeeded() {
        released = false
        guard includes < changes else { return }
        start()
    }

    /// Drops the cached value when no consumer needs it, marking it dirty so the
    /// next consumer builds fresh and discarding any in-flight build result.
    func release() {
        released = true
        generation += 1
        value = empty
        if includes == changes { changes += 1 }
    }

    /// The value built from everything as it was when this was called,
    /// waiting for a build if anything changed since the last one. Changes
    /// made while it waits don't hold it up, so a stream of them, such as new
    /// lines during a conversation, can't keep it waiting.
    func current() async -> Value {
        released = false
        let needs = changes
        guard includes < needs else { return value }
        start()
        return await withCheckedContinuation { waiters.append((needs, $0)) }
    }

    private func start() {
        guard running == nil else { return }
        running = Task { await run() }
    }

    private func run() async {
        while includes < changes && (!released || !waiters.isEmpty) {
            let target = changes
            let gen = generation
            let build = snapshot()
            let built = await Task.detached(priority: .userInitiated) { build() }.value
            let ready = waiters.filter { $0.needs <= target }
            waiters.removeAll { $0.needs <= target }
            for waiter in ready { waiter.done.resume(returning: built) }
            if generation != gen || released { continue }
            value = built
            includes = target
            publish(built)
        }
        running = nil
    }
}
