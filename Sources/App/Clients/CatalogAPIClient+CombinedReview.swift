import Tracing
import Vapor

extension CatalogAPIClientService {
  /// What reading a combined review gave.
  enum CombinedLoad {
    case view(CombinedReviewView)
    case notFound
    case signInRequired
    /// catalog-api refused or could not answer, or sent something unreadable.
    case failed
  }

  /// Every submitted edit of one published record, as the choices a reviewer makes (reviewers
  /// only). `type` is a record type; anything else, or an ID that isn't catalog-api's shape, is
  /// refused before a URL is built. A transport error propagates.
  func loadCombinedReview(type: String, recordID: String, token: String) async throws
    -> CombinedLoad
  {
    try await withSpan("fetch-combined-review") { _ in
      guard let plural = submissionRoutePlurals[type], isValidRecordID(recordID) else {
        return .notFound
      }
      let response = try await req.client.get(
        URI(string: "\(req.backendConfig.catalogAPIURL)/\(plural)/\(recordID)/review")
      ) {
        $0.headers.bearerAuthorization = BearerAuthorization(token: token)
      }
      switch response.status {
      case .ok:
        do {
          return .view(try response.content.decode(CombinedReviewView.self))
        } catch {
          req.logger.warning("fetch-combined-review: unreadable response: \(error)")
          return .failed
        }
      case .notFound: return .notFound
      case .unauthorized: return .signInRequired
      default: return .failed
      }
    }
  }

  /// The review page's read: anything but a view is an error page.
  func fetchCombinedReview(type: String, recordID: String, token: String) async throws
    -> CombinedReviewView
  {
    switch try await loadCombinedReview(type: type, recordID: recordID, token: token) {
    case .view(let view): return view
    case .notFound: throw Abort(.notFound)
    case .signInRequired: throw Abort(.unauthorized)
    case .failed: throw Abort(.badGateway)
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

  /// What a decision would do, stored nowhere (reviewers only). A transport error propagates.
  func previewCombinedReview(
    type: String, recordID: String, body: CombinedDecisionBody, token: String
  ) async throws -> CombinedPreviewOutcome {
    try await withSpan("preview-combined-review") { _ in
      guard let plural = submissionRoutePlurals[type], isValidRecordID(recordID) else {
        throw Abort(.notFound)
      }
      let response = try await req.client.post(
        URI(string: "\(req.backendConfig.catalogAPIURL)/\(plural)/\(recordID)/review/preview")
      ) {
        $0.headers.bearerAuthorization = BearerAuthorization(token: token)
        try $0.content.encode(body, as: .json)
      }
      var buffer = response.body ?? ByteBuffer()
      let data = buffer.readData(length: buffer.readableBytes) ?? Data()
      return CombinedPreviewOutcome.classify(status: response.status, body: data)
    }
  }
}
