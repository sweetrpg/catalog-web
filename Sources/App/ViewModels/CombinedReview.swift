import Foundation
import Vapor

/// A JSON value of any shape. A combined review's slot contents are strings, lists, objects, or
/// null depending on the field, and this page only shows them.
indirect enum JSONValue: Codable, Sendable, Equatable {
  case null
  case bool(Bool)
  case number(Double)
  case string(String)
  case array([JSONValue])
  case object([String: JSONValue])

  init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    if container.decodeNil() {
      self = .null
    } else if let value = try? container.decode(Bool.self) {
      self = .bool(value)
    } else if let value = try? container.decode(Double.self) {
      self = .number(value)
    } else if let value = try? container.decode(String.self) {
      self = .string(value)
    } else if let value = try? container.decode([JSONValue].self) {
      self = .array(value)
    } else {
      self = .object(try container.decode([String: JSONValue].self))
    }
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .null: try container.encodeNil()
    case .bool(let value): try container.encode(value)
    case .number(let value): try container.encode(value)
    case .string(let value): try container.encode(value)
    case .array(let value): try container.encode(value)
    case .object(let value): try container.encode(value)
    }
  }

  var isNull: Bool { if case .null = self { true } else { false } }

  /// Plain text for a page. A system selection reads as its titles; other objects as sorted
  /// `key: value` pairs.
  var text: String {
    switch self {
    case .null: ""
    case .bool(let value): value ? "true" : "false"
    case .number(let value):
      value == value.rounded() && abs(value) < 1e15 ? String(Int(value)) : String(value)
    case .string(let value): value
    case .array(let items): items.map(\.text).filter { !$0.isEmpty }.joined(separator: ", ")
    case .object(let fields):
      if case .array? = fields["titles"] {
        fields["titles"]?.text ?? ""
      } else {
        fields.keys.sorted().compactMap { key in
          let value = fields[key]?.text ?? ""
          return value.isEmpty ? nil : "\(key): \(value)"
        }.joined(separator: ", ")
      }
    }
  }
}

/// `GET /<type>/:id/review`: every submitted edit of a published record, as choices.
struct CombinedReviewView: Codable, Sendable {
  struct Submission: Codable, Sendable {
    let version: Int
    let submittedBy: String
    let submittedAt: String?
  }

  struct Proposal: Codable, Sendable {
    let content: JSONValue?
    let by: [Int]
  }

  struct Slot: Codable, Sendable {
    let field: String
    let key: String?
    let kind: String
    let current: JSONValue?
    let proposals: [Proposal]
    let liveChanged: [Int]?
    let needsChoice: Bool
  }

  struct Entry: Codable, Sendable {
    let type: String
    let id: String
    let version: Int
    let state: String
  }

  let current: Int
  let submissions: [Submission]
  let slots: [Slot]
  let entries: [Entry]
  let token: String
  let unfinished: Bool
}

struct LeafCombinedOption: Content {
  let value: String
  let text: String
  let isRemoval: Bool
  let by: String
  let isSelected: Bool
}

struct LeafCombinedSlot: Content {
  let label: String
  let item: String
  let hasItem: Bool
  let current: String
  let hasCurrent: Bool
  let options: [LeafCombinedOption]
  let sigName: String
  let sigValue: String
  let choiceName: String
  let keepSelected: Bool
  let liveChanged: String
  let hasLiveChanged: Bool
  /// Not on the page the reviewer decided from (shown after a reload).
  let isNew: Bool
}

struct LeafCombinedSubmission: Content {
  let version: Int
  let submitter: String
  let submitterTitle: String
  let submittedAt: String
  let hasSubmittedAt: Bool
  let modeName: String
  let noteName: String
  let note: String
  let modes: [LeafEntryChoice]
}

struct LeafCombinedEntry: Content {
  let typeLabel: String
  let id: String
  let state: String
}

struct CombinedReviewContext: Content {
  let typeLabel: String
  let current: Int
  let token: String
  let actionURL: String
  let submissions: [LeafCombinedSubmission]
  let slots: [LeafCombinedSlot]
  let hasSlots: Bool
  let entries: [LeafReviewEntry]
  let hasEntries: Bool
  let unfinished: Bool
  let errorMessage: String
  let hasError: Bool
  let backURL: String
  let user: LeafUser
  let meta: PageMeta
}

