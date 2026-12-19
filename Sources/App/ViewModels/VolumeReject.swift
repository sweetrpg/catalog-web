import Foundation
import Vapor

/// How a rejected volume is closed: returned to its submitter for changes, or removed.
let rejectModes = ["return", "remove"]

/// What the reviewer may do with a new entry when rejecting its volume. `keep` leaves the entry in
/// review; a returned entry can only be kept or removed.
func rejectEntryChoices(forState state: String) -> [String] {
  switch state {
  case "submitted": ["keep", "publish", "reject_return", "reject_remove"]
  case "returned": ["keep", "reject_remove"]
  default: []
  }
}

struct RejectVolumeBody: Codable, Sendable {
  let mode: String
  let note: String?
  let decisions: [EntryDecision]
}

/// What a submitted rejection form amounts to.
enum ParsedRejection: Equatable {
  case rejection(mode: String, note: String?, decisions: [EntryDecision])
  /// The form covers a different set of entries than the ones with a choice now: nothing is sent.
  case stale
  /// No mode, or an entry with no valid choice.
  case incomplete
}

/// Builds the rejection from the submitted form. The mode is never preselected, so a missing one is
/// incomplete. Entries are matched by type and ID with the same markers as the accept form.
func parseRejection(entries: [PendingReference], form: [String: String]) -> ParsedRejection {
  let decidable = entries.filter { !rejectEntryChoices(forState: $0.state).isEmpty }
  let submitted = Set(form.keys.filter { $0.hasPrefix("entry_") }.map { String($0.dropFirst(6)) })
  guard submitted == Set(decidable.map(entryFieldKey)) else { return .stale }
  guard let mode = form["mode"], rejectModes.contains(mode) else { return .incomplete }
  var decisions: [EntryDecision] = []
  for entry in decidable {
    let key = entryFieldKey(entry)
    guard let choice = form["decision_\(key)"],
      rejectEntryChoices(forState: entry.state).contains(choice)
    else { return .incomplete }
    let comment = form["comment_\(key)"]?.trimmingCharacters(in: .whitespacesAndNewlines)
    decisions.append(
      EntryDecision(
        type: entry.type, id: entry.id, decision: choice,
        comment: (comment ?? "").isEmpty ? nil : comment))
  }
  let note = form["note"]?.trimmingCharacters(in: .whitespacesAndNewlines)
  return .rejection(mode: mode, note: (note ?? "").isEmpty ? nil : note, decisions: decisions)
}

struct LeafRejectMode: Content {
  let value: String
  let label: String
  let isSelected: Bool
}

struct VolumeRejectContext: Content {
  let volumeID: String
  let version: LeafVersionDetail
  let modes: [LeafRejectMode]
  let note: String
  let entries: [LeafReviewEntry]
  let hasEntries: Bool
  let actionURL: String
  let backURL: String
  let errorMessage: String
  let hasError: Bool
  let user: LeafUser?
  let meta: PageMeta
}
