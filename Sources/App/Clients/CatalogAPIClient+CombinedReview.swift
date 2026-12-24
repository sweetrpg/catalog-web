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
}
