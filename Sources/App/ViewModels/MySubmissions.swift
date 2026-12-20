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
}

struct LeafCap: Content {
  let typeLabel: String
  let inUse: Int
  let limit: Int
  let isFull: Bool
}

struct LeafOwnSubmission: Content {
  let title: String
  let url: String
  let hasURL: Bool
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
}

/// A section's rows, or the fact that they could not be loaded. Every section loads on its own so
/// one failed call leaves the rest of the page usable.
struct LeafSubmissionSection: Content {
  let items: [LeafOwnSubmission]
  let hasItems: Bool
  let loadFailed: Bool
  let total: Int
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
  let newVolumeURL: String
  let user: LeafUser?
  let meta: PageMeta
}

/// `2026-12-16T20:01:02Z` as `2026-12-16`.
func dateOnly(_ timestamp: String?) -> String { String((timestamp ?? "").prefix(10)) }

func leafOwnSubmission(
  recordId: String, version: Int, title: String, state: String, submittedAt: String?,
  note: String?, type: String, basePath: String, stateLabel: String
) -> LeafOwnSubmission {
  let url = type == "volume" ? "\(basePath)/volumes/\(recordId)/versions/\(version)" : ""
  return LeafOwnSubmission(
    title: title, url: url, hasURL: !url.isEmpty, stateLabel: stateLabel,
    submittedOn: dateOnly(submittedAt), note: note ?? "", hasNote: !(note ?? "").isEmpty)
}
