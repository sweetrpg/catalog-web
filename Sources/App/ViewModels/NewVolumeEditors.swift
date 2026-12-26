import Vapor

/// The tags picker, credits dialog and properties editor on the new-volume page, for shared-web's
/// `tags-picker.js`, `credits-dialog.js` and `properties-editor.js`.
struct NewVolumeEditors: Content {
  var tagOptionsJSON = "[]"
  var selectedTags: [String] = []
  var canAddTag = false
  var personOptionsJSON = "[]"
  var contributionTypeOptionsJSON = "[]"
  var canAddContributionType = false
  var selectedCredits: [LeafSelectedCredit] = []
  var propertyNameOptionsJSON = "[]"
  var canAddPropertyName = false
  var selectedProperties: [LeafProperty] = []

  static func encode(_ values: [String]) -> String {
    (try? JSONEncoder().encode(values)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
  }

  /// Credits from the session, each person resolved by name; a person missing from the options
  /// gets `unknown`. Entries without both fields are dropped.
  static func selectedCredits(
    entries: [[String: String]], people: [(id: String, name: String)], unknown: String
  ) -> [LeafSelectedCredit] {
    let byID = Dictionary(people.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
    return entries.compactMap { entry in
      guard let personId = entry["personId"], let type = entry["contributionType"] else {
        return nil
      }
      return LeafSelectedCredit(
        personId: personId, personName: byID[personId] ?? unknown, contributionType: type)
    }
  }

  /// Properties from the session; `label` turns a stored key into its display label.
  static func selectedProperties(
    entries: [[String: String]], label: (String) -> String
  ) -> [LeafProperty] {
    entries.compactMap { entry in
      guard let name = entry["name"], let value = entry["value"] else { return nil }
      return LeafProperty(
        name: name, value: value, displayLabel: label(name), kind: entry["kind"] ?? "string")
    }
  }

  /// Fetches the vocabularies and people (each fails open to empty) and reads the caller's
  /// session selection.
  static func make(req: Request, session: EditSession?, user: SessionUser) async
    -> NewVolumeEditors
  {
    async let people = try? req.catalogAPI.fetchPersonOptions()
    async let types = try? req.catalogAPI.fetchVocabulary(
      type: "contribution-type", token: user.accessToken)
    async let names = try? req.catalogAPI.fetchVocabulary(
      type: "property-name", token: user.accessToken)
    async let tags = try? req.catalogAPI.fetchVocabulary(type: "tag", token: user.accessToken)
    let personList = await NewVolumePickers.withOwnPending(
      await people ?? [], type: "person", req: req, token: user.accessToken)
    let canAdd = canCreateVocabularyValue(user.roles)
    let unknownPerson = I18n.table(for: req)["volume_new.unknown_person"] ?? "Unknown person"

    return NewVolumeEditors(
      tagOptionsJSON: encode(await tags ?? []),
      selectedTags: session?.stringArrayField("tags") ?? [],
      canAddTag: canAdd,
      personOptionsJSON: NewVolumePickers.encode(personList),
      contributionTypeOptionsJSON: encode(await types ?? []),
      canAddContributionType: canAdd,
      selectedCredits: selectedCredits(
        entries: session?.objectArrayField("credits") ?? [], people: personList,
        unknown: unknownPerson),
      propertyNameOptionsJSON: encode(await names ?? []),
      canAddPropertyName: canAdd,
      selectedProperties: selectedProperties(
        entries: session?.objectArrayField("properties") ?? [],
        label: { (try? propertyDisplayLabel($0, req: req)) ?? $0 }))
  }
}
