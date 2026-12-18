import Foundation
import Vapor

/// What the reviewer may do with a new entry when accepting its volume (`POST .../accept`).
/// Values are catalog-api's `decision` strings; the order is the order the form shows them.
let acceptEntryDecisions = ["publish", "leave_out", "reject_return", "reject_remove"]

/// A returned entry stays returned (`leave_out`) or is removed; nothing else applies to it.
let returnedEntryDecisions = ["leave_out", "reject_remove"]

/// Entry states that take a decision. A `published`, `rejected`, `withdrawn`, or deleted entry is
/// shown with its state and never changed.
let decidableEntryStates: Set<String> = ["submitted", "returned"]

struct EntryDecision: Codable, Equatable, Sendable {
  let type: String
  let id: String
  let decision: String
  let comment: String?
}

struct AcceptWithDecisionsBody: Codable, Sendable {
  let decisions: [EntryDecision]
}

/// Why a review action did not complete. Each case has a `volume_review.err_*` string; none
/// carries catalog-api's own message.
enum ReviewFailure: String, Equatable, CaseIterable {
  case decisionsRequired
  case staleReview
  case reviewInProgress
  case forbidden
  case notFound
  case invalidRequest
  case unavailable
  /// The request may have reached catalog-api: the plan may be stored and needs a resume.
  case outcomeUnknown

  var messageKey: String {
    switch self {
    case .decisionsRequired: "volume_review.err_decisions_required"
    case .staleReview: "volume_review.err_stale"
    case .reviewInProgress: "volume_review.err_in_progress"
    case .forbidden: "volume_review.err_forbidden"
    case .notFound: "volume_review.err_not_found"
    case .invalidRequest: "volume_review.err_invalid"
    case .unavailable: "volume_review.err_unavailable"
    case .outcomeUnknown: "volume_review.err_unknown_outcome"
    }
  }
}

enum ReviewOutcome: Equatable {
  case done
  case failed(ReviewFailure)

  /// Reads a `POST .../accept` response: `200` with `{version, state}`, errors `{error, message}`.
  static func classify(status: HTTPStatus, body: Data) -> ReviewOutcome {
    let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    switch status {
    case .ok:
      return .done
    case .unauthorized, .forbidden:
      return .failed(.forbidden)
    case .notFound:
      return .failed(.notFound)
    case .badRequest, .conflict:
      return .failed(failure(forErrorCode: json?["error"] as? String))
    case .gatewayTimeout:
      return .failed(.outcomeUnknown)
    default:
      return .failed(.unavailable)
    }
  }

  private static func failure(forErrorCode code: String?) -> ReviewFailure {
    switch code {
    case "decisions_required": .decisionsRequired
    case "stale_review": .staleReview
    case "review_in_progress": .reviewInProgress
    default: .invalidRequest
    }
  }
}

/// The decision choices an entry's state allows, in display order.
func entryDecisionChoices(forState state: String) -> [String] {
  switch state {
  case "submitted": acceptEntryDecisions
  case "returned": returnedEntryDecisions
  default: []
  }
}

/// Builds the request's decisions from the submitted form. Every entry that has a choice needs
/// one of its allowed values; nothing is preselected, so a missing or unknown value fails the
/// whole form (`nil`) rather than guessing.
func parseEntryDecisions(entries: [PendingReference], form: [String: String]) -> [EntryDecision]? {
  var decisions: [EntryDecision] = []
  for (index, entry) in entries.enumerated() {
    let allowed = entryDecisionChoices(forState: entry.state)
    if allowed.isEmpty { continue }
    guard let choice = form["decision_\(index)"], allowed.contains(choice) else { return nil }
    let comment = form["comment_\(index)"]?.trimmingCharacters(in: .whitespacesAndNewlines)
    decisions.append(
      EntryDecision(
        type: entry.type, id: entry.id, decision: choice,
        comment: (comment ?? "").isEmpty ? nil : comment))
  }
  return decisions
}

struct LeafEntryChoice: Content {
  let value: String
  let label: String
}

struct LeafReviewEntry: Content {
  let index: Int
  let type: String
  let typeLabel: String
  let id: String
  let state: String
  let hasChoices: Bool
  let choices: [LeafEntryChoice]
  let usedBy: [LeafPendingUse]
  let hasUsedBy: Bool
}

struct VolumeReviewContext: Content {
  let volumeID: String
  let version: LeafVersionDetail
  let entries: [LeafReviewEntry]
  let hasEntries: Bool
  let actionURL: String
  let backURL: String
  let errorMessage: String
  let hasError: Bool
  let user: LeafUser?
  let meta: PageMeta
}
