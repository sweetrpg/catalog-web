import CatalogAPIClient
import Vapor

/// One entry version as the revise form needs it.
struct EntityVersionSnapshot: Sendable {
  /// Keyed like the entry's form.
  let values: [String: String]
  /// `nil` when catalog-api does not show it to this caller.
  let submittedBy: String?
  let state: String
}

extension CatalogAPIClientService {
  /// One entry version, or `nil` when there is no such version. catalog-api shows reviewers every
  /// version, so the caller checks the owner. An error propagates.
  func fetchEntityVersionValues(type: String, id: String, version: Int, token: String)
    async throws -> EntityVersionSnapshot?
  {
    func values<T: EntityVersionAttributes>(
      _ path: String, _ map: (T) -> [String: String]
    ) async throws -> EntityVersionSnapshot? {
      let all: [T] = try await fetchEntityVersions(path: path, id: id, token: token)
      return all.first { $0.version == version }.map {
        EntityVersionSnapshot(values: map($0), submittedBy: $0.submittedBy, state: $0.state)
      }
    }
    switch type {
    case "publisher":
      return try await values("/publishers") { (v: PublisherVersionAttributes) in fieldValues(v) }
    case "studio":
      return try await values("/studios") { (v: StudioVersionAttributes) in fieldValues(v) }
    case "person":
      return try await values("/persons") { (v: PersonVersionAttributes) in fieldValues(v) }
    case "license":
      return try await values("/licenses") { (v: LicenseVersionAttributes) in fieldValues(v) }
    default:
      return nil
    }
  }
}

extension CatalogAPIClientService {
  /// Creates a publisher/studio/person/license for a standalone create page. A transport error
  /// leaves the outcome unknown: the request may have landed.
  func createEntityResult(path: String, token: String, fields: [String: String]) async
    -> EntityCreateOutcome
  {
    do {
      let response = try await req.client.post(URI(string: req.backendConfig.catalogAPIURL + path))
      {
        $0.headers.bearerAuthorization = BearerAuthorization(token: token)
        try $0.content.encode(fields, as: .json)
      }
      var buffer = response.body ?? ByteBuffer()
      let data = buffer.readData(length: buffer.readableBytes) ?? Data()
      return EntityCreateOutcome.classify(status: response.status, body: data)
    } catch {
      req.logger.warning("create entity: no answer: \(error)")
      return .failed(.outcomeUnknown)
    }
  }
}
