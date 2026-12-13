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
        #expect(body.contains("aria-describedby=\"title-error\""))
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
}
