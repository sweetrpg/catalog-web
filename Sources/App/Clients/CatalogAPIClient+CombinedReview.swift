import Tracing
import Vapor

extension CatalogAPIClientService {
  /// Every submitted edit of one published record, as the choices a reviewer makes (reviewers
  /// only). `type` is a record type; anything else, or an ID that isn't catalog-api's shape, is
  /// refused before a URL is built.
  func fetchCombinedReview(type: String, recordID: String, token: String) async throws
    -> CombinedReviewView
  {
    try await withSpan("fetch-combined-review") { _ in
      guard let plural = submissionRoutePlurals[type], isValidRecordID(recordID) else {
        throw Abort(.notFound)
      }
      let response = try await req.client.get(
        URI(string: "\(req.backendConfig.catalogAPIURL)/\(plural)/\(recordID)/review")
      ) {
        $0.headers.bearerAuthorization = BearerAuthorization(token: token)
      }
      guard response.status == .ok else {
        throw Abort(response.status == .notFound ? .notFound : .badGateway)
      }
      do {
        return try response.content.decode(CombinedReviewView.self)
      } catch {
        req.logger.warning("fetch-combined-review: unreadable response: \(error)")
        throw Abort(.badGateway)
      }
    }
  }

  /// Decides every submitted edit of a record at once, or resumes a stored decision (reviewers
  /// only). A transport error propagates: the plan may be stored.
  func decideCombinedReview(
    type: String, recordID: String, body: CombinedDecisionBody, token: String
  ) async throws -> CombinedOutcome {
    try await withSpan("decide-combined-review") { _ in
      guard let plural = submissionRoutePlurals[type], isValidRecordID(recordID) else {
        throw Abort(.notFound)
      }
      let response = try await req.client.post(
        URI(string: "\(req.backendConfig.catalogAPIURL)/\(plural)/\(recordID)/review")
      ) {
        $0.headers.bearerAuthorization = BearerAuthorization(token: token)
        try $0.content.encode(body, as: .json)
      }
      var buffer = response.body ?? ByteBuffer()
      let data = buffer.readData(length: buffer.readableBytes) ?? Data()
      return CombinedOutcome.classify(status: response.status, body: data)
    }
  }
}
