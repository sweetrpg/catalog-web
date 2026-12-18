import NIOConcurrencyHelpers

/// Runs `operation` and returns its value, or `nil` if it throws or takes longer than `limit`.
/// The caller is released at the limit even when the operation can't be cancelled (an HTTP call
/// that ignores cancellation keeps running in the background; its result is dropped), which a
/// task group would not do: it waits for every child before returning.
func withTimeout<T: Sendable>(
  _ limit: Duration, _ operation: @escaping @Sendable () async throws -> T
) async -> T? {
  await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
    let pending = NIOLockedValueBox<CheckedContinuation<T?, Never>?>(continuation)
    @Sendable func finish(_ value: T?) {
      let waiting = pending.withLockedValue { box -> CheckedContinuation<T?, Never>? in
        defer { box = nil }
        return box
      }
      waiting?.resume(returning: value)
    }
    let work = Task { finish(try? await operation()) }
    Task {
      try? await Task.sleep(for: limit)
      finish(nil)
      work.cancel()
    }
  }
}
