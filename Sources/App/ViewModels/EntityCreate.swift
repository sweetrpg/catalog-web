import Foundation
import Vapor

private struct EntityCreateTimeoutKey: StorageKey {
  typealias Value = Duration
}

extension Application {
  /// How long a standalone create page waits for catalog-api before saying the outcome is
  /// unknown. A test raises it so a slow runner doesn't flip the result.
  var entityCreateTimeout: Duration {
    get { storage[EntityCreateTimeoutKey.self] ?? .seconds(15) }
    set { storage[EntityCreateTimeoutKey.self] = newValue }
  }
}

/// Why a standalone create did not complete. Each case has an `entity_new.err_*` string.
enum EntityCreateFailure: String, Equatable, CaseIterable {
  /// The submitter has too many open submissions of this type.
  case capReached
  case invalidRequest
  case forbidden
  /// The session expired; the page redirects to log in.
  case signInRequired
  case tooManyRequests
  case unavailable
  /// The request may have reached catalog-api: the record may exist.
  case outcomeUnknown

  var messageKey: String {
    switch self {
    case .capReached: "entity_new.err_cap"
    case .invalidRequest: "entity_new.err_invalid"
    case .forbidden: "entity_new.err_forbidden"
    case .signInRequired: "entity_new.err_forbidden"
    case .tooManyRequests: "entity_new.err_too_many"
    case .unavailable: "entity_new.err_unavailable"
    case .outcomeUnknown: "entity_new.err_unknown_outcome"
    }
  }
}

enum EntityCreateOutcome: Equatable {
  /// `201`: live.
  case published(id: String)
  /// `202`: waiting for review.
  case submitted(id: String)
  case failed(EntityCreateFailure)

  /// Reads a `POST /<plural>` response: `201` is JSON:API (`data.id`), `202` a plain `{id}`,
  /// errors `{error, message}`.
  static func classify(status: HTTPStatus, body: Data) -> EntityCreateOutcome {
    let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    switch status {
    case .created:
      guard let id = (json?["data"] as? [String: Any])?["id"] as? String else {
        return .failed(.outcomeUnknown)
      }
      return .published(id: id)
    case .accepted:
      guard let id = json?["id"] as? String else { return .failed(.outcomeUnknown) }
      return .submitted(id: id)
    case .unauthorized:
      return .failed(.signInRequired)
    case .forbidden:
      return .failed(.forbidden)
    case .badRequest where json?["error"] as? String == "submission_cap_reached":
      return .failed(.capReached)
    case .badRequest, .unprocessableEntity:
      return .failed(.invalidRequest)
    case .tooManyRequests:
      return .failed(.tooManyRequests)
    // A 500 (query_failed) can follow a record that was created.
    case .gatewayTimeout, .internalServerError:
      return .failed(.outcomeUnknown)
    default:
      return .failed(.unavailable)
    }
  }
}
