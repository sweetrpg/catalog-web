import Foundation
import Vapor

/// A published record with edits waiting for review (`GET /review-queue/edits`): one row per
/// record, however many edits it has. Every field is optional on the wire.
struct PendingEdit: Decodable, Sendable, Equatable {
  let type: String
  let recordId: String
  let name: String
  let current: Int
  let submissions: Int
  let oldestSubmittedAt: String?
  let unfinished: Bool

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: Keys.self)
    type = try container.decodeIfPresent(String.self, forKey: .type) ?? ""
    recordId = try container.decodeIfPresent(String.self, forKey: .recordId) ?? ""
    name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
    current = try container.decodeIfPresent(Int.self, forKey: .current) ?? 0
    submissions = try container.decodeIfPresent(Int.self, forKey: .submissions) ?? 0
    oldestSubmittedAt = try container.decodeIfPresent(String.self, forKey: .oldestSubmittedAt)
    unfinished = try container.decodeIfPresent(Bool.self, forKey: .unfinished) ?? false
  }

  private enum Keys: String, CodingKey {
    case type, recordId, name, current, submissions, oldestSubmittedAt, unfinished
  }
}

struct PendingEditsPage: Decodable, Sendable, Equatable {
  let items: [PendingEdit]
  let total: Int

  init(items: [PendingEdit], total: Int) {
    self.items = items
    self.total = total
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: Keys.self)
    let items = try container.decodeIfPresent([PendingEdit].self, forKey: .items) ?? []
    self.items = items
    total = try container.decodeIfPresent(Int.self, forKey: .total) ?? items.count
  }

  private enum Keys: String, CodingKey { case items, total }
}

/// What reading the edits list gave. An older catalog-api has no such list, which is not a
/// failure: there is simply nothing to show.
enum PendingEditsLoad: Equatable {
  case page(PendingEditsPage)
  case notAvailable
  case failed
}

struct LeafPendingEdit: Content {
  let name: String
  let currentLabel: String
  let submissions: Int
  let oldestOn: String
  let hasOldest: Bool
  let unfinished: Bool
  let reviewURL: String

  /// Nil for a row that cannot be linked safely (an ID that is not catalog-api's shape, or a
  /// type this app does not review): it is left out rather than shown with a broken link.
  init?(_ edit: PendingEdit, type: String, basePath: String, table: [String: String]) {
    guard edit.type == type, reviewQueueTypes.contains(type), isValidRecordID(edit.recordId) else {
      return nil
    }
    name = edit.name.isEmpty ? edit.recordId : edit.name
    currentLabel = filled(
      table["review_queue.edits_current"] ?? "Version {version}", ["version": "\(edit.current)"])
    submissions = edit.submissions
    oldestOn = String((edit.oldestSubmittedAt ?? "").prefix(10))
    hasOldest = !oldestOn.isEmpty
    unfinished = edit.unfinished
    reviewURL = "\(basePath)/review-queue/\(type)/\(edit.recordId)/combined"
  }
}