/// "Version 2, Version 5" for the submissions behind a proposal or a live change.
private func versionList(_ versions: [Int], word: String) -> String {
  versions.sorted().map { "\(word) \($0)" }.joined(separator: ", ")
}

/// What the page shows of a form the reviewer already filled in.
struct CombinedPageState {
  var form = CombinedForm()
  var error: CombinedFailure?
  /// After a reload, slots the form was not built from are marked new.
  var markNew = false
}

/// The page's rows for one view. `table` is the request's locale table.
func combinedReviewContext(
  _ view: CombinedReviewView, type: String, backURL: String, actionURL: String,
  table: [String: String], user: LeafUser, meta: PageMeta, state: CombinedPageState = .init()
) -> CombinedReviewContext {
  let version = table["combined_review.version"] ?? "Version"
  let slots = view.slots.enumerated().map { index, slot -> LeafCombinedSlot in
    let isList = slot.kind == "item"
    let item = (slot.key ?? "").replacingOccurrences(of: "\u{0}", with: " / ")
    let current = slot.current?.text ?? ""
    let signature = slotSignature(slot)
    let chosen = state.form.choices[signature]
    return LeafCombinedSlot(
      label: table["combined_review.field_\(slot.field)"] ?? slot.field,
      item: item, hasItem: !item.isEmpty,
      current: current.isEmpty && isList
        ? (table["combined_review.not_on_list"] ?? "") : current,
      hasCurrent: !current.isEmpty || isList,
      options: slot.proposals.enumerated().map { option, proposal in
        let removal = proposal.content?.isNull ?? true
        return LeafCombinedOption(
          value: "\(option)",
          text: removal ? (table["combined_review.removal"] ?? "") : (proposal.content?.text ?? ""),
          isRemoval: removal, by: versionList(proposal.by, word: version),
          isSelected: chosen == option)
      },
      sigName: "sig_\(index)", sigValue: signature, choiceName: "c_\(index)",
      keepSelected: chosen == -1,
      liveChanged: versionList(slot.liveChanged ?? [], word: version),
      hasLiveChanged: !(slot.liveChanged ?? []).isEmpty,
      isNew: state.markNew && !state.form.signatures.contains(signature))
  }
  let references = view.entries.map { PendingReference(type: $0.type, id: $0.id, state: $0.state) }
  let entries = references.map { ref -> LeafReviewEntry in
    let key = entryFieldKey(ref)
    let choices = entryDecisionChoices(forState: ref.state)
    return LeafReviewEntry(
      key: key, type: ref.type, typeLabel: table["combined_review.type_\(ref.type)"] ?? ref.type,
      id: ref.id, state: ref.state, hasChoices: !choices.isEmpty,
      choices: choices.map {
        LeafEntryChoice(
          value: $0, label: table["volume_review.choice_\($0)"] ?? $0,
          isSelected: state.form.raw["decision_\(key)"] == $0)
      },
      comment: state.form.raw["comment_\(key)"] ?? "", usedBy: [], hasUsedBy: false)
  }
  return CombinedReviewContext(
    typeLabel: table["combined_review.type_\(type)"] ?? type, current: view.current,
    token: view.token, actionURL: actionURL,
    submissions: view.submissions.sorted { $0.version < $1.version }.map { submission in
      let who = submitterDisplay(name: nil, id: submission.submittedBy)
      return LeafCombinedSubmission(
        version: submission.version, submitter: who.label, submitterTitle: who.title,
        submittedAt: submission.submittedAt ?? "", hasSubmittedAt: submission.submittedAt != nil,
        modeName: "m_\(submission.version)", noteName: "n_\(submission.version)",
        note: state.form.notes[submission.version] ?? "",
        modes: combinedRejectModes.map { mode in
          LeafEntryChoice(
            value: mode, label: table["combined_review.mode_\(mode)"] ?? mode,
            isSelected: state.form.modes[submission.version] == mode)
        })
    },
    slots: slots, hasSlots: !slots.isEmpty, entries: entries, hasEntries: !entries.isEmpty,
    unfinished: view.unfinished,
    errorMessage: state.error.flatMap { table[$0.messageKey] } ?? "", hasError: state.error != nil,
    backURL: backURL, user: user, meta: meta)
}
