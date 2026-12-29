import Foundation
import Tracing
import Vapor

/// One published volume whose title equals the one being typed.
struct TitleMatch: Content, Equatable {
  let title: String
  let url: String
}

struct TitleMatchesResponse: Content {
  let matches: [TitleMatch]
}

/// The most volumes the notice lists.
private let titleMatchLimit = 5

/// A title compared the way the Create-new popups compare names: trimmed, Unicode NFC, lowercase.
func normalizedTitle(_ title: String) -> String {
  title.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
    .lowercased()
}

/// Published volumes titled `title` (after normalization). With systems selected, a volume must
/// share at least one of them; with none selected, any volume with that title matches.
func titleMatches(
  in volumes: [VolumeViewModel], title: String, systemIDs: [String], basePath: String
) -> [TitleMatch] {
  let wanted = normalizedTitle(title)
  guard !wanted.isEmpty else { return [] }
  return volumes.filter { volume in
    normalizedTitle(volume.title) == wanted
      && !volume.isDeleted
      && (systemIDs.isEmpty || !Set(volume.systemIds).isDisjoint(with: systemIDs))
  }
  .prefix(titleMatchLimit)
  .map { TitleMatch(title: $0.title, url: "\(basePath)/volumes/\($0.id)") }
}

extension NewVolumeController {
  /// Backs the new-volume page's duplicate-title notice. Answers 200 with no matches when the
  /// catalog can't be read, so the notice stays hidden instead of the page erroring.
  @Sendable
  func titleMatchesJSON(req: Request) async throws -> TitleMatchesResponse {
    guard let user = await resolveUser(req) else { throw Abort(.unauthorized) }
    guard canEdit(user.roles) else { throw Abort(.forbidden) }
    let title = (try? req.query.get(String.self, at: "title")) ?? ""
    let systemIDs = (try? req.query.get([String].self, at: "system")) ?? []
    guard !normalizedTitle(title).isEmpty else { return TitleMatchesResponse(matches: []) }
    do {
      let page = try await req.catalogAPI.browseVolumes(q: title, tag: nil, page: 1)
      return TitleMatchesResponse(
        matches: titleMatches(
          in: page.items, title: title, systemIDs: systemIDs, basePath: req.basePath))
    } catch {
      req.logger.warning("title-matches: catalog unavailable: \(error)")
      return TitleMatchesResponse(matches: [])
    }
  }
}
