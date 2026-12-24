import Foundation
import Vapor

/// What asking catalog-api for a volume draft slot gave (`POST /volume-drafts`).
enum DraftReserve: Equatable {
  /// An editor or admin, or submission gating is off: no slot is held and none is needed.
  case notRequired
  case reserved(id: String)
  case failed(DraftFailure)

  static func classify(status: HTTPStatus, body: Data) -> DraftReserve {
    struct Reply: Decodable {
      let required: Bool?
      let id: String?
    }
    let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    switch status {
    case .ok:
      let reply = try? JSONDecoder().decode(Reply.self, from: body)
      guard reply?.required == true else { return .notRequired }
      // A slot is required but its id is missing or not an id this app would put in a URL: it
      // cannot be used, renewed, or released, so the draft counts as unavailable.
      guard let id = reply?.id, isValidRecordID(id) else { return .failed(.unavailable) }
      return .reserved(id: id)
    case .unauthorized: return .failed(.signInRequired)
    case .notFound: return .failed(.notFound)
    case .conflict:
      return .failed(json?["error"] as? String == "draft_exists" ? .exists : .unavailable)
    case .badRequest:
      return .failed(
        json?["error"] as? String == "submission_cap_reached" ? .capReached : .unavailable)
    default: return .failed(.unavailable)
    }
  }
}

/// Why a draft slot could not be had. Each case but the first two has a `draft.err_*` string.
enum DraftFailure: String, Equatable, CaseIterable {
  case signInRequired
  /// The volume being edited is gone.
  case notFound
  /// The caller already has a draft of another volume.
  case exists
  /// Every submission slot is in use.
  case capReached
  /// catalog-api could not be reached or refused for a reason the page does not name.
  case unavailable

  var messageKey: String { "draft.err_\(rawValue)" }
}

struct DraftUnavailableContext: Content {
  let message: String
  let myURL: String
  let backURL: String
  let user: LeafUser
  let meta: PageMeta
}

/// The page shown instead of the form when a saved draft's content is gone.
struct DraftLostContext: Content {
  let message: String
  let discardURL: String
  /// Where Start again returns to after discarding: the entry page, which then reserves afresh.
  let returnTo: String
  let myURL: String
  let user: LeafUser
  let meta: PageMeta
}
