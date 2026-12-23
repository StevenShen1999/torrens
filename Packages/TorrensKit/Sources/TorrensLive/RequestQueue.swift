/// Runs operations one at a time, in the order they were asked for.
///
/// The backend refuses a request that arrives while another is running, so
/// every request of a `LiveClient` goes through one of these.
actor RequestQueue {
    private var isBusy = false
    private var waiters: [(id: Int, continuation: CheckedContinuation<Void, any Error>)] = []
    private var nextID = 0

    /// How many callers are waiting for their turn.
    var waiting: Int { waiters.count }

    /// Runs `operation` once everything asked for earlier has finished.
    ///
    /// - Throws: What `operation` throws, or `CancellationError` when the
    ///   caller is cancelled while it waits. A cancelled caller gives up its
    ///   place, so the others are not held up.
    func run<Value: Sendable>(_ operation: @Sendable () async throws -> Value) async throws -> Value {
        try await enter()
        defer { leave() }
        return try await operation()
    }

    private func enter() async throws {
        try Task.checkCancellation()
        guard isBusy else {
            isBusy = true
            return
        }
        let id = nextID
        nextID += 1
        try await withTaskCancellationHandler {
            try await wait(as: id)
        } onCancel: {
            Task { await self.abandon(id) }
        }
    }

    private func wait(as id: Int) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            if Task.isCancelled {
                continuation.resume(throwing: CancellationError())
            } else {
                waiters.append((id: id, continuation: continuation))
            }
        }
    }

    /// Hands the turn to the caller that has waited longest.
    private func leave() {
        if waiters.isEmpty {
            isBusy = false
        } else {
            waiters.removeFirst().continuation.resume()
        }
    }

    private func abandon(_ id: Int) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }
}
