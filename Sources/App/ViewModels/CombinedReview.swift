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

/// `GET /<type>/:id/review`: every submitted edit of a published record, as choices. Go writes a
/// nil slice as `null` and omits some fields, so every list and flag decodes to a default.
struct CombinedReviewView: Decodable, Sendable {
  struct Submission: Decodable, Sendable {
    let version: Int
    let submittedBy: String
    let submittedAt: String?
  }

  struct Proposal: Decodable, Sendable {
    let content: JSONValue?
    let by: [Int]

    init(from decoder: Decoder) throws {
      let container = try decoder.container(keyedBy: Keys.self)
      content = try container.decodeIfPresent(JSONValue.self, forKey: .content)
      by = try container.decodeIfPresent([Int].self, forKey: .by) ?? []
    }

    private enum Keys: String, CodingKey { case content, by }
  }

  struct Slot: Decodable, Sendable {
    let field: String
    let key: String?
    let kind: String
    let current: JSONValue?
    let proposals: [Proposal]
    let liveChanged: [Int]

    init(from decoder: Decoder) throws {
      let container = try decoder.container(keyedBy: Keys.self)
      field = try container.decode(String.self, forKey: .field)
      key = try container.decodeIfPresent(String.self, forKey: .key)
      kind = try container.decodeIfPresent(String.self, forKey: .kind) ?? "value"
      current = try container.decodeIfPresent(JSONValue.self, forKey: .current)
      proposals = try container.decodeIfPresent([Proposal].self, forKey: .proposals) ?? []
      liveChanged = try container.decodeIfPresent([Int].self, forKey: .liveChanged) ?? []
    }

    private enum Keys: String, CodingKey {
      case field, key, kind, current, proposals, liveChanged
    }
  }

  struct Entry: Decodable, Sendable {
    let type: String
    let id: String
    let version: Int
    let state: String
  }

  let current: Int
  let submissions: [Submission]
  let slots: [Slot]
  let entries: [Entry]
  let unfinished: Bool
  /// What a decision is made against; empty when catalog-api sent none.
  let token: String

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: Keys.self)
    current = try container.decodeIfPresent(Int.self, forKey: .current) ?? 0
    submissions = try container.decodeIfPresent([Submission].self, forKey: .submissions) ?? []
    slots = try container.decodeIfPresent([Slot].self, forKey: .slots) ?? []
    entries = try container.decodeIfPresent([Entry].self, forKey: .entries) ?? []
    unfinished = try container.decodeIfPresent(Bool.self, forKey: .unfinished) ?? false
    token = try container.decodeIfPresent(String.self, forKey: .token) ?? ""
  }

  private enum Keys: String, CodingKey {
    case current, submissions, slots, entries, unfinished, token
  }
}

struct LeafCombinedOption: Content {
  let value: String
  let text: String
  let isRemoval: Bool
  /// A new entry on a list the live record does not have it on.
  let isAddition: Bool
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
  /// "Keep this" on a line a submission removes, "Keep the current value" elsewhere.
  let keepLabel: String
  let liveChanged: String
  let hasLiveChanged: Bool
  /// Not on the page the reviewer decided from (shown after a reload).
  let isNew: Bool
}

struct LeafCombinedSubmission: Content {
  let label: String
  let submitter: String
  let submitterTitle: String
  let submittedAt: String
  let hasSubmittedAt: Bool
  let modeName: String
  let noteName: String
  let note: String
  let modes: [LeafEntryChoice]
  let modeRequired: Bool
}

struct CombinedReviewContext: Content {
  let typeLabel: String
  let currentLabel: String
  let token: String
  let actionURL: String
  let submissions: [LeafCombinedSubmission]
  let slots: [LeafCombinedSlot]
  let hasSlots: Bool
  /// "Additions: 2. Removals: 1. Changed since the base: 1."
  let summary: String
  let entries: [LeafReviewEntry]
  let hasEntries: Bool
  let unfinished: Bool
  let errorMessage: String
  let hasError: Bool
  let preview: LeafPreview?
  let hasPreview: Bool
  /// Apply is offered only for a preview with nothing left to choose.
  let canApply: Bool
  let fingerprint: String
  let backURL: String
  let user: LeafUser
  let meta: PageMeta
}

struct LeafPreviewResult: Content {
  let label: String
  let item: String
  let hasItem: Bool
  let text: String
}

struct LeafPreviewChange: Content {
  let label: String
  let item: String
  let hasItem: Bool
  let proposed: String
  let outcome: String
  let result: String
}

