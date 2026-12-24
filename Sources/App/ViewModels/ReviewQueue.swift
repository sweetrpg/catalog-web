import Vapor

/// The record types catalog-api lists in `GET /review-queue/pending`, in the order the page's tabs
/// show them.
let reviewQueueTypes = ["volume", "publisher", "studio", "person", "license"]

/// A pending record as the review queue serializes it: a volume or entity version. A volume has a
/// `title`, the entity types a `name` (a license, its title in `title`).
struct PendingRecord: Codable, Sendable {
  let recordId: String
  let version: Int
  let title: String?
  let name: String?
  let submittedBy: String?
  /// The submitter's name, for reviewers (catalog-api adds it to pending items).
  let submittedByName: String?
  let submittedAt: String?

  var displayName: String { title ?? name ?? recordId }
}

/// An unpublished link of a pending volume.
struct PendingReference: Codable, Sendable {
  let type: String
  let id: String
  let state: String
}

/// A pending volume that uses a pending entry.
struct PendingUse: Codable, Sendable {
  let id: String
  let version: Int?
  let title: String
}

/// Another record with the same name as a pending entry (reviewers only).
struct PendingDuplicate: Codable, Sendable {
  let id: String
  let version: Int?
  let name: String
  let state: String?
}

struct PendingItem: Codable, Sendable {
  let record: PendingRecord
  let references: [PendingReference]?
  let usedBy: [PendingUse]?
  let usedByTotal: Int?
  let duplicates: [PendingDuplicate]?
}

struct PendingQueuePage: Codable, Sendable {
  let items: [PendingItem]
  let total: Int
}

/// The pending counts per type summed for the header badge.
func reviewQueueTotal(_ totals: [String: Int]) -> Int {
  reviewQueueTypes.reduce(0) { $0 + (totals[$1] ?? 0) }
}

/// The tab for unfinished reviews, and the key its count has in the totals.
let unfinishedTabType = "unfinished"

/// The review queue's tab row: one tab per record type, then the unfinished reviews as a peer,
/// each with its count when known. `active` is a record type or `unfinished`.
func reviewQueueTabs(
  basePath: String, table: [String: String], counts: [String: Int]?, unfinished: Int?,
  active: String
) -> [LeafQueueTab] {
  let base = "\(basePath)/review-queue"
  var tabs = reviewQueueTypes.map { type in
    LeafQueueTab(
      type: type, label: table["review_queue.type_\(type)"] ?? type, count: counts?[type] ?? 0,
      hasCount: counts?[type] != nil, isActive: type == active, url: "\(base)?type=\(type)")
  }
  tabs.append(
    LeafQueueTab(
      type: unfinishedTabType, label: table["review_queue.type_unfinished"] ?? "unfinished",
      count: unfinished ?? 0, hasCount: unfinished != nil, isActive: active == "unfinished",
      url: "\(base)/unfinished"))
  return tabs
}

struct LeafQueueTab: Content {
  let type: String
  let label: String
  let count: Int
  let hasCount: Bool
  let isActive: Bool
  let url: String
}

struct LeafPendingRef: Content {
  let type: String
  let state: String
}

struct LeafPendingUse: Content {
  let title: String
  let url: String
}

struct LeafPendingDuplicate: Content {
  let name: String
  let state: String
  let hasState: Bool
}

struct LeafPendingItem: Content {
  let title: String
  let version: Int
  let submitter: String
  /// The full submitter ID, for a tooltip.
  let submitterTitle: String
  let hasSubmitter: Bool
  let submittedOn: String
  /// Where a reviewer opens it today; empty when there is no page for it yet.
  let reviewURL: String
  let hasReviewURL: Bool
  let references: [LeafPendingRef]
  let hasReferences: Bool
  let usedBy: [LeafPendingUse]
  let hasUsedBy: Bool
  let usedByMore: Int
  let duplicates: [LeafPendingDuplicate]
  let hasDuplicates: Bool

  init(_ item: PendingItem, type: String, basePath: String) {
    let record = item.record
    title = record.displayName
    version = record.version
    let who = submitterDisplay(name: record.submittedByName, id: record.submittedBy)
    submitter = who.label
    submitterTitle = who.title
    hasSubmitter = !submitter.isEmpty
    // An RFC 3339 timestamp; the date part is enough here.
    submittedOn = String((record.submittedAt ?? "").prefix(10))
    // Every pending volume opens its review screen; the entity types have none yet, and none
    // links to the version-history page, which does not exist for a never-published record.
    reviewURL =
      type == "volume"
      ? "\(basePath)/review-queue/volumes/\(record.recordId)/versions/\(record.version)" : ""
    hasReviewURL = !reviewURL.isEmpty
    references = (item.references ?? []).map { LeafPendingRef(type: $0.type, state: $0.state) }
    hasReferences = !references.isEmpty
    usedBy = (item.usedBy ?? []).map {
      LeafPendingUse(
        title: $0.title, url: "\(basePath)/volumes/\($0.id)/versions/\($0.version ?? 1)")
    }
    hasUsedBy = !usedBy.isEmpty
    usedByMore = max(0, (item.usedByTotal ?? 0) - usedBy.count)
    duplicates = (item.duplicates ?? []).map {
      LeafPendingDuplicate(
        name: $0.name, state: $0.state ?? "", hasState: !($0.state ?? "").isEmpty)
    }
    hasDuplicates = !duplicates.isEmpty
  }
}

struct ReviewQueueContext: Content {
  let type: String
  let typeLabel: String
  let tabs: [LeafQueueTab]
  let items: [LeafPendingItem]
  let hasItems: Bool
  let loadFailed: Bool
  let retryURL: String
  let pagination: LeafPagination
  /// A one-line notice from the page that sent the reviewer here, if any.
  var noticeMessage = ""
  var hasNotice = false
  /// Published records of this type with edits waiting, linked to their combined review.
  var edits: [LeafPendingEdit] = []
  var hasEdits = false
  /// How many more records there are than are listed.
  var editsMore = 0
  var editsFailed = false
  let user: LeafUser?
  let meta: PageMeta
}
