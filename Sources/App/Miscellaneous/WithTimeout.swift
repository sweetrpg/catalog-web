import NIOConcurrencyHelpers

/// Runs `operation` and returns its value, or `nil` if it throws or takes longer than `limit`.
/// The caller is released at the limit even when the operation can't be cancelled (an HTTP call
/// that ignores cancellation keeps running in the background; its result is dropped), which a
/// task group would not do: it waits for every child before returning. Whichever side finishes
/// first cancels the other, so a finished operation does not leave its timer sleeping.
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
    let tasks = NIOLockedValueBox<[Task<Void, Never>]>([])
    @Sendable func cancelAll() {
      for task in tasks.withLockedValue({ $0 }) { task.cancel() }
    }
    let work = Task {
      finish(try? await operation())
      cancelAll()
    }
    let timer = Task {
      do { try await Task.sleep(for: limit) } catch { return }
      finish(nil)
      cancelAll()
    }
    tasks.withLockedValue { $0 = [work, timer] }
    // Either task may have finished before it was registered above.
    if pending.withLockedValue({ $0 == nil }) { cancelAll() }
  }
}

/// Lets concurrent callers share one in-flight run: while one is running, others await its result
/// instead of starting another. The next call after it finishes starts a new run.
actor SingleFlight<T: Sendable> {
  private var current: Task<T, Never>?

  func run(_ work: @escaping @Sendable () async -> T) async -> T {
    if let current { return await current.value }
    let task = Task { await work() }
    current = task
    let value = await task.value
    current = nil
    return value
  }
}
