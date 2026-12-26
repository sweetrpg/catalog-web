import Tracing
import Vapor

extension CatalogAPIClientService {
  private func getJSON<T: Decodable>(_ path: String, as: T.Type, token: String) async throws -> T {
    let response = try await req.client.get(URI(string: req.backendConfig.catalogAPIURL + path)) {
      $0.headers.bearerAuthorization = BearerAuthorization(token: token)
    }
    guard response.status == .ok else { throw Abort(response.status) }
    return try response.content.decode(T.self)
  }

  /// The caller's submission limit and slots in use for each type.
  func fetchMySubmissionCaps(token: String) async throws -> [CapUsage] {
    try await withSpan("fetch-my-submission-caps") { _ in
      try await getJSON("/my-submission-cap", as: CapsResponse.self, token: token).caps
    }
  }

  /// The caller's returned, rejected, withdrawn, and accepted submissions of one type.
  func fetchMyDecided(type: String, start: Int, limit: Int, token: String) async throws
    -> DecidedPage
  {
    try await withSpan("fetch-my-decided") { _ in
      guard reviewQueueTypes.contains(type) else { throw Abort(.badRequest) }
      return try await getJSON(
        "/my-submissions/decided?type=\(type)&start=\(start)&limit=\(limit)", as: DecidedPage.self,
        token: token)
    }
  }

  /// The caller's own pending records of one entity type as picker options, each name followed by
  /// `marker` in parentheses. Never cached: the answer belongs to one user. A slow or failed
  /// read, or an undecodable reply, leaves the picker with published records only. Only the
  /// first `ownPendingLimit` are listed; the rest are logged, since the submission cap keeps a
  /// caller far below it.
  func fetchOwnPendingOptions(
    type: String, token: String, marker: String
  ) async -> [(id: String, name: String)] {
    let page = await withTimeout(req.application.ownPendingTimeout) {
      try await self.fetchPendingQueue(
        type: type, start: 0, limit: ownPendingLimit, token: token, ownOnly: true)
    }
    guard let page else {
      req.logger.warning("own pending \(type) options unavailable")
      return []
    }
    if page.total > page.items.count {
      req.logger.warning(
        "own pending \(type) options truncated",
        metadata: ["total": "\(page.total)", "listed": "\(page.items.count)"])
    }
    return page.items.map { ($0.record.recordId, "\($0.record.displayName) (\(marker))") }
  }

  /// The caller's live volume draft and those that expired in the last 30 days.
  func fetchMyVolumeDrafts(token: String) async throws -> [VolumeDraft] {
    try await withSpan("fetch-my-volume-drafts") { _ in
      try await getJSON("/volume-drafts", as: [VolumeDraft].self, token: token)
    }
  }

  /// Withdraws, pulls back, or resubmits the caller's own submission. A transport error propagates: the
  /// submission may already have changed.
  func submissionAction(
    _ action: SubmissionAction, type: String, recordID: String, version: Int, token: String,
    changes: [String: String] = [:]
  ) async throws -> WithdrawOutcome {
    try await withSpan("submission-\(action.rawValue)") { _ in
      guard let plural = submissionRoutePlurals[type], isValidRecordID(recordID) else {
        return .failed(.notFound)
      }
      let uri = URI(
        string:
          "\(req.backendConfig.catalogAPIURL)/\(plural)/\(recordID)/versions/\(version)/\(action.apiSegment)"
      )
      let response = try await req.client.post(uri) {
        $0.headers.bearerAuthorization = BearerAuthorization(token: token)
        if action == .resubmit, type != "volume" {
          // No changes sends the same fields back to review. A volume's changes are its edit
          // session, which catalog-api reads itself.
          $0.headers.contentType = .json
          $0.body = ByteBuffer(data: (try? JSONEncoder().encode(changes)) ?? Data("{}".utf8))
        }
      }
      return WithdrawOutcome.classify(status: response.status)
    }
  }
}

extension CatalogAPIClientService {
  /// What reading one submission's outcome gave.
  enum OutcomeLoad {
    case outcome(SubmissionOutcome)
    case notFound
    case signInRequired
    case failed
  }

  /// What a review decided for one of the caller's submissions. A transport error propagates.
  func loadSubmissionOutcome(type: String, recordID: String, version: Int, token: String)
    async throws -> OutcomeLoad
  {
    try await withSpan("fetch-submission-outcome") { _ in
      guard let plural = submissionRoutePlurals[type], isValidRecordID(recordID) else {
        return .notFound
      }
      let response = try await req.client.get(
        URI(
          string:
            "\(req.backendConfig.catalogAPIURL)/\(plural)/\(recordID)/versions/\(version)/outcome")
      ) { $0.headers.bearerAuthorization = BearerAuthorization(token: token) }
      switch response.status {
      case .ok:
        guard let outcome = try? response.content.decode(SubmissionOutcome.self) else {
          return .failed
        }
        return .outcome(outcome)
      case .notFound: return .notFound
      case .unauthorized: return .signInRequired
      default: return .failed
      }
    }
  }
}

/// How many of the caller's own pending records a picker lists.
let ownPendingLimit = 50

private struct OwnPendingTimeoutKey: StorageKey {
  typealias Value = Duration
}

extension Application {
  /// How long a page waits for the caller's own pending records before listing published ones
  /// only. A test raises it so a slow runner doesn't flip the result.
  var ownPendingTimeout: Duration {
    get { storage[OwnPendingTimeoutKey.self] ?? .seconds(3) }
    set { storage[OwnPendingTimeoutKey.self] = newValue }
  }
}
