import Foundation
import Vapor

/// Reject modes catalog-api takes for a submission that has nothing applied.
let combinedRejectModes = ["return", "remove"]

/// One choice in a decision: the proposal's index, or -1 to keep the current content.
struct CombinedChoiceBody: Codable, Equatable, Sendable {
  let field: String
  let key: String?
  let option: Int
}

struct CombinedDecisionBody: Codable, Equatable, Sendable {
  let token: String
  let choices: [CombinedChoiceBody]
  let modes: [String: String]
  let notes: [String: String]
  let decisions: [EntryDecision]?
}

struct CombinedDecisionDone: Codable, Sendable {
  let version: Int?
  let creditsIncomplete: Bool?
}

/// Why a decision did not complete. Each case has a `combined_review.err_*` string; none carries
/// catalog-api's own message.
enum CombinedFailure: String, Equatable, CaseIterable {
  case choicesRequired
  /// A submission that ends with nothing applied needs a mode.
  case modeRequired
  /// catalog-api refused a decision that sent no mode at all.
  case modeMissing
  /// Apply without a preview of exactly these choices.
  case previewRequired
  case decisionsRequired
  /// The record changed since the page loaded, or another review of it is running.
  case stale
  case invalidChoice
  case forbidden
  case notFound
  case unavailable
  /// The request may have reached catalog-api: a plan may be stored and need a resume.
  case outcomeUnknown

  /// The status the form is re-rendered with. The ingress replaces 400, 401, 403, 404, 409, 413,
  /// 500, 502, 503, and 504 with the generic error page, which would hide the message and the
  /// reviewer's choices, so every re-render uses 422.
  var httpStatus: HTTPStatus { formErrorStatus }

  var messageKey: String { "combined_review.err_\(rawValue)" }
}

enum CombinedOutcome: Equatable {
  /// Decided. `creditsIncomplete` means deciding again applies the credits.
  case done(creditsIncomplete: Bool)
  case signInRequired
  case failed(CombinedFailure)

  static func classify(status: HTTPStatus, body: Data) -> CombinedOutcome {
    if (200..<300).contains(status.code) {
      let done = try? JSONDecoder().decode(CombinedDecisionDone.self, from: body)
      return .done(creditsIncomplete: done?.creditsIncomplete ?? false)
    }
    switch status {
    case .unauthorized: return .signInRequired
    case .forbidden: return .failed(.forbidden)
    case .notFound: return .failed(.notFound)
    case .conflict: return .failed(.stale)
    case .badRequest:
      let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
      return .failed(
        json?["error"] as? String == "entry_must_publish" ? .decisionsRequired : .invalidChoice)
    default: return .failed(.unavailable)
    }
  }
}

/// A stable fingerprint of one slot's options, so a choice can be matched to the slot it was made
/// on after the view is fetched again. FNV-1a, because the value is only compared, never trusted.
func slotSignature(_ slot: CombinedReviewView.Slot) -> String {
  var parts = [slot.field, slot.key ?? "", slot.current?.text ?? ""]
  parts += slot.proposals.map {
    ($0.content?.text ?? "\u{0}") + "|" + $0.by.map(String.init).joined(separator: ",")
  }
  var hash: UInt64 = 0xcbf2_9ce4_8422_2325
  for byte in parts.joined(separator: "\u{1f}").utf8 {
    hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3
  }
  return String(hash, radix: 16)
}

/// What a submitted decision form holds, before it is checked against the record.
struct CombinedForm: Equatable {
  var token = ""
  /// The option chosen for each slot, keyed by the slot's signature.
  var choices: [String: Int] = [:]
  /// Every slot signature the form was built from.
  var signatures: Set<String> = []
  var modes: [Int: String] = [:]
  var notes: [Int: String] = [:]
  /// The raw fields, for the entry decisions.
  var raw: [String: String] = [:]

  static let maxNoteLength = 2000
  static let maxCommentLength = 500

  init() {}

