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
    // A rejection's stored plan says `leave_out` where its request says `keep`, and catalog-api
    // refuses `leave_out` on a rejection.
    let rejection = plan.isRejection
    decisions = plan.decisions.map {
      EntryDecision(
        type: $0.entryType, id: $0.entryId,
        decision: rejection && $0.decision == "leave_out" ? "keep" : $0.decision,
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
  /// An entry changed since the plan was stored (`409 stale_review`).
  case staleReview
  /// The stored plan lacks a decision catalog-api needs (`409 decisions_required`).
  case decisionsRequired
  /// Any other refusal.
  case refused
  case forbidden
  case unavailable
  /// The request may have reached catalog-api: look at the list again before repeating it.
  case outcomeUnknown

  var messageKey: String {
    switch self {
    case .notFound: "unfinished.err_not_found"
    case .cannotCancel: "unfinished.err_cannot_cancel"
    case .inProgress: "unfinished.err_in_progress"
    case .staleReview: "unfinished.err_stale"
    case .decisionsRequired: "unfinished.err_decisions_required"
    case .refused: "unfinished.err_refused"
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
  /// The token is no longer accepted: the reviewer signs in again.
  case signInRequired
  case failed(UnfinishedFailure)

  /// Reads the response to a resume (`200`) or a cancel (`200` or `204`). Errors are
  /// `{error, message}`.
  static func classify(status: HTTPStatus, body: Data) -> UnfinishedOutcome {
    let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    switch status {
    case .ok, .noContent: return .done
    case .unauthorized: return .signInRequired
    case .forbidden: return .failed(.forbidden)
    case .notFound: return .failed(.notFound)
    case .conflict, .badRequest:
      switch json?["error"] as? String {
      // The plan finished between the list and the request, so there is nothing to act on.
      case "invalid_request" where status == .badRequest: return .failed(.notFound)
      case "cannot_cancel": return .failed(.cannotCancel)
      case "review_in_progress": return .failed(.inProgress)
      case "stale_review": return .failed(.staleReview)
      case "decisions_required": return .failed(.decisionsRequired)
      default: return .failed(.refused)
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
  let tabs: [LeafQueueTab]
  let plans: [LeafUnfinishedPlan]
  let hasPlans: Bool
  var combined: [LeafUnfinishedCombined] = []
  var hasCombined = false
  var isEmpty = false
  /// The combined list could not be read (other than an older catalog-api without it).
  var combinedLoadFailed = false
  let loadFailed: Bool
  let errorMessage: String
  let hasError: Bool
  let retryURL: String
  let backURL: String
  let user: LeafUser?
  let meta: PageMeta
}

/// A combined review that stopped partway (`GET /review-queue/unfinished-combined`). Resuming
/// repeats the stored decision; cancelling drops one that has not reached its commit point.
struct UnfinishedCombinedPlan: Decodable, Equatable, Sendable {
  let type: String
  let recordId: String
  let startedBy: String
  let startedAt: String?
  let submitted: [Int]
  let canCancel: Bool

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: Keys.self)
    type = try container.decode(String.self, forKey: .type)
    recordId = try container.decode(String.self, forKey: .recordId)
    startedBy = try container.decodeIfPresent(String.self, forKey: .startedBy) ?? ""
    startedAt = try container.decodeIfPresent(String.self, forKey: .startedAt)
    submitted = try container.decodeIfPresent([Int].self, forKey: .submitted) ?? []
    canCancel = try container.decodeIfPresent(Bool.self, forKey: .canCancel) ?? false
  }

  init(
    type: String, recordId: String, startedBy: String = "", startedAt: String? = nil,
    submitted: [Int] = [], canCancel: Bool = false
  ) {
    self.type = type
    self.recordId = recordId
    self.startedBy = startedBy
    self.startedAt = startedAt
    self.submitted = submitted
    self.canCancel = canCancel
  }

  private enum Keys: String, CodingKey {
    case type, submitted
    case recordId = "record_id"
    case startedBy = "started_by"
    case startedAt = "started_at"
    case canCancel = "can_cancel"
  }
}

/// A page of combined plans: `{items, total}`, or a bare list.
struct UnfinishedCombinedPage: Decodable, Sendable {
  let items: [UnfinishedCombinedPlan]
  let total: Int

  init(items: [UnfinishedCombinedPlan]) {
    self.items = items
    total = items.count
  }

  init(from decoder: Decoder) throws {
    if let list = try? [UnfinishedCombinedPlan](from: decoder) {
      items = list
      total = list.count
      return
    }
    let container = try decoder.container(keyedBy: Keys.self)
    let items = try container.decodeIfPresent([UnfinishedCombinedPlan].self, forKey: .items) ?? []
    self.items = items
    total = try container.decodeIfPresent(Int.self, forKey: .total) ?? items.count
  }

  private enum Keys: String, CodingKey { case items, total }
}

struct LeafUnfinishedCombined: Content {
  let typeLabel: String
  let recordID: String
  let startedBy: String
  let startedAt: String
  let hasStartedAt: Bool
  let submissions: String
  let canCancel: Bool
  let resumeURL: String
  let cancelURL: String
  let reviewURL: String
}
