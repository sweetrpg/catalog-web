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

  /// Takes the caller's own submission out of the queue. A transport error propagates: the
  /// submission may already be withdrawn.
  func withdrawSubmission(type: String, recordID: String, version: Int, token: String) async throws
    -> WithdrawOutcome
  {
    try await withSpan("withdraw-submission") { _ in
      guard let plural = submissionRoutePlurals[type],
        let id = recordID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)
      else { throw Abort(.badRequest) }
      let uri = URI(
        string: "\(req.backendConfig.catalogAPIURL)/\(plural)/\(id)/versions/\(version)/retract")
      let response = try await req.client.post(uri) {
        $0.headers.bearerAuthorization = BearerAuthorization(token: token)
      }
      return WithdrawOutcome.classify(status: response.status)
    }
  }
}
