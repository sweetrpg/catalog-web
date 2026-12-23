import Foundation

/// What catalog-api could not attach to a volume just created, kept server side for the one page
/// load that follows the redirect (a long query string would put names in the address bar).
struct CreatedNotice: Codable, Sendable, Equatable {
  /// `X-Missing-Credit` values: `<personId>:<url-escaped type>`.
  var credits: [String]
  /// `X-Unattached-Asset` values: `cover:<id>` or `sample:<id>`.
  var assets: [String]

  static let ttlSeconds = 300

  static func key(_ token: String) -> String { "catalog:created-notice:\(token)" }

  /// A token a visitor could not have made up: only a UUID is looked up.
  static func validToken(_ raw: String?) -> String? {
    raw.flatMap { UUID(uuidString: $0) }.map(\.uuidString)
  }
}

/// One line per credit that was not saved: "Name, Type". A person that can't be named reads as
/// `unknownPerson`; an entry that isn't `<id>:<type>` is dropped (the count notice still shows).
func missingCreditLines(
  _ raw: [String], names: [String: String], unknownPerson: String
) -> [String] {
  raw.compactMap { value in
    guard let colon = value.firstIndex(of: ":") else { return nil }
    let id = String(value[..<colon])
    let type = String(value[value.index(after: colon)...]).removingPercentEncoding ?? ""
    let name = names[id] ?? unknownPerson
    return type.isEmpty ? name : "\(name), \(type)"
  }
}

/// One line per image that was not attached: the cover, or "Sample N" counting samples in the
/// order catalog-api listed them. Anything else is dropped.
func unattachedAssetLines(_ raw: [String], cover: String, samplePrefix: String) -> [String] {
  var samples = 0
  return raw.compactMap { value in
    if value.hasPrefix("cover:") { return cover }
    if value.hasPrefix("sample:") {
      samples += 1
      return "\(samplePrefix) \(samples)"
    }
    return nil
  }
}
