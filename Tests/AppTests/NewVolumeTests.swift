import Foundation
import Testing
import VaporTesting

@testable import App

@Suite("New volume page")
struct NewVolumeTests {
  private func browseContext(req: Request, canAdd: Bool) async -> BrowseContext {
    BrowseContext(
      query: "", noActiveTag: true, tagCloud: [], volumes: [], noResults: true, canAdd: canAdd,
      pagination: LeafPagination(
        currentPage: 1, totalPages: 1, hasMultiplePages: false, hasPrev: false, hasNext: false,
        prevURL: "", nextURL: "", pages: []),
      user: nil, meta: await PageMeta.make(req))
  }

  private func newContext(
    req: Request, reviewed: Bool, titleError: Bool, sessionAvailable: Bool = true,
    title: String = ""
  ) async -> NewVolumeContext {
    NewVolumeContext(
      title: title, description: "", notes: "", titleError: titleError, reviewed: reviewed,
      sessionAvailable: sessionAvailable,
      user: LeafUser(
        SessionUser(
          sub: "abc", name: "Sub", email: nil, roles: ["submitter"], accessToken: "t",
          expiry: Date().addingTimeInterval(3600))),
      meta: await PageMeta.make(req))
  }

  @Test("browse shows Add volume when canAdd, including with an empty list")
  func browseShowsAddVolume() async throws {
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-browse-add") { req async throws -> View in
        try await req.view.render("volumes/browse", await browseContext(req: req, canAdd: true))
      }
      try await app.testing().test(.GET, "test-browse-add") { res in
        #expect(res.body.string.contains("/volumes/new\">Add volume</a>"))
      }
    }
  }

  @Test("new page has an h1, a named property select and a named avatar trigger")
  func newPageAccessibleNames() async throws {
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-new-a11y") { req async throws -> View in
        try await req.view.render(
          "volumes/new", await newContext(req: req, reviewed: false, titleError: false))
      }
      try await app.testing().test(.GET, "test-new-a11y") { res in
        let body = res.body.string
        #expect(body.contains("<h1>Add volume</h1>"))
        #expect(!body.contains("<h3"))
        #expect(
          body.contains("data-property=\"name-select\" aria-label=\"Select a property"))
        #expect(body.contains("class=\"avatar-menu-trigger\" aria-label=\"Account menu\""))
      }
    }
  }

  @Test("browse hides Add volume without a write role")
  func browseHidesAddVolume() async throws {
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-browse-noadd") { req async throws -> View in
        try await req.view.render("volumes/browse", await browseContext(req: req, canAdd: false))
      }
      try await app.testing().test(.GET, "test-browse-noadd") { res in
        #expect(!res.body.string.contains("Add volume"))
      }
    }
  }

  @Test("signed-out visitor is redirected to login with a return path")
  func signedOutRedirectsToLogin() async throws {
    try await withApp { app in
      app.views.use(.leaf)
      try app.register(collection: NewVolumeController())
      try await app.testing().test(.GET, "volumes/new") { res in
        #expect(res.status == .seeOther)
        let location = res.headers.first(name: .location) ?? ""
        #expect(location.hasPrefix("/auth/login?return_to="))
        #expect(location.contains("volumes"))
      }
    }
  }

  @Test("a submitter's form says the volume will be reviewed")
  func submitterSeesReviewNotice() async throws {
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-new-submitter") { req async throws -> View in
        try await req.view.render(
          "volumes/new", await newContext(req: req, reviewed: true, titleError: false))
      }
      try await app.testing().test(.GET, "test-new-submitter") { res in
        #expect(res.body.string.contains("will be reviewed before it appears"))
      }
    }
  }

  @Test("an editor's form has no review notice")
  func editorSeesNoReviewNotice() async throws {
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-new-editor") { req async throws -> View in
        try await req.view.render(
          "volumes/new", await newContext(req: req, reviewed: false, titleError: false))
      }
      try await app.testing().test(.GET, "test-new-editor") { res in
        #expect(!res.body.string.contains("will be reviewed"))
      }
    }
  }

  @Test("an empty title shows an error linked to the field")
  func titleErrorIsAssociated() async throws {
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-new-error") { req async throws -> View in
        try await req.view.render(
          "volumes/new", await newContext(req: req, reviewed: false, titleError: true))
      }
      try await app.testing().test(.GET, "test-new-error") { res in
        let body = res.body.string
        #expect(body.contains("aria-describedby=\"title-error title-duplicates\""))
        #expect(body.contains("id=\"title-error\""))
      }
    }
  }

  @Test("a resumed draft restores the saved title and wires autosave")
  func resumedDraftRestoresValues() async throws {
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-new-resume") { req async throws -> View in
        try await req.view.render(
          "volumes/new",
          await newContext(req: req, reviewed: false, titleError: false, title: "Dungeon World"))
      }
      try await app.testing().test(.GET, "test-new-resume") { res in
        let body = res.body.string
        #expect(body.contains("value=\"Dungeon World\""))
        #expect(body.contains("data-session-fields-url=\"/volumes/new/edit/session/fields\""))
        #expect(body.contains("session-autosave.js"))
      }
    }
  }

  @Test("with the session store down the form renders, says so, and has no autosave")
  func sessionStoreDown() async throws {
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-new-nostore") { req async throws -> View in
        try await req.view.render(
          "volumes/new",
          await newContext(req: req, reviewed: false, titleError: false, sessionAvailable: false))
      }
      try await app.testing().test(.GET, "test-new-nostore") { res in
        let body = res.body.string
        #expect(res.status == .ok)
        #expect(body.contains("Drafts and uploads are unavailable"))
        #expect(!body.contains("data-session-autosave"))
        #expect(!body.contains("session-autosave.js"))
      }
    }
  }

  @Test("the conflict page treats a saved new volume as the unsaved volume")
  func conflictPageHandlesNewSession() async throws {
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-conflict-new") { req async throws -> View in
        try await req.view.render(
          "edit-session-conflict",
          EditSessionConflictContext(
            volumeID: "abc", volumeTitle: "Rusthaven", otherVolumeID: "new",
            otherVolumeTitle: "a new volume", otherStagedCoverPath: "", user: nil,
            meta: await PageMeta.make(req)))
      }
      try await app.testing().test(.GET, "test-conflict-new") { res in
        let body = res.body.string
        #expect(body.contains("href=\"/volumes/new\""))
        #expect(!body.contains("/volumes/new/edit"))
      }
    }
  }

  private func session(_ recordID: String) -> EditSession {
    EditSession(
      recordId: recordID, fields: ["title": .string("kept")], stagedCoverAssetId: nil,
      sampleAssetIds: nil, createdAt: Date(timeIntervalSince1970: 1),
      updatedAt: Date(timeIntervalSince1970: 1))
  }

  @Test("the first autosave for a new volume starts a session without one stored")
  func firstAutosaveStartsNewSession() {
    let started = autosaveTarget(stored: nil, volumeID: "new", now: Date(timeIntervalSince1970: 5))
    #expect(started?.recordId == "new")
    #expect(started?.fields.isEmpty == true)
  }

  @Test("autosave for an existing volume needs its session to exist")
  func autosaveForVolumeWithoutSessionIsRefused() {
    #expect(autosaveTarget(stored: nil, volumeID: "abc", now: Date()) == nil)
  }

  @Test("autosave keeps a stored session for the same record")
  func autosaveKeepsMatchingSession() {
    let target = autosaveTarget(stored: session("new"), volumeID: "new", now: Date())
    #expect(target?.fields["title"] == .string("kept"))
  }

  @Test("autosave never reuses a session stored for another record")
  func autosaveRefusesOtherRecordsSession() {
    #expect(autosaveTarget(stored: session("abc"), volumeID: "new", now: Date()) == nil)
    #expect(autosaveTarget(stored: session("new"), volumeID: "abc", now: Date()) == nil)
  }

  @Test("an unreachable store is reported unavailable")
  func unreachableStoreIsUnavailable() async {
    let available = await sessionStoreAvailable(configured: true) { false }
    #expect(!available)
  }

  @Test("a reachable store is reported available")
  func reachableStoreIsAvailable() async {
    let available = await sessionStoreAvailable(configured: true) { true }
    #expect(available)
  }

  @Test("an unconfigured store is unavailable and is not probed")
  func unconfiguredStoreIsNotProbed() async {
    nonisolated(unsafe) var probed = false
    let available = await sessionStoreAvailable(configured: false) {
      probed = true
      return true
    }
    #expect(!available)
    #expect(!probed)
  }

  private func pickerContext(req: Request, available: Bool, canCreate: Bool) async
    -> NewVolumeContext
  {
    let publisher = LeafEntityPicker(
      kind: "publisher", fieldKey: "publisherIds", heading: "Publishers",
      addTitle: "Add a publisher",
      placeholder: "Search publishers...", optionsJSON: "[{\"id\":\"p1\",\"name\":\"Alpha\"}]",
      selected: [LeafNamedOption(id: "p1", name: "Alpha")], canCreate: canCreate,
      createLabel: "Create new publisher...")
    return NewVolumeContext(
      title: "", description: "", notes: "", titleError: false, reviewed: false,
      sessionAvailable: available, pickers: [publisher], popups: [],
      canCreateEntities: false,
      user: LeafUser(
        SessionUser(
          sub: "abc", name: "Sub", email: nil, roles: ["editor"], accessToken: "t",
          expiry: Date().addingTimeInterval(3600))),
      meta: await PageMeta.make(req))
  }

  @Test("the page renders each entity picker for entity-picker.js with its session field key")
  func rendersEntityPickers() async throws {
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-new-pickers") { req async throws -> View in
        try await req.view.render(
          "volumes/new", await pickerContext(req: req, available: true, canCreate: true))
      }
      try await app.testing().test(.GET, "test-new-pickers") { res in
        let body = res.body.string
        #expect(body.contains("data-entity-picker"))
        #expect(body.contains("data-field-key=\"publisherIds\""))
        #expect(body.contains("data-session-url=\"/volumes/new/edit/session/associations\""))
        #expect(body.contains("data-can-create=\"true\""))
        #expect(body.contains("entity-picker.js"))
        #expect(body.contains("<template data-chip-template>"))
      }
    }
  }

  @Test("a saved selection renders as a chip with a labelled remove button")
  func rendersSelectedChip() async throws {
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-new-chip") { req async throws -> View in
        try await req.view.render(
          "volumes/new", await pickerContext(req: req, available: true, canCreate: false))
      }
      try await app.testing().test(.GET, "test-new-chip") { res in
        let body = res.body.string
        #expect(body.contains("data-id=\"p1\" data-name=\"Alpha\""))
        #expect(body.contains("aria-label=\"Remove Alpha\""))
      }
    }
  }

  @Test("with the session store down there are no pickers and no picker script")
  func noPickersWithoutSession() async throws {
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-new-nopickers") { req async throws -> View in
        try await req.view.render(
          "volumes/new", await pickerContext(req: req, available: false, canCreate: true))
      }
      try await app.testing().test(.GET, "test-new-nopickers") { res in
        let body = res.body.string
        #expect(!body.contains("data-entity-picker"))
        #expect(!body.contains("entity-picker.js"))
      }
    }
  }

  @Test("selected ids resolve to option names, unknown ones to the fallback label")
  func selectedOptionsResolve() {
    let chips = NewVolumePickers.selectedOptions(
      ids: ["p2", "gone"], options: [(id: "p1", name: "Alpha"), (id: "p2", name: "Beta")],
      unknown: "Unknown publisher")
    #expect(chips.map(\.name) == ["Beta", "Unknown publisher"])
  }

  @Test("options encode as the id and name JSON the picker script reads")
  func optionsEncode() throws {
    let json = NewVolumePickers.encode([(id: "p1", name: "Alpha")])
    let decoded = try JSONDecoder().decode([LeafNamedOption].self, from: Data(json.utf8))
    #expect(decoded.map(\.id) == ["p1"])
    #expect(decoded.map(\.name) == ["Alpha"])
  }

  private func editorsContext(req: Request, available: Bool) async -> NewVolumeContext {
    var editors = NewVolumeEditors()
    editors.selectedTags = ["horror"]
    editors.canAddTag = true
    editors.canAddContributionType = true
    editors.canAddPropertyName = true
    editors.selectedCredits = [
      LeafSelectedCredit(personId: "u1", personName: "Ann", contributionType: "Author")
    ]
    editors.selectedProperties = [
      LeafProperty(name: "page-count", value: "64", displayLabel: "Page Count", kind: "string")
    ]
    return NewVolumeContext(
      title: "", description: "", notes: "", titleError: false, reviewed: false,
      sessionAvailable: available, editors: editors,
      user: LeafUser(
        SessionUser(
          sub: "abc", name: "Sub", email: nil, roles: ["editor"], accessToken: "t",
          expiry: Date().addingTimeInterval(3600))),
      meta: await PageMeta.make(req))
  }

  @Test(
    "the page renders the tags, credits, and properties editors with the hooks their scripts need")
  func rendersEditors() async throws {
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-new-editors") { req async throws -> View in
        try await req.view.render("volumes/new", await editorsContext(req: req, available: true))
      }
      try await app.testing().test(.GET, "test-new-editors") { res in
        let body = res.body.string
        #expect(body.contains("data-tags-picker"))
        #expect(body.contains("data-credits-dialog"))
        #expect(body.contains("data-properties-editor"))
        for hook in [
          "open", "dialog", "person-filter", "person-results", "type-select", "confirm", "cancel",
          "pending", "save-error", "person-options", "type-options", "new-type", "add-type",
          "add-type-error",
        ] {
          #expect(body.contains("data-credits=\"\(hook)\""), "credits hook \(hook)")
        }
        for hook in [
          "name-select", "value-input", "add", "name-options", "new-name", "add-name",
          "add-name-error",
        ] {
          #expect(body.contains("data-property=\"\(hook)\""), "property hook \(hook)")
        }
        for name in ["tags-picker.js", "credits-dialog.js", "properties-editor.js"] {
          #expect(body.contains(name))
        }
        #expect(body.contains("data-credit-chip-template"))
        #expect(body.contains("data-pending-chip-template"))
      }
    }
  }

  @Test("saved tags, credits, and properties render as chips with labelled remove buttons")
  func rendersSavedEditorChips() async throws {
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-new-editor-chips") { req async throws -> View in
        try await req.view.render("volumes/new", await editorsContext(req: req, available: true))
      }
      try await app.testing().test(.GET, "test-new-editor-chips") { res in
        let body = res.body.string
        #expect(body.contains("data-name=\"horror\""))
        #expect(body.contains("aria-label=\"Remove horror\""))
        #expect(body.contains("data-person-id=\"u1\""))
        #expect(body.contains("Ann \u{2014} Author"))
        #expect(body.contains("aria-label=\"Remove Ann\""))
        #expect(body.contains("data-value=\"64\""))
        #expect(body.contains("Page Count: 64"))
      }
    }
  }

  @Test("without a session there are no editors and no editor scripts")
  func noEditorsWithoutSession() async throws {
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-new-noeditors") { req async throws -> View in
        try await req.view.render("volumes/new", await editorsContext(req: req, available: false))
      }
      try await app.testing().test(.GET, "test-new-noeditors") { res in
        let body = res.body.string
        #expect(!body.contains("data-tags-picker"))
        #expect(!body.contains("data-credits-dialog"))
        #expect(!body.contains("data-properties-editor"))
        #expect(!body.contains("credits-dialog.js"))
      }
    }
  }

  @Test("session credits resolve person names; unknown people and incomplete entries are handled")
  func selectedCreditsResolve() {
    let credits = NewVolumeEditors.selectedCredits(
      entries: [
        ["personId": "u1", "contributionType": "Author"],
        ["personId": "gone", "contributionType": "Artist"],
        ["personId": "u1"],
      ],
      people: [(id: "u1", name: "Ann")], unknown: "Unknown person")
    #expect(credits.map(\.personName) == ["Ann", "Unknown person"])
    #expect(credits.map(\.contributionType) == ["Author", "Artist"])
  }

  @Test("session properties get a display label and default to kind string")
  func selectedPropertiesLabel() {
    let properties = NewVolumeEditors.selectedProperties(
      entries: [["name": "page-count", "value": "64"], ["name": "x"]], label: { "L:\($0)" })
    #expect(properties.map(\.displayLabel) == ["L:page-count"])
    #expect(properties.map(\.kind) == ["string"])
  }
}
