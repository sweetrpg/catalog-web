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
  /// Left out when there are none: a volume with no new entries is a plain accept.
  let decisions: [EntryDecision]?

  init(decisions: [EntryDecision]) { self.decisions = decisions.isEmpty ? nil : decisions }
}

/// Why a review action did not complete. Each case has a `volume_review.err_*` string; none
/// carries catalog-api's own message.
enum ReviewFailure: String, Equatable, CaseIterable {
  case decisionsRequired
  case staleReview
  case reviewInProgress
  /// "Return for changes" while submission gating is off (`400 not_enabled`).
  case returnNotEnabled
  case forbidden
  case notFound
  case invalidRequest
  case unavailable
  /// The request may have reached catalog-api: the plan may be stored and needs a resume.
  case outcomeUnknown

  /// The status the form is re-rendered with. The ingress replaces 400, 401, 403, 404, 409, 413,
  /// 500, 502, 503, and 504 with the generic error page, which would hide the message and the
  /// reviewer's choices, so every re-render uses 422.
  var httpStatus: HTTPStatus { .unprocessableEntity }

  var messageKey: String {
    switch self {
    case .decisionsRequired: "volume_review.err_decisions_required"
    case .staleReview: "volume_review.err_stale"
    case .reviewInProgress: "volume_review.err_in_progress"
    case .returnNotEnabled: "volume_review.err_return_not_enabled"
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
    case "not_enabled": .returnNotEnabled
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

/// The form-field suffix that identifies an entry: its type and ID, never its position, so a
/// reference list that changes between render and submit cannot move a choice to another entry.
func entryFieldKey(_ entry: PendingReference) -> String { "\(entry.type)_\(entry.id)" }

/// What a submitted review form amounts to against the entries that need a choice now.
enum ParsedDecisions: Equatable {
  case decisions([EntryDecision])
  /// The form covers a different set of entries than the ones with a choice now: nothing is sent.
  case stale
  /// The same entries, but one has no choice or an unknown one. Nothing is preselected.
  case incomplete
}

/// Builds the request's decisions from the submitted form. Each rendered entry posts an
/// `entry_<type>_<id>` marker; the set of markers must equal the entries that have a choice now.
func parseEntryDecisions(entries: [PendingReference], form: [String: String]) -> ParsedDecisions {
  let decidable = entries.filter { !entryDecisionChoices(forState: $0.state).isEmpty }
  let submitted = Set(form.keys.filter { $0.hasPrefix("entry_") }.map { String($0.dropFirst(6)) })
  guard submitted == Set(decidable.map(entryFieldKey)) else { return .stale }
  var decisions: [EntryDecision] = []
  for entry in decidable {
    let key = entryFieldKey(entry)
    guard let choice = form["decision_\(key)"],
      entryDecisionChoices(forState: entry.state).contains(choice)
    else { return .incomplete }
    let comment = form["comment_\(key)"]?.trimmingCharacters(in: .whitespacesAndNewlines)
    decisions.append(
      EntryDecision(
        type: entry.type, id: entry.id, decision: choice,
        comment: (comment ?? "").isEmpty ? nil : comment))
  }
  return .decisions(decisions)
}

struct LeafEntryChoice: Content {
  let value: String
  let label: String
  let isSelected: Bool
}

struct LeafReviewEntry: Content {
  let key: String
  let type: String
  let typeLabel: String
  let id: String
  let state: String
  let hasChoices: Bool
  let choices: [LeafEntryChoice]
  let comment: String
  let usedBy: [LeafPendingUse]
  let hasUsedBy: Bool
  /// Users past the ones listed.
  var usedByMore = 0
  /// "and 3 more".
  var usedByMoreText = ""
}

struct VolumeReviewContext: Content {
  let volumeID: String
  let version: LeafVersionDetail
  let entries: [LeafReviewEntry]
  let hasEntries: Bool
  let actionURL: String
  let rejectURL: String
  let backURL: String
  let submitter: String
  let submitterTitle: String
  let hasSubmitter: Bool
  let errorMessage: String
  let hasError: Bool
  let user: LeafUser?
  let meta: PageMeta
}
