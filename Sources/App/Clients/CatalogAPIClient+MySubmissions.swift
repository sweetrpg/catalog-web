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

  /// The caller's live volume draft and those that expired in the last 30 days.
  func fetchMyVolumeDrafts(token: String) async throws -> [VolumeDraft] {
    try await withSpan("fetch-my-volume-drafts") { _ in
      try await getJSON("/volume-drafts", as: [VolumeDraft].self, token: token)
    }
  }

  /// The caller's own pending submissions of one type. `GET /review-queue/pending` lists every
  /// submitter's records for an editor or admin, so the caller's are picked out by `submittedBy`
  /// (a submitter's reply is already their own). Reads at most `pages` pages of `pageSize`, so the
  /// result's `total` counts only what was scanned and must not be shown as exact.
  func fetchOwnPending(
    type: String, subject: String, token: String, limit: Int, pageSize: Int = 100, pages: Int = 5
  ) async throws -> PendingQueuePage {
    try await withSpan("fetch-own-pending") { _ in
      var own: [PendingItem] = []
      for page in 0..<pages {
        let result = try await fetchPendingQueue(
          type: type, start: page * pageSize, limit: pageSize, token: token)
        own += ownPending(result.items, subject: subject)
        if own.count >= limit || (page + 1) * pageSize >= result.total { break }
      }
      return PendingQueuePage(items: Array(own.prefix(limit)), total: own.count)
    }
  }
}

/// The items submitted by `subject`.
func ownPending(_ items: [PendingItem], subject: String) -> [PendingItem] {
  items.filter { $0.record.submittedBy == subject }
}