struct LeafPreviewSubmission: Content {
  let label: String
  let state: String
  let changes: [LeafPreviewChange]
  let hasChanges: Bool
}

struct LeafPreview: Content {
  let headline: String
  let creditsNote: String
  let hasCreditsNote: Bool
  let imagesNote: String
  let hasImagesNote: Bool
  let results: [LeafPreviewResult]
  let hasResults: Bool
  let submissions: [LeafPreviewSubmission]
}

/// A locale string with `{name}` placeholders filled in.
func filled(_ template: String, _ values: [String: String]) -> String {
  values.reduce(template) { $0.replacingOccurrences(of: "{\($1.key)}", with: $1.value) }
}

/// What the page shows of a form the reviewer already filled in.
struct CombinedPageState {
  var form = CombinedForm()
  var error: CombinedFailure?
  /// After a reload, slots the form was not built from are marked new.
  var markNew = false
  /// Submissions the preview says need a mode before the decision can be applied.
  var modeRequired: Set<Int> = []
  /// What the decision would do, and the fingerprint Apply must carry.
  var preview: CombinedPreview?
  var fingerprint = ""
}

extension CombinedReviewView.Slot {
  /// Not on the live record at all (absent or null).
  var isOnRecord: Bool { !(current?.isNull ?? true) }
  /// A list entry proposed for a record that does not have it.
  var isAddition: Bool { kind == "item" && !isOnRecord }
  /// Proposes taking away something the live record has; removing what is already gone is a no-op.
  var isRemoval: Bool { isOnRecord && proposals.contains { $0.content?.isNull ?? true } }
}

/// Slots with an addition, with a real removal, and changed since the base.
func changeCounts(_ view: CombinedReviewView) -> (additions: Int, removals: Int, live: Int) {
  (
    view.slots.filter { $0.isAddition && $0.proposals.contains { !($0.content?.isNull ?? true) } }
      .count,
    view.slots.filter(\.isRemoval).count,
    view.slots.filter { !$0.liveChanged.isEmpty }.count
  )
}

