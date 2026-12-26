import CatalogAPIClient
import Vapor

extension CatalogAPIClientService {
  /// The field values of one entry version of the caller's, keyed like the entry's form, or `nil`
  /// when there is no such version. An error propagates.
  func fetchEntityVersionValues(type: String, id: String, version: Int, token: String)
    async throws -> [String: String]?
  {
    func values<T: EntityVersionAttributes>(
      _ path: String, _ map: (T) -> [String: String]
    ) async throws -> [String: String]? {
      let all: [T] = try await fetchEntityVersions(path: path, id: id, token: token)
      return all.first { $0.version == version }.map(map)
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
