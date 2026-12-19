import Foundation
import Vapor

/// A decision as catalog-api stores it on an unfinished plan.
struct StoredDecision: Codable, Equatable, Sendable {
  let entryType: String
  let entryId: String
  let decision: String
  let comment: String?

  enum CodingKeys: String, CodingKey {
    case entryType = "entry_type"
    case entryId = "entry_id"
    case decision, comment
  }
}

/// An accept or rejection of a volume that stopped partway (`GET /review-queue/unfinished`).
struct UnfinishedPlan: Codable, Equatable, Sendable {
  let recordId: String
  let version: Int
  let state: String
  /// `accept` or `reject`; resuming repeats this action.
  let action: String
  let mode: String?
  let note: String?
  let startedBy: String
  let decisions: [StoredDecision]
  let canCancel: Bool

  enum CodingKeys: String, CodingKey {
    case recordId = "record_id"
    case version, state, action, mode, note
    case startedBy = "started_by"
    case decisions
    case canCancel = "can_cancel"
  }

  var isRejection: Bool { action == "reject" }
}

struct UnfinishedPage: Codable, Sendable {
  let items: [UnfinishedPlan]
  let total: Int
}

/// The request that repeats a stored plan. Nil fields are left out: an accept sends only its
/// decisions, a rejection also its mode and note.
struct ResumeBody: Codable, Equatable, Sendable {
  let mode: String?
  let note: String?
  let decisions: [EntryDecision]

  init(_ plan: UnfinishedPlan) {
    mode = plan.isRejection ? plan.mode : nil
    note = plan.isRejection ? plan.note.flatMap { $0.isEmpty ? nil : $0 } : nil
    decisions = plan.decisions.map {
      EntryDecision(
        type: $0.entryType, id: $0.entryId, decision: $0.decision,
        comment: ($0.comment ?? "").isEmpty ? nil : $0.comment)
    }
  }
}

/// Why resuming or cancelling a plan did not complete. Each case has an `unfinished.err_*` string.
enum UnfinishedFailure: String, Equatable, CaseIterable {
  /// The plan is gone: someone finished or cancelled it.
  case notFound
  /// Past the commit point; it can only be completed.
  case cannotCancel
  case inProgress
  case forbidden
  case unavailable
  /// The request may have reached catalog-api: look at the list again before repeating it.
  case outcomeUnknown

  var messageKey: String {
    switch self {
    case .notFound: "unfinished.err_not_found"
    case .cannotCancel: "unfinished.err_cannot_cancel"
    case .inProgress: "unfinished.err_in_progress"
    case .forbidden: "unfinished.err_forbidden"
    case .unavailable: "unfinished.err_unavailable"
    case .outcomeUnknown: "unfinished.err_unknown_outcome"
    }
  }

  /// The ingress replaces most error statuses with its own page, so the list re-renders with 422.
  var httpStatus: HTTPStatus { formErrorStatus }
}

enum UnfinishedOutcome: Equatable {
  case done
  case failed(UnfinishedFailure)

  /// Reads the response to a resume (`200`) or a cancel (`200` or `204`). Errors are
  /// `{error, message}`.
  static func classify(status: HTTPStatus, body: Data) -> UnfinishedOutcome {
    let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    switch status {
    case .ok, .noContent: return .done
    case .unauthorized, .forbidden: return .failed(.forbidden)
    case .notFound: return .failed(.notFound)
    case .conflict:
      switch json?["error"] as? String {
      case "cannot_cancel": return .failed(.cannotCancel)
      default: return .failed(.inProgress)
      }
    case .gatewayTimeout: return .failed(.outcomeUnknown)
    default: return .failed(.unavailable)
    }
  }
}

struct LeafUnfinishedPlan: Content {
  let title: String
  let volumeID: String
  let version: Int
  let actionLabel: String
  let startedBy: String
  let entryCount: Int
  let canCancel: Bool
  let resumeURL: String
  let cancelURL: String
  let reviewURL: String
}

struct UnfinishedContext: Content {
  let plans: [LeafUnfinishedPlan]
  let hasPlans: Bool
  let loadFailed: Bool
  let errorMessage: String
  let hasError: Bool
  let retryURL: String
  let backURL: String
  let user: LeafUser?
  let meta: PageMeta
}