/// The page's rows for one view. `table` is the request's locale table.
func combinedReviewContext(
  _ view: CombinedReviewView, type: String, backURL: String, actionURL: String,
  table: [String: String], user: LeafUser, meta: PageMeta, state: CombinedPageState = .init(),
  used: [String: EntryUsers] = [:]
) -> CombinedReviewContext {
  func text(_ key: String, _ fallback: String) -> String {
    table["combined_review.\(key)"] ?? fallback
  }
  func versionLabel(_ version: Int) -> String {
    filled(text("version_label", "Version {version}"), ["version": "\(version)"])
  }
  /// "Version 2, Version 5" for the submissions behind a proposal or a live change.
  func versionList(_ versions: [Int]) -> String {
    versions.sorted().map(versionLabel).joined(separator: ", ")
  }
  let slots = view.slots.enumerated().map { index, slot -> LeafCombinedSlot in
    let isList = slot.kind == "item"
    let item = (slot.key ?? "").replacingOccurrences(of: "\u{0}", with: " / ")
    let current = slot.current?.text ?? ""
    let signature = slotSignature(slot)
    let chosen = state.form.choices[signature]
    return LeafCombinedSlot(
      label: text("field_\(slot.field)", slot.field),
      item: item, hasItem: !item.isEmpty,
      current: current.isEmpty && isList ? text("not_on_list", "Not on the list") : current,
      hasCurrent: !current.isEmpty || isList,
      options: slot.proposals.enumerated().map { option, proposal in
        let removal = proposal.content?.isNull ?? true
        return LeafCombinedOption(
          value: "\(option)",
          text: removal ? text("removal", "Remove") : (proposal.content?.text ?? ""),
          isRemoval: removal, isAddition: !removal && slot.isAddition,
          by: versionList(proposal.by), isSelected: chosen == option)
      },
      sigName: "sig_\(index)", sigValue: signature, choiceName: "c_\(index)",
      keepSelected: chosen == -1,
      keepLabel: slot.isRemoval
        ? text("keep_this", "Keep this") : text("keep_current", "Keep the current value"),
      liveChanged: filled(
        text("live_changed", "Changed since the base of: {versions}"),
        ["versions": versionList(slot.liveChanged)]),
      hasLiveChanged: !slot.liveChanged.isEmpty,
      isNew: state.markNew && !state.form.signatures.contains(signature))
  }
  let counts = changeCounts(view)
  let summary = filled(
    text(
      "summary", "Additions: {additions}. Removals: {removals}. Changed since the base: {live}."),
    [
      "additions": "\(counts.additions)", "removals": "\(counts.removals)",
      "live": "\(counts.live)",
    ])
  let references = view.entries.map { PendingReference(type: $0.type, id: $0.id, state: $0.state) }
  let entries = references.map { ref -> LeafReviewEntry in
    let key = entryFieldKey(ref)
    let choices = entryDecisionChoices(forState: ref.state)
    return LeafReviewEntry(
      key: key, type: ref.type, typeLabel: text("type_\(ref.type)", ref.type),
      id: ref.id, state: text("state_\(ref.state)", ref.state), hasChoices: !choices.isEmpty,
      choices: choices.map {
        LeafEntryChoice(
          value: $0, label: table["volume_review.choice_\($0)"] ?? $0,
          isSelected: state.form.raw["decision_\(key)"] == $0)
      },
      comment: state.form.raw["comment_\(key)"] ?? "", usedBy: used[key]?.uses ?? [],
      hasUsedBy: !(used[key]?.uses.isEmpty ?? true), usedByMore: used[key]?.more ?? 0,
      usedByMoreText: used[key]?.moreText(table) ?? "")
  }
  return CombinedReviewContext(
    typeLabel: text("type_\(type)", type),
    currentLabel: filled(
      text("current_version", "Current version {version}"), ["version": "\(view.current)"]),
    token: view.token, actionURL: actionURL,
    submissions: view.submissions.sorted { $0.version < $1.version }.map { submission in
      let who = submitterDisplay(name: nil, id: submission.submittedBy)
      return LeafCombinedSubmission(
        label: versionLabel(submission.version), submitter: who.label,
        submitterTitle: who.title, submittedAt: submission.submittedAt ?? "",
        hasSubmittedAt: submission.submittedAt != nil,
        modeName: "m_\(submission.version)", noteName: "n_\(submission.version)",
        note: state.form.notes[submission.version] ?? "",
        modes: combinedRejectModes.map { mode in
          LeafEntryChoice(
            value: mode, label: text("mode_\(mode)", mode),
            isSelected: state.form.modes[submission.version] == mode)
        },
        modeRequired: state.modeRequired.contains(submission.version))
    },
    slots: slots, hasSlots: !slots.isEmpty, summary: summary, entries: entries,
    hasEntries: !entries.isEmpty,
    unfinished: view.unfinished,
    errorMessage: state.error.flatMap { table[$0.messageKey] } ?? "", hasError: state.error != nil,
    preview: state.preview.map { previewContext($0, text: text, versionLabel: versionLabel) },
    hasPreview: state.preview != nil, canApply: state.preview != nil && state.modeRequired.isEmpty,
    fingerprint: state.fingerprint,
    backURL: backURL, user: user, meta: meta)
}

/// The rows of a preview.
private func previewContext(
  _ preview: CombinedPreview, text: (String, String) -> String,
  versionLabel: (Int) -> String
) -> LeafPreview {
  func item(_ key: String?) -> String {
    (key ?? "").replacingOccurrences(of: "\u{0}", with: " / ")
  }
  let headline =
    preview.promotedVersion.map {
      filled(
        text("preview_promoted", "{version} goes live as it is."), ["version": versionLabel($0)])
    }
    ?? (preview.changesCurrent
      ? text("preview_derived", "A new version is created from your choices.")
      : text("preview_nothing", "Nothing changes. No version is created."))
  let images = !(preview.coverFrom ?? "").isEmpty || !preview.samplesFrom.isEmpty
  return LeafPreview(
    headline: headline, creditsNote: text("preview_credits", "Credits change."),
    hasCreditsNote: preview.creditsChanged,
    imagesNote: text("preview_images", "The chosen images replace the live ones."),
    hasImagesNote: images,
    results: preview.result.map {
      LeafPreviewResult(
        label: text("field_\($0.field)", $0.field), item: item($0.key),
        hasItem: !item($0.key).isEmpty, text: $0.content?.text ?? "")
    },
    hasResults: !preview.result.isEmpty,
    submissions: preview.submissions.sorted { $0.version < $1.version }.map { submission in
      LeafPreviewSubmission(
        label: versionLabel(submission.version),
        state: text("preview_state_\(submission.state)", submission.state),
        changes: submission.changes.map {
          LeafPreviewChange(
            label: text("field_\($0.field)", $0.field), item: item($0.key),
            hasItem: !item($0.key).isEmpty, proposed: $0.proposed?.text ?? "",
            outcome: text("preview_outcome_\($0.outcome)", $0.outcome),
            result: $0.result?.text ?? "")
        },
        hasChanges: !submission.changes.isEmpty)
    })
}
