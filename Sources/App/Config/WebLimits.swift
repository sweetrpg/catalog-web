import Vapor

/// How much of each field a draft may hold. Lengths count Unicode scalars (what Go calls runes),
/// so a sequence that shows as one character can still count as several. These are this app's own limits, chosen so a saved
/// session stays small; catalog-api has none today and may adopt the same numbers later. A value
/// over a limit is refused whole, never cut, so nothing a user typed is silently lost.
enum WebLimits {
  static let titleRunes = 300
  static let descriptionRunes = 20_000
  static let notesRunes = 20_000
  static let tags = 50
  static let tagRunes = 64
  static let properties = 100
  static let propertyNameRunes = 100
  static let propertyValueRunes = 1_000
  static let credits = 200
  static let ids = 100

  /// What was over a limit: which field, and the limit that was passed.
  struct Failure: Equatable {
    enum Kind: Equatable {
      case tooLong
      case tooMany
    }
    let field: String
    let kind: Kind
    let limit: Int
  }

  private static func long(_ field: String, _ value: String?, _ limit: Int) -> Failure? {
    (value?.unicodeScalars.count ?? 0) > limit
      ? Failure(field: field, kind: .tooLong, limit: limit) : nil
  }

  private static func many(_ field: String, _ count: Int?, _ limit: Int) -> Failure? {
    (count ?? 0) > limit ? Failure(field: field, kind: .tooMany, limit: limit) : nil
  }

  static func fields(title: String?, description: String?, notes: String?, tags: [String]?)
    -> Failure?
  {
    long("title", title, titleRunes) ?? long("description", description, descriptionRunes)
      ?? long("notes", notes, notesRunes) ?? many("tags", tags?.count, Self.tags)
      ?? tags?.lazy.compactMap { long("tags", $0, tagRunes) }.first
  }

  static func associations(_ lists: [[String]?]) -> Failure? {
    lists.lazy.compactMap { many("associations", $0?.count, ids) }.first
  }

  static func credits(count: Int) -> Failure? { many("credits", count, credits) }

  static func properties(_ entries: [(name: String, value: String)]) -> Failure? {
    many("properties", entries.count, properties)
      ?? entries.lazy.compactMap {
        long("properties", $0.name, propertyNameRunes)
          ?? long("properties", $0.value, propertyValueRunes)
      }.first
  }
}

extension Request {
  /// Refuses a save that is over a limit with a message that names the field, as a form error
  /// (never a status the ingress would replace). Nothing has been written when this throws.
  func enforce(_ failure: WebLimits.Failure?) throws {
    guard let failure else { return }
    let table = I18n.table(for: self)
    let field = table["draft.field_\(failure.field)"] ?? failure.field
    let key = failure.kind == .tooLong ? "draft.err_too_long" : "draft.err_too_many"
    let template = table[key] ?? "\(field) is over its limit"
    throw Abort(
      formErrorStatus,
      reason: template.replacingOccurrences(of: "{field}", with: field)
        .replacingOccurrences(of: "{limit}", with: "\(failure.limit)"))
  }
}
