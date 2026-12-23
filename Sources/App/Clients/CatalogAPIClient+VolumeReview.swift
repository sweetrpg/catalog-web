import Tracing
import Vapor

/// Pages of the pending volume list read while looking for one record, and rows per page. The
/// queue is small; catalog-api has no lookup by ID yet.
private let pendingLookupPages = 5
private let pendingLookupPageSize = 100

extension CatalogAPIClientService {
  /// The queue item for one pending volume (its unpublished entries and the pending volumes
  /// using them), or `nil` when it is not in the queue.
  func fetchPendingVolumeItem(volumeID: String, token: String) async throws -> PendingItem? {
    for page in 0..<pendingLookupPages {
      let result = try await fetchPendingQueue(
        type: "volume", start: page * pendingLookupPageSize, limit: pendingLookupPageSize,
        token: token)
      if let item = result.items.first(where: { $0.record.recordId == volumeID }) { return item }
      if (page + 1) * pendingLookupPageSize >= result.total { return nil }
    }
    return nil
  }

  /// Accepts a submitted volume with one decision per entry that has a choice. Repeating the
  /// same request resumes a stored plan. A transport error propagates: the plan may be stored.
  func acceptVolume(
    volumeID: String, version: Int, decisions: [EntryDecision], token: String
  ) async throws -> ReviewOutcome {
    try await withSpan("accept-volume-with-decisions") { _ in
      let uri = URI(
        string: "\(req.backendConfig.catalogAPIURL)/volumes/\(volumeID)/versions/\(version)/accept")
      let response = try await req.client.post(uri) { clientReq in
        clientReq.headers.bearerAuthorization = BearerAuthorization(token: token)
        try clientReq.content.encode(AcceptWithDecisionsBody(decisions: decisions), as: .json)
      }
      var buffer = response.body ?? ByteBuffer()
      let data = buffer.readData(length: buffer.readableBytes) ?? Data()
      return ReviewOutcome.classify(status: response.status, body: data)
    }
  }
}

extension CatalogAPIClientService {
  /// One page of accepts and rejections that stopped partway, oldest first (reviewers only).
  /// How many reviews are unfinished, for the queue's tab row; `nil` when catalog-api does not
  /// answer in time, so the tab shows no count rather than holding the page.
  func unfinishedCount(token: String, limit: Duration = .seconds(3)) async -> Int? {
    await withTimeout(limit) {
      try await self.fetchUnfinishedPlans(start: 0, limit: 1, token: token).total
    }
  }

  func fetchUnfinishedPlans(start: Int, limit: Int, token: String) async throws -> UnfinishedPage {
    try await withSpan("fetch-unfinished-plans") { _ in
      let uri = URI(
        string:
          "\(req.backendConfig.catalogAPIURL)/review-queue/unfinished?start=\(start)&limit=\(limit)"
      )
      let response = try await req.client.get(uri) { clientReq in
        clientReq.headers.bearerAuthorization = BearerAuthorization(token: token)
      }
      guard response.status == .ok else {
        throw Abort(response.status, reason: "catalog-api unfinished plans failed")
      }
      return try response.content.decode(UnfinishedPage.self)
    }
  }

  /// Repeats a stored plan's action with its stored decisions. A transport error propagates: the
  /// plan may have advanced.
  func resumePlan(_ plan: UnfinishedPlan, token: String) async throws -> UnfinishedOutcome {
    try await withSpan("resume-unfinished-plan") { _ in
      let uri = URI(
        string:
          "\(req.backendConfig.catalogAPIURL)/volumes/\(plan.recordId)/versions/\(plan.version)/\(plan.action)"
      )
      let response = try await req.client.post(uri) { clientReq in
        clientReq.headers.bearerAuthorization = BearerAuthorization(token: token)
        try clientReq.content.encode(ResumeBody(plan), as: .json)
      }
      var buffer = response.body ?? ByteBuffer()
      let data = buffer.readData(length: buffer.readableBytes) ?? Data()
      return UnfinishedOutcome.classify(status: response.status, body: data)
    }
  }

  /// Drops a plan that has not passed its commit point.
  func cancelPlan(_ plan: UnfinishedPlan, token: String) async throws -> UnfinishedOutcome {
    try await withSpan("cancel-unfinished-plan") { _ in
      let uri = URI(
        string:
          "\(req.backendConfig.catalogAPIURL)/volumes/\(plan.recordId)/versions/\(plan.version)/\(plan.action)"
      )
      let response = try await req.client.delete(uri) { clientReq in
        clientReq.headers.bearerAuthorization = BearerAuthorization(token: token)
      }
      var buffer = response.body ?? ByteBuffer()
      let data = buffer.readData(length: buffer.readableBytes) ?? Data()
      return UnfinishedOutcome.classify(status: response.status, body: data)
    }
  }
}

extension CatalogAPIClientService {
  /// Rejects a submitted volume with a mode and a decision per new entry. Repeating the same
  /// request resumes a stored plan. A transport error propagates: the plan may be stored.
  func rejectVolume(
    volumeID: String, version: Int, body: RejectVolumeBody, token: String
  ) async throws -> ReviewOutcome {
    try await withSpan("reject-volume-with-decisions") { _ in
      let uri = URI(
        string: "\(req.backendConfig.catalogAPIURL)/volumes/\(volumeID)/versions/\(version)/reject")
      let response = try await req.client.post(uri) { clientReq in
        clientReq.headers.bearerAuthorization = BearerAuthorization(token: token)
        try clientReq.content.encode(body, as: .json)
      }
      var buffer = response.body ?? ByteBuffer()
      let data = buffer.readData(length: buffer.readableBytes) ?? Data()
      return ReviewOutcome.classify(status: response.status, body: data)
    }
  }
}

extension CatalogAPIClientService {
  /// Whether the volume has a public record: `true` on 200, `false` on 404, `nil` when the answer
  /// is unknown (any other status, or no answer). Only a 404 means "never published".
  func volumeIsPublished(id: String) async -> Bool? {
    let uri = URI(string: req.backendConfig.catalogAPIURL + "/volumes/\(id)")
    guard let response = try? await req.client.get(uri) else { return nil }
    switch response.status {
    case .ok: return true
    case .notFound: return false
    default: return nil
    }
  }
}
