import Foundation
import Vapor

/// One type's submission limit and slots in use (`GET /my-submission-cap`).
struct CapUsage: Codable, Equatable, Sendable {
  let type: String
  let limit: Int
  let source: String
  let inUse: Int
}

struct CapsResponse: Codable, Sendable {
  let caps: [CapUsage]
}

/// One of the caller's decided submissions (`GET /my-submissions/decided`): a returned, rejected,
/// withdrawn, or accepted version. A volume or license has a `title`, the other types a `name`.
struct DecidedSubmission: Codable, Equatable, Sendable {
  let recordId: String
  let version: Int
  let title: String?
  let name: String?
  let state: String
  let reviewNote: String?
  let submittedAt: String?
  let reviewedAt: String?

  var displayName: String { title ?? name ?? recordId }
}

struct DecidedPage: Codable, Sendable {
  let items: [DecidedSubmission]
  let total: Int
}

/// A volume draft reservation (`GET /volume-drafts`).
struct VolumeDraft: Codable, Equatable, Sendable {
  let id: String
  let recordId: String
  let expiresAt: String
  let expired: Bool
  /// When the draft's content was last saved; nil until the first save, so a draft with none
  /// has no content to lose. Absent from a catalog-api older than v0.53.0, which reads the same.
  var lastSavedAt: String? = nil
}

struct LeafCap: Content {
  let typeLabel: String
  let inUse: Int
  let limit: Int
  let isFull: Bool
}

/// States a submitter can take out of the queue (`POST .../retract`).
let withdrawableStates: Set<String> = ["submitted", "returned"]

/// What a submitter can do to a submission of theirs. `withdraw` frees its slot; `pullBack` takes
/// it out of the queue while they revise it and keeps the slot (catalog-api withdraws instead
/// while submission gating is off).
enum SubmissionAction: String, CaseIterable, Sendable {
  case withdraw
  case pullBack = "pull-back"
  /// Sends a returned submission back to review unchanged, keeping its slot.
  case resubmit

  /// catalog-api's route segment under `/{plural}/:id/versions/:v/`.
  var apiSegment: String {
    switch self {
    case .withdraw: "retract"
    case .pullBack: "pull-back"
    case .resubmit: "resubmit"
    }
  }
}

/// A returned submission can be resubmitted unchanged for these types; a volume's changes go
/// through its edit session.
let resubmittableTypes: Set<String> = ["publisher", "studio", "person", "license"]

/// States a combined review can leave a submission in; a withdrawal or a waiting submission has
/// no outcome to show.
let outcomeStates: Set<String> = ["returned", "rejected", "live", "partially_accepted"]

/// States a submission can be pulled back from.
let pullBackableStates: Set<String> = ["submitted"]

/// catalog-api's route segment for each record type.
let submissionRoutePlurals = [
  "volume": "volumes", "publisher": "publishers", "studio": "studios", "person": "persons",
  "license": "licenses",
]

/// Why a withdraw did not complete. Each case has a `my_submissions.err_*` string; none carries
/// catalog-api's own message.
enum WithdrawFailure: String, Equatable, CaseIterable {
  case notFound
  case stateChanged
  /// A resubmit refused with 409: the submission is no longer in a state that takes it.
  case alreadyResubmitted
  case invalidRequest
  case forbidden
  /// catalog-api refused before acting (rate limit): nothing changed.
  case tooManyRequests
  /// The request may have reached catalog-api: the submission may already have changed.
  case outcomeUnknown
  /// A draft could not be discarded; it stays listed.
  case draftNotDiscarded
  /// A draft could not be kept; its expiry is unchanged.
  case draftNotKept

  /// 422, because the ingress replaces 400, 401, 403, 404, 409, 413, 500, 502, 503, and 504 with
  /// the generic error page, which would hide the message.
  var httpStatus: HTTPStatus { formErrorStatus }

  var messageKey: String {
    switch self {
    case .notFound: "my_submissions.err_not_found"
    case .stateChanged: "my_submissions.err_state_changed"
    case .alreadyResubmitted: "my_submissions.err_already_resubmitted"
    case .invalidRequest: "my_submissions.err_invalid"
    case .forbidden: "my_submissions.err_forbidden"
    case .tooManyRequests: "my_submissions.err_too_many"
    case .outcomeUnknown: "my_submissions.err_unknown_outcome"
    case .draftNotDiscarded: "my_submissions.err_draft_not_discarded"
    case .draftNotKept: "my_submissions.err_draft_not_kept"
    }
  }
}

/// A record ID as catalog-api issues them. Anything else (a `/`, `.`, or `%` in a path segment)
/// is refused before it can be placed in a backend URL.
func isValidRecordID(_ id: String) -> Bool {
  !id.isEmpty
    && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
}

enum WithdrawOutcome: Equatable {
  case done
  /// The token is no longer accepted: the caller signs in again.
  case signInRequired
  case failed(WithdrawFailure)