  init(_ form: [String: String]) {
    raw = form
    token = form["token"] ?? ""
    for (name, value) in form {
      if name.hasPrefix("sig_"), let index = Int(name.dropFirst(4)) {
        signatures.insert(value)
        if let choice = form["c_\(index)"], let option = Int(choice), option >= -1 {
          choices[value] = option
        }
      } else if name.hasPrefix("m_"), let version = Int(name.dropFirst(2)),
        combinedRejectModes.contains(value)
      {
        modes[version] = value
      } else if name.hasPrefix("n_"), let version = Int(name.dropFirst(2)) {
        let note = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if !note.isEmpty { notes[version] = String(note.prefix(Self.maxNoteLength)) }
      }
    }
  }
}

/// The decision a form amounts to against the record as it is now.
enum CombinedParsed: Equatable {
  case body(CombinedDecisionBody)
  /// The form was built from another state of the record.
  case stale
  case failed(CombinedFailure)
  /// Submissions that end with nothing applied and have no mode.
  case modeRequired([Int])
}

/// Interim guard: catalog-data's `CombinedPlan.Resolve` is the source of truth for what a choice
/// applies, and catalog-api still refuses a decision that lacks a mode. Replace this with the
/// per-submission outcome of the preview route once it exists.
///
/// The submitted versions none of whose changes the choices apply. A value field applies or
/// replaces every proposal when a proposal is chosen; a list item applies only the proposals for
/// the chosen option; a tag or property name applies a chosen removal for its own submissions,
/// and otherwise replaces every proposal. Keeping the current value applies nothing.
func versionsWithNothingApplied(_ view: CombinedReviewView, choices: [String: Int]) -> [Int] {
  var applied = Set<Int>()
  for slot in view.slots {
    guard let option = choices[slotSignature(slot)], option >= 0, option < slot.proposals.count
    else { continue }
    let chosen = slot.proposals[option]
    let everyone = slot.proposals.flatMap(\.by)
    switch slot.kind {
    case "item": applied.formUnion(chosen.by)
    case "name": applied.formUnion((chosen.content?.isNull ?? true) ? chosen.by : everyone)
    default: applied.formUnion(everyone)
    }
  }
  return view.submissions.map(\.version).filter { !applied.contains($0) }.sorted()
}

func parseCombinedDecision(_ view: CombinedReviewView, form: CombinedForm) -> CombinedParsed {
  guard !view.token.isEmpty else { return .failed(.unavailable) }
  guard form.token == view.token else { return .stale }
  var choices: [CombinedChoiceBody] = []
  for slot in view.slots {
    guard let option = form.choices[slotSignature(slot)], option < slot.proposals.count else {
      return .failed(.choicesRequired)
    }
    let key = (slot.key ?? "").isEmpty ? nil : slot.key
    choices.append(CombinedChoiceBody(field: slot.field, key: key, option: option))
  }
  let references = view.entries.map { PendingReference(type: $0.type, id: $0.id, state: $0.state) }
  let decisions: [EntryDecision]
  switch parseEntryDecisions(entries: references, form: form.raw) {
  case .decisions(let parsed):
    decisions = parsed.map {
      EntryDecision(
        type: $0.type, id: $0.id, decision: $0.decision,
        comment: $0.comment.map { String($0.prefix(CombinedForm.maxCommentLength)) })
    }
  case .stale: return .stale
  case .incomplete: return .failed(.decisionsRequired)
  }
  let versions = Set(view.submissions.map(\.version))
  let missing = versionsWithNothingApplied(view, choices: form.choices).filter {
    form.modes[$0] == nil
  }
  if !missing.isEmpty { return .modeRequired(missing) }
  return .body(
    CombinedDecisionBody(
      token: view.token, choices: choices,
      modes: Dictionary(
        uniqueKeysWithValues: form.modes.filter { versions.contains($0.key) }.map {
          ("\($0.key)", $0.value)
        }),
      notes: Dictionary(
        uniqueKeysWithValues: form.notes.filter { versions.contains($0.key) }.map {
          ("\($0.key)", $0.value)
        }),
      decisions: decisions.isEmpty ? nil : decisions))
}

