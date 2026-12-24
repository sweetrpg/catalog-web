import Foundation
import NIOConcurrencyHelpers
import Vapor

/// Restarts a draft slot's expiry after a save, off the request: a save never waits for it and a
/// renewal that hangs or fails changes nothing for the user. Nothing here holds a `Request`; the
/// work uses the application's long-lived client and logger. One renewal per draft is sent in
/// each interval, since a form autosaves on every field change and the slot lasts days.
final class DraftRenewals: Sendable {
  /// Seconds between renewals of one draft.
  static let interval: TimeInterval = 600
  /// How long a renewal may take by default before it is given up on.
  static let defaultTimeout: Duration = .seconds(3)

  /// How long a renewal may take before it is given up on. Tests on a loaded machine lengthen it
  /// so a slow connect is not mistaken for a hung renewal.
  let timeout: Duration

  init(timeout: Duration = DraftRenewals.defaultTimeout) {
    self.timeout = timeout
  }

  private struct State {
    var lastStarted: [String: Date] = [:]
    var pending: [UUID: Task<Void, Never>] = [:]
  }

  private let state = NIOLockedValueBox(State())

  /// Starts a renewal of `draftID` unless one was started in the last `interval`. A renewal that
  /// does not succeed clears that, so the next save tries again.
  func renew(
    draftID: String, token: String, client: Client, baseURL: String, logger: Logger,
    now: Date = Date()
  ) {
    guard isValidRecordID(draftID) else { return }
    // The check, the throttle entry, and the task's registration share one lock, and the task
    // removes itself under that lock, so it cannot finish before it is registered.
    state.withLockedValue { state in
      state.lastStarted = state.lastStarted.filter {
        now.timeIntervalSince($0.value) < Self.interval
      }
      guard state.lastStarted[draftID] == nil else { return }
      state.lastStarted[draftID] = now
      let id = UUID()
      state.pending[id] = Task { [self] in
        let renewed =
          await withTimeout(timeout) {
            let response = try await client.put(
              URI(string: "\(baseURL)/volume-drafts/\(draftID)/renew")
            ) { $0.headers.bearerAuthorization = BearerAuthorization(token: token) }
            return response.status == .ok
          } ?? false
        if !renewed {
          logger.warning("renew-volume-draft: not renewed", metadata: ["draftID": "\(draftID)"])
        }
        self.state.withLockedValue { state in
          if !renewed { state.lastStarted[draftID] = nil }
          state.pending[id] = nil
        }
      }
    }
  }

  /// Waits for every renewal in flight. Tests use this; the app never needs to.
  func drain() async {
    let tasks = state.withLockedValue { Array($0.pending.values) }
    for task in tasks { await task.value }
  }
}

extension Application {
  private struct DraftRenewalsKey: StorageKey {
    typealias Value = DraftRenewals
  }

  var draftRenewals: DraftRenewals {
    get {
      if let existing = storage[DraftRenewalsKey.self] { return existing }
      let created = DraftRenewals()
      storage[DraftRenewalsKey.self] = created
      return created
    }
    set { storage[DraftRenewalsKey.self] = newValue }
  }
}