  /// Reads a retract, pull-back, or resubmit response: `200` (retract, pull-back) or `202`
  /// (resubmit) is done.
  static func classify(status: HTTPStatus) -> WithdrawOutcome {
    switch status {
    case .ok, .accepted: .done
    case .unauthorized: .signInRequired
    case .forbidden: .failed(.forbidden)
    case .notFound: .failed(.notFound)
    case .conflict: .failed(.stateChanged)
    case .badRequest: .failed(.invalidRequest)
    case .tooManyRequests: .failed(.tooManyRequests)
    // A 5xx can follow a retract that was applied, so it is not "nothing changed".
    default: .failed(.outcomeUnknown)
    }
  }
}

struct LeafOwnSubmission: Content {
  let title: String
  let url: String
  let hasURL: Bool
  let canWithdraw: Bool
  let withdrawURL: String
  let canPullBack: Bool
  let pullBackURL: String
  let pullBackDialogID: String
  let canResubmit: Bool
  let resubmitURL: String
  /// A returned submission is revised on a form that resubmits it: a volume on its edit page, an
  /// entry on its own revise page.
  let canEditResubmit: Bool
  let editResubmitURL: String
  let dialogID: String
  /// Pending volumes that use this entry; withdrawing it leaves them without it. Only a count,
  /// since the titles may belong to other submitters.
  let usedByTotal: Int
  let hasUsedBy: Bool
  /// A pending entry no pending volume uses (a volume that was never submitted or was withdrawn).
  let isUnused: Bool
  /// Decided submissions link to what the review did with them.
  let hasOutcome: Bool
  let outcomeURL: String
  let stateLabel: String
  let submittedOn: String
  let note: String
  let hasNote: Bool
}

struct LeafDraft: Content {
  let url: String
  let title: String
  let expiresOn: String
  let expired: Bool
  /// A saved draft whose content is gone: offered Discard and Start again, not Continue.
  let lost: Bool
  let discardURL: String
  let dialogID: String
}

/// A section's rows, or the fact that they could not be loaded. Every section loads on its own so
/// one failed call leaves the rest of the page usable.
struct LeafSubmissionSection: Content {
  let items: [LeafOwnSubmission]
  let hasItems: Bool
  let loadFailed: Bool
}

struct MySubmissionsContext: Content {
  let type: String
  let typeLabel: String
  let tabs: [LeafQueueTab]
  let caps: [LeafCap]
  let hasCaps: Bool
  let capsFailed: Bool
  let open: LeafSubmissionSection
  let decided: LeafSubmissionSection
  let drafts: [LeafDraft]
  let hasDrafts: Bool
  let draftsFailed: Bool
  /// The edit-session store did not answer, so no draft's content could be checked.
  let draftsUnavailable: Bool
  let newVolumeURL: String
  let errorMessage: String
  let hasError: Bool
  let user: LeafUser?
  let meta: PageMeta
}

/// `2026-12-16T20:01:02Z` as `2026-12-16`.
func dateOnly(_ timestamp: String?) -> String { String((timestamp ?? "").prefix(10)) }

func leafOwnSubmission(
  recordId: String, version: Int, title: String, state: String, submittedAt: String?,
  note: String?, type: String, basePath: String, stateLabel: String, usedByTotal: Int = 0,
  unused: Bool = false
) -> LeafOwnSubmission {
  let url = type == "volume" ? "\(basePath)/volumes/\(recordId)/versions/\(version)" : ""
  let canWithdraw = withdrawableStates.contains(state)
  let canResubmit = state == "returned" && resubmittableTypes.contains(type)
  let canEditResubmit =
    state == "returned" && (type == "volume" || reviseFieldSpecs[type] != nil)
  return LeafOwnSubmission(
    title: title, url: url, hasURL: !url.isEmpty, canWithdraw: canWithdraw,
    withdrawURL: canWithdraw
      ? "\(basePath)/my-submissions/\(type)/\(recordId)/\(version)/withdraw" : "",
    canPullBack: pullBackableStates.contains(state),
    pullBackURL: pullBackableStates.contains(state)
      ? "\(basePath)/my-submissions/\(type)/\(recordId)/\(version)/pull-back" : "",
    pullBackDialogID: "pull-back-\(recordId)-\(version)",
    canResubmit: canResubmit,
    resubmitURL: canResubmit
      ? "\(basePath)/my-submissions/\(type)/\(recordId)/\(version)/resubmit" : "",
    canEditResubmit: canEditResubmit,
    editResubmitURL: !canEditResubmit
      ? ""
      : type == "volume"
        ? "\(basePath)/volumes/\(recordId)/edit?resubmit=\(version)"
        : "\(basePath)/my-submissions/\(type)/\(recordId)/\(version)/revise",
    dialogID: "withdraw-\(recordId)-\(version)", usedByTotal: usedByTotal,
    hasUsedBy: usedByTotal > 0, isUnused: unused, hasOutcome: outcomeStates.contains(state),
    outcomeURL: "\(basePath)/my-submissions/\(type)/\(recordId)/\(version)/outcome",
    stateLabel: stateLabel,
    submittedOn: dateOnly(submittedAt), note: note ?? "", hasNote: !(note ?? "").isEmpty)
}