struct CombinedUnavailableContext: Content {
  let backURL: String
  let user: LeafUser
  let meta: PageMeta
}

/// `POST /<plural>/:id/review/preview`: what a decision would do, stored nowhere.
struct CombinedPreview: Decodable, Sendable, Equatable {
  struct Content: Decodable, Sendable, Equatable {
    let field: String
    let key: String?
    let content: JSONValue?

    init(from decoder: Decoder) throws {
      let container = try decoder.container(keyedBy: Keys.self)
      field = try container.decodeIfPresent(String.self, forKey: .field) ?? ""
      key = try container.decodeIfPresent(String.self, forKey: .key)
      content = try container.decodeIfPresent(JSONValue.self, forKey: .content)
    }

    private enum Keys: String, CodingKey { case field, key, content }
  }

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

  struct Submission: Decodable, Sendable, Equatable {
    /// 0 when catalog-api sent none; such a submission is dropped from the page.
    let version: Int
    /// What the submission becomes: `partially_accepted`, `returned`, or `rejected`.
    let state: String
    let changes: [Change]

    init(from decoder: Decoder) throws {
      let container = try decoder.container(keyedBy: Keys.self)
      version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 0
      state = try container.decodeIfPresent(String.self, forKey: .state) ?? ""
      changes = try container.decodeIfPresent([Change].self, forKey: .changes) ?? []
    }

    private enum Keys: String, CodingKey { case version, state, changes }
  }

  let changesCurrent: Bool
  /// The submission that goes live as it is.
  let promotedVersion: Int?
  let creditsChanged: Bool
  let result: [Content]
  let coverFrom: String?
  let samplesFrom: [String]
  let submissions: [Submission]

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: Keys.self)
    changesCurrent = try container.decodeIfPresent(Bool.self, forKey: .changesCurrent) ?? false
    promotedVersion = try container.decodeIfPresent(Int.self, forKey: .promotedVersion)
    creditsChanged = try container.decodeIfPresent(Bool.self, forKey: .creditsChanged) ?? false
    result = try container.decodeIfPresent([Content].self, forKey: .result) ?? []
    coverFrom = try container.decodeIfPresent(String.self, forKey: .coverFrom)
    samplesFrom = try container.decodeIfPresent([String].self, forKey: .samplesFrom) ?? []
    submissions =
      (try container.decodeIfPresent([Submission].self, forKey: .submissions) ?? []).filter {
        $0.version != 0
      }
  }

  private enum Keys: String, CodingKey {
    case changesCurrent, promotedVersion, creditsChanged, result, coverFrom, samplesFrom,
      submissions
  }
}

enum CombinedPreviewOutcome: Equatable {
  case preview(CombinedPreview)
  case signInRequired
  case failed(CombinedFailure)

  static func classify(status: HTTPStatus, body: Data) -> CombinedPreviewOutcome {
    if status == .ok {
      guard let preview = try? JSONDecoder().decode(CombinedPreview.self, from: body) else {
        return .failed(.unavailable)
      }
      return .preview(preview)
    }
    // The refusals are the decision's own.
    switch CombinedOutcome.classify(status: status, body: body) {
    case .signInRequired: return .signInRequired
    case .failed(let failure): return .failed(failure)
    case .done: return .failed(.unavailable)
    }
  }
}

/// A fingerprint of everything a decision sends, so Apply can be tied to the preview that showed
/// it. It is a consistency check for the reviewer, not security: it is unkeyed, anyone can compute
/// it, and catalog-api still validates the real decision.
func decisionFingerprint(_ body: CombinedDecisionBody) -> String {
  let encoder = JSONEncoder()
  encoder.outputFormatting = [.sortedKeys]
  var hash: UInt64 = 0xcbf2_9ce4_8422_2325
  // An encode failure gives a value no form can carry back, so Apply is refused.
  guard let encoded = try? encoder.encode(body) else { return UUID().uuidString }
  for byte in encoded {
    hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3
  }
  return String(hash, radix: 16)
}
