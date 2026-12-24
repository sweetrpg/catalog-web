import Tracing
import Vapor

extension CatalogAPIClientService {
  /// Asks for the caller's draft slot for `recordID` (a volume ID, or `new`). Asking again for
  /// the same record returns the same reservation. A transport error propagates.
  func reserveVolumeDraft(recordID: String, revisesVersion: Int? = nil, token: String)
    async throws -> DraftReserve
  {
    try await withSpan("reserve-volume-draft") { _ in
      guard recordID == newVolumeRecordID || isValidRecordID(recordID) else {
        return .failed(.notFound)
      }
      struct Body: Content {
        let recordId: String
        /// The caller's returned version this draft revises; it shares that submission's slot.
        let revisesVersion: Int?
      }
      let response = try await req.client.post(
        URI(string: "\(req.backendConfig.catalogAPIURL)/volume-drafts")
      ) {
        $0.headers.bearerAuthorization = BearerAuthorization(token: token)
        try $0.content.encode(Body(recordId: recordID, revisesVersion: revisesVersion), as: .json)
      }
      var buffer = response.body ?? ByteBuffer()
      let data = buffer.readData(length: buffer.readableBytes) ?? Data()
      return DraftReserve.classify(status: response.status, body: data)
    }
  }

  /// Gives a reservation back. Best effort: a failure only means the draft lives out its expiry,
  /// and it stays listed on My submissions where it can be discarded.
  func releaseVolumeDraft(id: String, token: String) async {
    guard isValidRecordID(id) else { return }
    await withSpan("release-volume-draft") { _ in
      do {
        _ = try await req.client.delete(
          URI(string: "\(req.backendConfig.catalogAPIURL)/volume-drafts/\(id)")
        ) { $0.headers.bearerAuthorization = BearerAuthorization(token: token) }
      } catch {
        req.logger.warning("release-volume-draft: failed", metadata: ["draftID": "\(id)"])
      }
    }
  }

  /// Restarts a draft's expiry. Best effort: a save must never fail because the renewal did, so
  /// every failure is only logged. Returns whether catalog-api renewed it.
  @discardableResult
  func renewVolumeDraft(id: String, token: String) async -> Bool {
    guard isValidRecordID(id) else { return false }
    return await withSpan("renew-volume-draft") { _ in
      do {
        let response = try await req.client.put(
          URI(string: "\(req.backendConfig.catalogAPIURL)/volume-drafts/\(id)/renew")
        ) { $0.headers.bearerAuthorization = BearerAuthorization(token: token) }
        if response.status != .ok {
          req.logger.warning(
            "renew-volume-draft: refused",
            metadata: ["draftID": "\(id)", "status": "\(response.status.code)"])
        }
        return response.status == .ok
      } catch {
        req.logger.warning("renew-volume-draft: failed", metadata: ["draftID": "\(id)"])
        return false
      }
    }
  }

  /// Discards a draft the caller chose to drop. A draft that is already gone counts as
  /// discarded (catalog-api answers 204); `false` means it may still be listed.
  func discardVolumeDraft(id: String, token: String) async -> Bool {
    guard isValidRecordID(id) else { return false }
    return await withSpan("discard-volume-draft") { _ in
      do {
        let response = try await req.client.delete(
          URI(string: "\(req.backendConfig.catalogAPIURL)/volume-drafts/\(id)")
        ) { $0.headers.bearerAuthorization = BearerAuthorization(token: token) }
        return (200..<300).contains(response.status.code)
      } catch {
        req.logger.warning("discard-volume-draft: failed", metadata: ["draftID": "\(id)"])
        return false
      }
    }
  }
}
