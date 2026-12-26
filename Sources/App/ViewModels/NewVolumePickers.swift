import Vapor

/// One entity picker on the new-volume page (system, publisher, studio, license), rendered by
/// `new.leaf` for shared-web's `entity-picker.js`. `fieldKey` is the session field the picker
/// posts its full id list under.
struct LeafEntityPicker: Content {
  let kind: String
  let fieldKey: String
  let heading: String
  let addTitle: String
  let placeholder: String
  let optionsJSON: String
  let selected: [LeafNamedOption]
  let canCreate: Bool
  let createLabel: String
}

/// Everything the new-volume page's entity pickers and create popups need.
struct NewVolumePickers {
  let pickers: [LeafEntityPicker]
  let popups: [LeafEntityCreatePopupConfig]
  let popupsEnabled: Bool

  /// A picker's chip label for an id the option list doesn't know, e.g. a record soft-deleted
  /// since the session saved it.
  static func selectedOptions(
    ids: [String], options: [(id: String, name: String)], unknown: String
  ) -> [LeafNamedOption] {
    let byID = Dictionary(options.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
    return ids.map { LeafNamedOption(id: $0, name: byID[$0] ?? unknown) }
  }

  /// `published` plus the caller's own pending records of `type`, marked "pending". A record
  /// that is already listed isn't repeated.
  static func withOwnPending(
    _ published: [(id: String, name: String)], type: String, req: Request, token: String
  ) async -> [(id: String, name: String)] {
    let marker = I18n.table(for: req)["common.pending_marker"] ?? "pending"
    let pending = await req.catalogAPI.fetchOwnPendingOptions(
      type: type, token: token, marker: marker)
    let known = Set(published.map(\.id))
    return published + pending.filter { !known.contains($0.id) }
  }

  static func encode(_ options: [(id: String, name: String)]) -> String {
    let named = options.map { LeafNamedOption(id: $0.id, name: $0.name) }
    return (try? JSONEncoder().encode(named)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
  }

  /// Fetches the option lists (each fails open to empty, so a catalog-api outage leaves an
  /// empty picker rather than a broken page) and builds the pickers from the caller's session.
  static func make(
    req: Request, session: EditSession?, roles: [String], token: String
  ) async -> NewVolumePickers {
    async let systems = req.catalogAPI.fetchSystemOptions()
    async let publishers = try? req.catalogAPI.fetchPublisherOptions()
    async let studios = try? req.catalogAPI.fetchStudioOptions()
    async let licenses = try? req.catalogAPI.fetchLicenseOptions()
    let (basePublishers, baseStudios, baseLicenses) = await (
      publishers ?? [], studios ?? [], licenses ?? []
    )
    async let ownPublishers = withOwnPending(
      basePublishers, type: "publisher", req: req, token: token)
    async let ownStudios = withOwnPending(baseStudios, type: "studio", req: req, token: token)
    async let ownLicenses = withOwnPending(baseLicenses, type: "license", req: req, token: token)
    let lists = await (systems, ownPublishers, ownStudios, ownLicenses)
    let l10n = I18n.table(for: req)
    let canCreate = canCreateEntities(roles)
    func text(_ key: String, _ fallback: String) -> String { l10n[key] ?? fallback }

    func picker(
      _ kind: String, _ fieldKey: String, _ options: [(id: String, name: String)],
      creatable: Bool
    ) -> LeafEntityPicker {
      LeafEntityPicker(
        kind: kind, fieldKey: fieldKey,
        heading: text("volume_new.\(kind)_heading", kind),
        addTitle: text("volume_new.\(kind)_add", kind),
        placeholder: text("volume_new.\(kind)_search", kind),
        optionsJSON: encode(options),
        selected: selectedOptions(
          ids: session?.stringArrayField(fieldKey) ?? [], options: options,
          unknown: text("volume_new.unknown_\(kind)", kind)),
        canCreate: creatable && canCreate,
        createLabel: creatable ? text("volume_edit.create_new_\(kind)", "") : "")
    }

    let notes = text("volume_edit.entity_notes_label", "Notes")
    let website = text("volume_edit.entity_website_label", "Website")
    let popups =
      canCreate
      ? [
        LeafEntityCreatePopupConfig(
          popupID: "publisher-create-popup",
          popupTitle: text("volume_edit.new_publisher_title", "New Publisher"),
          entityType: "publisher", volumeID: newVolumeRecordID,
          fields: [
            LeafEntityCreatePopupField(key: "notes", label: notes),
            LeafEntityCreatePopupField(key: "website", label: website),
          ]),
        LeafEntityCreatePopupConfig(
          popupID: "studio-create-popup",
          popupTitle: text("volume_edit.new_studio_title", "New Studio"),
          entityType: "studio", volumeID: newVolumeRecordID,
          fields: [
            LeafEntityCreatePopupField(key: "notes", label: notes),
            LeafEntityCreatePopupField(key: "website", label: website),
          ]),
        LeafEntityCreatePopupConfig(
          popupID: "person-create-popup",
          popupTitle: text("volume_edit.new_person_title", "New Person"),
          entityType: "person", volumeID: newVolumeRecordID,
          fields: [LeafEntityCreatePopupField(key: "notes", label: notes)]),
      ] : []

    return NewVolumePickers(
      pickers: [
        picker("system", "systemIds", lists.0, creatable: false),
        picker("publisher", "publisherIds", lists.1, creatable: true),
        picker("studio", "studioIds", lists.2, creatable: true),
        picker("license", "licenseIds", lists.3, creatable: false),
      ],
      popups: popups, popupsEnabled: canCreate)
  }
}
