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
    try await fetchPendingItem(type: "volume", id: volumeID, token: token)
  }

  /// The queue item for one pending record of `type` (for an entry, the volumes using it in
  /// `usedBy`), or `nil` when it is not in the queue.
  func fetchPendingItem(type: String, id: String, token: String) async throws -> PendingItem? {
    try await fetchPendingItems(type: type, ids: [id], token: token)[id]
  }

  /// The queue items of `type` whose record is in `ids`, keyed by record ID. The queue is paged
  /// once for all of them and the walk stops when each is found. `pageTimeout` bounds each page
  /// read, so a long queue gets a budget per page and not one for the whole walk.
  func fetchPendingItems(
    type: String, ids: Set<String>, token: String, pageTimeout: Duration? = nil
  ) async throws -> [String: PendingItem] {
    var found: [String: PendingItem] = [:]
    for page in 0..<pendingLookupPages {
      let start = page * pendingLookupPageSize
      let result: PendingQueuePage
      if let pageTimeout {
        // withTimeout drops a thrown error, so the page read returns it as a value.
        guard
          let read = await withTimeout(
            pageTimeout,
            { () async -> Result<PendingQueuePage, Error> in
              do {
                return .success(
                  try await fetchPendingQueue(
                    type: type, start: start, limit: pendingLookupPageSize, token: token))
              } catch {
                return .failure(error)
              }
            })
        else { throw Abort(.gatewayTimeout, reason: "pending queue page timed out") }
        result = try read.get()
      } else {
        result = try await fetchPendingQueue(
          type: type, start: start, limit: pendingLookupPageSize, token: token)
      }
      for item in result.items where ids.contains(item.record.recordId) {
        found[item.record.recordId] = item
      }
      if found.count == ids.count || (page + 1) * pendingLookupPageSize >= result.total {
        break
      }
    }
    return found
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

extension CatalogAPIClientService {
  /// One page of combined reviews that stopped partway (reviewers only).
  func fetchUnfinishedCombined(start: Int, limit: Int, token: String) async throws
    -> UnfinishedCombinedPage
  {
    try await withSpan("fetch-unfinished-combined") { _ in
      let uri = URI(
        string:
          "\(req.backendConfig.catalogAPIURL)/review-queue/unfinished-combined?start=\(start)&limit=\(limit)"
      )
      let response = try await req.client.get(uri) {
        $0.headers.bearerAuthorization = BearerAuthorization(token: token)
      }
      guard response.status == .ok else {
        throw Abort(response.status, reason: "catalog-api unfinished combined plans failed")
      }
      return try response.content.decode(UnfinishedCombinedPage.self)
    }
  }

  /// Repeats a stored combined decision (the request body is ignored). A transport error
  /// propagates: the plan may have advanced.
  func resumeCombined(_ plan: UnfinishedCombinedPlan, token: String) async throws
    -> UnfinishedOutcome
  {
    try await sendCombined(plan, token: token, span: "resume-combined-plan") { uri, headers in
      try await req.client.post(uri) { $0.headers = headers }
    }
  }

  /// Drops a combined plan that has not passed its commit point.
  func cancelCombined(_ plan: UnfinishedCombinedPlan, token: String) async throws
    -> UnfinishedOutcome
  {
    try await sendCombined(plan, token: token, span: "cancel-combined-plan") { uri, headers in
      try await req.client.delete(uri) { $0.headers = headers }
    }
  }

  private func sendCombined(
    _ plan: UnfinishedCombinedPlan, token: String, span: String,
    _ send: (URI, HTTPHeaders) async throws -> ClientResponse
  ) async throws -> UnfinishedOutcome {
    try await withSpan(span) { _ in
      guard let plural = submissionRoutePlurals[plan.type], isValidRecordID(plan.recordId) else {
        throw Abort(.notFound)
      }
      var headers = HTTPHeaders()
      headers.bearerAuthorization = BearerAuthorization(token: token)
      let response = try await send(
        URI(string: "\(req.backendConfig.catalogAPIURL)/\(plural)/\(plan.recordId)/review"),
        headers)
      var buffer = response.body ?? ByteBuffer()
      let data = buffer.readData(length: buffer.readableBytes) ?? Data()
      return UnfinishedOutcome.classify(status: response.status, body: data)
    }
  }
}

extension CatalogAPIClientService {
  /// The published records of one type with edits waiting, oldest first as catalog-api orders
  /// them (reviewers only). A catalog-api without the list answers 404, which is not a failure.
  func fetchPendingEdits(type: String, start: Int, limit: Int, token: String) async
    -> PendingEditsLoad
  {
    await withSpan("fetch-pending-edits") { _ in
      guard reviewQueueTypes.contains(type) else { return .failed }
      do {
        let response = try await req.client.get(
          URI(
            string:
              "\(req.backendConfig.catalogAPIURL)/review-queue/edits?type=\(type)&start=\(start)&limit=\(limit)"
          )
        ) { $0.headers.bearerAuthorization = BearerAuthorization(token: token) }
        switch response.status {
        case .ok: return .page(try response.content.decode(PendingEditsPage.self))
        case .notFound: return .notAvailable
        case .unauthorized: return .signInRequired
        default: return .failed
        }
      } catch {
        req.logger.warning("fetch-pending-edits: failed: \(error)")
        return .failed
      }
    }
  }
}
