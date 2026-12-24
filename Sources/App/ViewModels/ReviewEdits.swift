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
    current = Self.lenientInt(container, .current)
    submissions = Self.lenientInt(container, .submissions)
    oldestSubmittedAt = try container.decodeIfPresent(String.self, forKey: .oldestSubmittedAt)
    unfinished = try container.decodeIfPresent(Bool.self, forKey: .unfinished) ?? false
  }

  /// A count as an integer, a decimal, or text; anything else is 0, so one odd row does not fail
  /// the page.
  private static func lenientInt(_ container: KeyedDecodingContainer<Keys>, _ key: Keys) -> Int {
    if let value = try? container.decodeIfPresent(Int.self, forKey: key) { return value }
    if let value = try? container.decodeIfPresent(Double.self, forKey: key) { return Int(value) }
    if let value = try? container.decodeIfPresent(String.self, forKey: key) {
      return Int(value) ?? 0
    }
    return 0
  }

  private enum Keys: String, CodingKey {
    case type, recordId, name, current, submissions, oldestSubmittedAt, unfinished
  }
}

struct PendingEditsPage: Decodable, Sendable, Equatable {
  let items: [PendingEdit]
  let total: Int

  /// Records beyond the ones the page returned. Counted from what came back, not from what was
  /// shown, so a row left out for an unsafe ID does not make the number wrong.
  var notReturned: Int { max(0, total - items.count) }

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
  /// The token is no longer accepted: the reviewer signs in again.
  case signInRequired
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
    let trimmed = edit.name.trimmingCharacters(in: .whitespacesAndNewlines)
    name = trimmed.isEmpty ? edit.recordId : trimmed
    currentLabel = filled(
      table["review_queue.edits_current"] ?? "Version {version}", ["version": "\(edit.current)"])
    submissions = edit.submissions
    oldestOn = Self.dateLabel(edit.oldestSubmittedAt)
    hasOldest = !oldestOn.isEmpty
    unfinished = edit.unfinished
    reviewURL = "\(basePath)/review-queue/\(type)/\(edit.recordId)/combined"
  }
}

extension LeafPendingEdit {
  /// A UTC calendar date from an RFC 3339 timestamp, with or without fractional seconds; empty
  /// when it cannot be read, so a bad value shows nothing instead of a slice of text.
  static func dateLabel(_ raw: String?) -> String {
    guard let raw else { return "" }
    let plain = ISO8601DateFormatter()
    let fractional = ISO8601DateFormatter()
    fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    guard let date = plain.date(from: raw) ?? fractional.date(from: raw) else { return "" }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "UTC")
    formatter.dateFormat = "yyyy-MM-dd"
    return formatter.string(from: date)
  }
}