/// `GET /<plural>/:id/versions/:version/outcome`: what a review did with one submission. Lists
/// can be null and every field can be missing.
struct SubmissionOutcome: Decodable, Sendable, Equatable {
  let state: String
  let resultingVersion: Int?
  let comment: String?
  let changes: [Change]

  struct Change: Decodable, Sendable, Equatable {
    let field: String
    let key: String?
    let proposed: JSONValue?
    /// `applied`, `replaced`, or `not_applied`.
    let outcome: String
    let result: JSONValue?

    init(from decoder: Decoder) throws {
      let container = try decoder.container(keyedBy: Keys.self)
      field = try container.decodeIfPresent(String.self, forKey: .field) ?? ""
      key = try container.decodeIfPresent(String.self, forKey: .key)
      proposed = try container.decodeIfPresent(JSONValue.self, forKey: .proposed)
      outcome = try container.decodeIfPresent(String.self, forKey: .outcome) ?? ""
      result = try container.decodeIfPresent(JSONValue.self, forKey: .result)
    }

    private enum Keys: String, CodingKey { case field, key, proposed, outcome, result }
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: Keys.self)
    state = try container.decodeIfPresent(String.self, forKey: .state) ?? ""
    resultingVersion = try container.decodeIfPresent(Int.self, forKey: .resultingVersion)
    comment = try container.decodeIfPresent(String.self, forKey: .comment)
    changes = try container.decodeIfPresent([Change].self, forKey: .changes) ?? []
  }

  private enum Keys: String, CodingKey { case state, resultingVersion, comment, changes }
}

struct LeafOutcomeChange: Content {
  let label: String
  let item: String
  let hasItem: Bool
  let proposed: String
  let outcome: String
  let result: String
}

struct SubmissionOutcomeContext: Content {
  let typeLabel: String
  let recordID: String
  let versionLabel: String
  let stateLabel: String
  let hasState: Bool
  let resultingLabel: String
  let resultingURL: String
  let hasResulting: Bool
  let recordURL: String
  let comment: String
  let hasComment: Bool
  let changes: [LeafOutcomeChange]
  let hasChanges: Bool
  /// The route answered but recorded no combined result for this version.
  let isEmpty: Bool
  let loadFailed: Bool
  let backURL: String
  let user: LeafUser
  let meta: PageMeta
}

/// The rows of one submission's outcome page.
func submissionOutcomeContext(
  _ outcome: SubmissionOutcome?, type: String, recordID: String, version: Int, failed: Bool,
  table: [String: String], backURL: String, basePath: String, user: LeafUser, meta: PageMeta
) -> SubmissionOutcomeContext {
  func text(_ key: String, _ fallback: String) -> String { table[key] ?? fallback }
  func item(_ key: String?) -> String { (key ?? "").replacingOccurrences(of: "\u{0}", with: " / ") }
  let state = outcome?.state ?? ""
  let changes = (outcome?.changes ?? []).map { change in
    LeafOutcomeChange(
      label: text("combined_review.field_\(change.field)", change.field),
      item: item(change.key), hasItem: !item(change.key).isEmpty,
      proposed: change.proposed?.text ?? "",
      outcome: text("my_submissions.outcome_\(change.outcome)", change.outcome),
      result: change.result?.text ?? "")
  }
  let comment = outcome?.comment ?? ""
  let recordURL = "\(basePath)/\(submissionRoutePlurals[type] ?? type)/\(recordID)"
  return SubmissionOutcomeContext(
    typeLabel: text("combined_review.type_\(type)", type), recordID: recordID,
    versionLabel: filled(
      text("combined_review.version_label", "Version {version}"), ["version": "\(version)"]),
    stateLabel: text("my_submissions.state_\(state)", state), hasState: !state.isEmpty,
    resultingLabel: outcome?.resultingVersion.map {
      filled(
        text("my_submissions.outcome_resulting", "Resulting version: {version}"),
        ["version": "\($0)"])
    } ?? "",
    resultingURL: outcome?.resultingVersion.map {
      type == "volume" ? "\(recordURL)/versions/\($0)" : recordURL
    } ?? "",
    hasResulting: outcome?.resultingVersion != nil, recordURL: recordURL, comment: comment,
    hasComment: !comment.isEmpty,
    changes: changes, hasChanges: !changes.isEmpty,
    isEmpty: !failed && changes.isEmpty, loadFailed: failed, backURL: backURL, user: user,
    meta: meta)
}
