import Tracing
import Vapor

/// `GET /review-queue/pending-count`: new records awaiting review per type, and under `edits`
/// the published records of each type that have submitted edits. Every count is optional so an
/// older catalog-api (no `edits`) or a sparse body reads as zero.
struct PendingCountResponse: Codable, Sendable {
  struct Edits: Codable, Sendable {
    let volume: Int?
    let publisher: Int?
    let studio: Int?
    let person: Int?
    let license: Int?
  }

  let volume: Int?
  let publisher: Int?
  let studio: Int?
  let person: Int?
  let license: Int?
  let edits: Edits?

  /// What each queue tab and the header badge show: a type's new records plus its edited ones,
  /// since the queue page lists both.
  var totals: [String: Int] {
    [
      "volume": (volume ?? 0) + (edits?.volume ?? 0),
      "publisher": (publisher ?? 0) + (edits?.publisher ?? 0),
      "studio": (studio ?? 0) + (edits?.studio ?? 0),
      "person": (person ?? 0) + (edits?.person ?? 0),
      "license": (license ?? 0) + (edits?.license ?? 0),
    ]
  }
}

extension CatalogAPIClientService {
  /// The review totals from one call, or `nil` when catalog-api has no such route (404) so the
  /// caller can count each type's pending list instead. Any other failure throws.
  func fetchPendingCountTotals(token: String) async throws -> [String: Int]? {
    try await withSpan("fetch-pending-count") { _ in
      let response = try await req.client.get(
        URI(string: "\(req.backendConfig.catalogAPIURL)/review-queue/pending-count")
      ) { $0.headers.bearerAuthorization = BearerAuthorization(token: token) }
      if response.status == .notFound { return nil }
      guard response.status == .ok else {
        throw Abort(response.status, reason: "catalog-api pending count failed")
      }
      return try response.content.decode(PendingCountResponse.self).totals
    }
  }
}
