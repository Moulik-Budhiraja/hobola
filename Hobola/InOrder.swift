import Foundation

/// Runs pieces of async work one at a time, in the order they were asked
/// for, on the main thread between their waits. A piece starts only once
/// the one before it has finished, so a slow older piece can never finish
/// after a newer one and overwrite what the newer one did.
@MainActor
final class InOrder {
    private var last: Task<Void, Never>?

    /// Runs `work` after everything asked for before it, and returns once it has finished.
    func run(_ work: @escaping @MainActor () async -> Void) async {
        let previous = last
        let task = Task {
            await previous?.value
            await work()
        }
        last = task
        await task.value
    }
}
