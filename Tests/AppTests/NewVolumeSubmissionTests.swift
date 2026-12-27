import Foundation
import Testing
import VaporTesting

@testable import App

@Suite("New volume submission")
struct NewVolumeSubmissionTests {
  private func session(_ fields: [String: FieldValue]) -> EditSession {
    EditSession(
      recordId: "new", fields: fields, stagedCoverAssetId: nil, sampleAssetIds: nil,
      createdAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: 1))
  }

  private func classify(
    _ status: HTTPStatus, _ json: String = "{}", headers: HTTPHeaders = [:]
  ) -> CreateOutcome {
    CreateOutcome.classify(status: status, headers: headers, body: Data(json.utf8))
  }

  // MARK: body

  @Test("the body takes the three form fields and every session list")
  func bodyFromSession() {
    let body = CreateVolumeBody.make(
      title: "  Dungeon World ", description: "d", notes: "n",
      session: session([
        "tags": .stringArray(["horror"]),
        "publisherIds": .stringArray(["p1"]),
        "studioIds": .stringArray(["s1"]),
        "systemIds": .stringArray(["g1"]),
        "licenseIds": .stringArray(["l1"]),
        "credits": .objectArray([["personId": "u1", "contributionType": "Author"]]),
        "properties": .objectArray([["name": "page-count", "value": "64"]]),
      ]))
    #expect(body.title == "Dungeon World")
    #expect(body.tags == ["horror"])
    #expect(body.publisherIds == ["p1"])
    #expect(body.studioIds == ["s1"])
    #expect(body.systemIds == ["g1"])
    #expect(body.licenseIds == ["l1"])
    #expect(body.credits == [.init(personId: "u1", contributionType: "Author")])
    #expect(body.properties == [.init(name: "page-count", kind: "string", value: "64")])
  }

  @Test("without a session the body has only the form fields")
  func bodyWithoutSession() {
    let body = CreateVolumeBody.make(title: "T", description: "", notes: "", session: nil)
    #expect(body.tags.isEmpty)
    #expect(body.credits.isEmpty)
    #expect(body.licenseIds.isEmpty)
  }

  @Test("incomplete credits and properties are dropped")
  func bodyDropsIncomplete() {
    let body = CreateVolumeBody.make(
      title: "T", description: "", notes: "",
      session: session([
        "credits": .objectArray([["personId": "u1"]]),
        "properties": .objectArray([["name": "x"]]),
      ]))
    #expect(body.credits.isEmpty)
    #expect(body.properties.isEmpty)
  }

  @Test("the body encodes catalog-api's JSON keys")
  func bodyKeys() throws {
    let body = CreateVolumeBody.make(
      title: "T", description: "", notes: "",
      session: session(["publisherIds": .stringArray(["p1"])]))
    let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(body)) as? [String: Any]
    #expect((json?["publisherIds"] as? [String]) == ["p1"])
    for key in [
      "title", "description", "notes", "tags", "properties", "credits", "licenseIds",
      "coverAssetId", "sampleAssetIds",
    ] {
      #expect(json?[key] != nil, "missing \(key)")
    }
  }

  // MARK: outcomes

  @Test("201 reads the JSON:API id and counts the partial-failure headers")
  func publishedOutcome() {
    var headers = HTTPHeaders()
    headers.add(name: "X-Missing-Credit", value: "u1:Author")
    headers.add(name: "X-Unattached-Asset", value: "cover:c1")
    headers.add(name: "X-Unattached-Asset", value: "sample:s1")
    #expect(
      classify(.created, #"{"data":{"id":"v1","type":"volumes"}}"#, headers: headers)
        == .published(
          id: "v1", missingCredits: ["u1:Author"], unattachedAssets: ["cover:c1", "sample:s1"]))
  }

  @Test("202 reads the plain id")
  func submittedOutcome() {
    #expect(
      classify(.accepted, #"{"id":"v2","version":1,"state":"submitted"}"#) == .submitted(id: "v2"))
  }

  @Test("a success without an id is an unknown outcome, not a failure to retry")
  func successWithoutID() {
    #expect(classify(.created) == .failed(.outcomeUnknown))
    #expect(classify(.accepted) == .failed(.outcomeUnknown))
  }

  @Test(
    "error codes map to a failure",
    arguments: [
      (HTTPStatus.badRequest, "submission_cap_reached", CreateFailure.capReached),
      (.badRequest, "invalid_staged_asset", .invalidStagedAsset),
      (.badRequest, "unknown_reference", .unknownReference),
      (.badRequest, "unknown_vocabulary_value", .unknownVocabularyValue),
      (.badRequest, "sample_limit_exceeded", .sampleLimit),
      (.badRequest, "invalid_request", .invalidRequest),
      (.badRequest, "something_new", .invalidRequest),
      (.conflict, "draft_exists", .busy),
      (.conflict, "draft_busy", .busy),
      (.conflict, "staged_asset_changed", .stagedAssetChanged),
    ])
  func errorCodes(status: HTTPStatus, code: String, expected: CreateFailure) {
    #expect(classify(status, #"{"error":"\#(code)","message":"x"}"#) == .failed(expected))
  }

  @Test("401 and 403 mean the user cannot submit")
  func forbidden() {
    #expect(classify(.unauthorized) == .failed(.forbidden))
    #expect(classify(.forbidden) == .failed(.forbidden))
  }

  @Test("5xx, including the 503 for unset gating, is unavailable")
  func unavailable() {
    #expect(
      classify(.internalServerError, #"{"error":"cap_lookup_failed"}"#) == .failed(.unavailable))
    #expect(
      classify(.serviceUnavailable, #"{"error":"submission_gating_unset"}"#)
        == .failed(.unavailable))
  }

  @Test("a 504 may have created the volume, so it is an unknown outcome; 502 and 503 are not")
  func gatewayTimeoutIsUnknown() {
    #expect(classify(.gatewayTimeout) == .failed(.outcomeUnknown))
    #expect(classify(.badGateway) == .failed(.unavailable))
    #expect(classify(.serviceUnavailable) == .failed(.unavailable))
  }

  @Test("every failure has a message in en.json")
  func everyFailureHasAMessage() throws {
    let data = try Data(contentsOf: URL(fileURLWithPath: "Resources/Localizations/en.json"))
    let table = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    for failure in CreateFailure.allCases {
      #expect(table[failure.messageKey] != nil, "no string for \(failure.messageKey)")
    }
  }

  // MARK: page

  private func context(
    req: Request, error: String?, titleError: Bool = false
  ) async -> NewVolumeContext {
    NewVolumeContext(
      title: "Kept title", description: "", notes: "", titleError: titleError, reviewed: false,
      sessionAvailable: false, submitError: error,
      user: LeafUser(
        SessionUser(
          sub: "abc", name: "Sub", email: nil, roles: ["editor"], accessToken: "t",
          expiry: Date().addingTimeInterval(3600))),
      meta: await PageMeta.make(req))
  }

  @Test("the form has a submit button, the guard, and keeps the values after a failure")
  func formAfterFailure() async throws {
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-new-failed") { req async throws -> View in
        try await req.view.render(
          "volumes/new", await context(req: req, error: "Nope. Your entries are still here."))
      }
      try await app.testing().test(.GET, "test-new-failed") { res in
        let body = res.body.string
        #expect(body.contains("type=\"submit\""))
        #expect(body.contains("data-submit-guard"))
        #expect(body.contains("submit-guard.js"))
        #expect(body.contains("role=\"alert\""))
        #expect(body.contains("Nope. Your entries are still here."))
        #expect(body.contains("value=\"Kept title\""))
      }
    }
  }

  @Test("without a failure there is no error banner")
  func noBannerWithoutFailure() async throws {
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-new-clean") { req async throws -> View in
        try await req.view.render("volumes/new", await context(req: req, error: nil))
      }
      try await app.testing().test(.GET, "test-new-clean") { res in
        #expect(!res.body.string.contains("banner-warning"))
      }
    }
  }

  @Test("the submitted page confirms the review and links back to the catalog")
  func submittedPage() async throws {
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-new-submitted") { req async throws -> View in
        try await req.view.render(
          "volumes/new-submitted",
          NewVolumeSubmittedContext(
            user: LeafUser(
              SessionUser(
                sub: "abc", name: "Sub", email: nil, roles: ["submitter"], accessToken: "t",
                expiry: Date().addingTimeInterval(3600))),
            meta: await PageMeta.make(req)))
      }
      try await app.testing().test(.GET, "test-new-submitted") { res in
        let body = res.body.string
        #expect(body.contains("Submitted for review"))
        #expect(body.contains(#"href="/my-submissions""#))
        #expect(body.contains("/browse"))
      }
    }
  }

  @Test("the body carries the staged cover and samples from the session")
  func bodyCarriesStagedAssets() {
    var staged = session([:])
    staged.stagedCoverAssetId = "auth0-abc-5"
    staged.sampleAssetIds = ["auth0-abc-6", "auth0-abc-7"]
    let body = CreateVolumeBody.make(title: "T", description: "", notes: "", session: staged)
    #expect(body.coverAssetId == "auth0-abc-5")
    #expect(body.sampleAssetIds == ["auth0-abc-6", "auth0-abc-7"])
    let none = CreateVolumeBody.make(title: "T", description: "", notes: "", session: nil)
    #expect(none.coverAssetId.isEmpty)
    #expect(none.sampleAssetIds.isEmpty)
  }

  @Test(
    "a staged id must be the caller's own name with a numeric suffix",
    arguments: [
      ("auth0-abc-1732", false, true), ("auth0-abc", false, false), ("auth0-abc", true, true),
      ("auth0-abc-", false, false), ("auth0-abc-x", false, false), ("auth0-abc-1-0", false, false),
      ("auth0-abcd-1", false, false), ("auth0-other-1", false, false), ("", true, false),
    ] as [(String, Bool, Bool)])
  func ownedStagedIDs(id: String, allowBare: Bool, expected: Bool) {
    #expect(isOwnedStagedID(id, owner: "auth0-abc", allowBare: allowBare) == expected)
  }

  private func uploadContext(req: Request, staged: Bool) async -> NewVolumeContext {
    NewVolumeContext(
      title: "", description: "", notes: "", titleError: false, reviewed: true,
      sessionAvailable: true, userSub: "auth0-abc", stagedCoverId: staged ? "auth0-abc-5" : "",
      stagedSamples: staged
        ? [LeafStagedAsset(id: "auth0-abc-6", path: "asset/sample-staged/auth0-abc-6")] : [],
      user: LeafUser(
        SessionUser(
          sub: "auth0|abc", name: "Sub", email: nil, roles: ["submitter"], accessToken: "t",
          expiry: Date().addingTimeInterval(3600))),
      meta: await PageMeta.make(req))
  }

  @Test("a submitter's page has the cover and samples controls with every hook the scripts need")
  func rendersUploads() async throws {
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-new-uploads") { req async throws -> View in
        try await req.view.render("volumes/new", await uploadContext(req: req, staged: false))
      }
      try await app.testing().test(.GET, "test-new-uploads") { res in
        let body = res.body.string
        #expect(body.contains("data-cover-upload"))
        let titleAt = body.range(of: #"id="title""#)?.lowerBound
        let coverAt = body.range(of: "data-cover-upload")?.lowerBound
        #expect(titleAt != nil && coverAt != nil && titleAt! < coverAt!)
        // The placement rule lives in shared-web's edit.css, keyed on these two classes.
        #expect(body.contains(#"class="new-volume-page detail-layout""#))
        #expect(body.contains(#"class="new-volume-main""#))
        #expect(body.contains("/static/css/catalog/edit.css"))
        #expect(!body.contains(".file-input-hidden {"))
        #expect(!body.contains("grid-column"))
        #expect(body.contains("data-samples-upload"))
        #expect(body.contains(#"data-text-uploading="Uploading cover...""#))
        #expect(body.contains(#"data-text-uploaded="Sample uploaded""#))
        #expect(body.contains(#"data-cover="status" aria-live="polite""#))
        #expect(body.contains(#"<progress data-samples="progress" hidden>"#))
        // The file inputs stay focusable: visually hidden, never `hidden`.
        for id in ["cover-upload-input", "sample-upload-input"] {
          let tag = try #require(
            body.range(of: #"<input type="file" id="\#(id)"[^>]*>"#, options: .regularExpression))
          #expect(body[tag].contains(#"class="file-input-hidden""#))
          #expect(!body[tag].contains(" hidden"))
        }
        #expect(body.contains("data-user-sub=\"auth0-abc\""))
        #expect(body.contains("data-discard-form-id=\"new-volume-discard\""))
        #expect(body.contains("id=\"new-volume-discard\""))
        for hook in ["image", "input", "remove", "error"] {
          #expect(body.contains("data-cover=\"\(hook)\""), "cover hook \(hook)")
        }
        for hook in ["input", "list", "error", "trigger"] {
          #expect(body.contains("data-samples=\"\(hook)\""), "samples hook \(hook)")
        }
        #expect(body.contains("data-sample-chip-template"))
        #expect(body.contains("cover-upload.js"))
        #expect(body.contains("samples-upload.js"))
        #expect(body.contains("data-staged-id=\"\""))
      }
    }
  }

  @Test("a staged cover and samples from the session show on the page")
  func rendersStagedUploads() async throws {
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-new-staged") { req async throws -> View in
        try await req.view.render("volumes/new", await uploadContext(req: req, staged: true))
      }
      try await app.testing().test(.GET, "test-new-staged") { res in
        let body = res.body.string
        #expect(body.contains("data-staged-id=\"auth0-abc-5\""))
        #expect(body.contains("/asset/cover-staged/auth0-abc-5"))
        #expect(body.contains("data-id=\"auth0-abc-6\""))
        #expect(body.contains("/asset/sample-staged/auth0-abc-6"))
      }
    }
  }

  @Test("the page uses the edit page's layout, with one action row for submit and discard")
  func layoutMatchesEditPage() async throws {
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-new-layout") { req async throws -> View in
        try await req.view.render("volumes/new", await uploadContext(req: req, staged: false))
      }
      try await app.testing().test(.GET, "test-new-layout") { res in
        let body = res.body.string
        #expect(body.contains("class=\"new-volume-page detail-layout\""))
        #expect(body.contains("detail-cover-column"))
        #expect(body.contains("<form id=\"edit-form\""))
        #expect(body.contains("class=\"form-actions\""))
        #expect(body.contains("form=\"new-volume-discard\""))
        #expect(body.contains("<form id=\"new-volume-discard\""))
        #expect(body.contains("class=\"field-label\""))
        #expect(!body.contains("class=\"form\""))
      }
    }
  }

  @Test("without a session the page is one column with no cover column or discard button")
  func layoutWithoutSession() async throws {
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-new-layout-nosession") { req async throws -> View in
        try await req.view.render(
          "volumes/new",
          NewVolumeContext(
            title: "", description: "", notes: "", titleError: false, reviewed: false,
            sessionAvailable: false,
            user: LeafUser(
              SessionUser(
                sub: "abc", name: "Sub", email: nil, roles: ["editor"], accessToken: "t",
                expiry: Date().addingTimeInterval(3600))),
            meta: await PageMeta.make(req)))
      }
      try await app.testing().test(.GET, "test-new-layout-nosession") { res in
        let body = res.body.string
        #expect(!body.contains("detail-layout"))
        #expect(!body.contains("detail-cover-column"))
        #expect(!body.contains("new-volume-discard"))
        #expect(body.contains("type=\"submit\""))
      }
    }
  }

  @Test("the credits dialog carries its duplicate message")
  func creditsDialogHasDuplicateMessage() async throws {
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-new-credits-duplicate") { req async throws -> View in
        try await req.view.render("volumes/new", await uploadContext(req: req, staged: false))
      }
      try await app.testing().test(.GET, "test-new-credits-duplicate") { res in
        let body = res.body.string
        #expect(body.contains("data-credits-dialog"))
        #expect(body.contains("data-err-duplicate=\"That person already has this credit.\""))
      }
    }
  }

  @Test("the new-volume page confirms discarding the draft and removing a cover or sample")
  func newPageConfirmsDestructiveControls() async throws {
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-new-confirm") { req async throws -> View in
        try await req.view.render("volumes/new", await uploadContext(req: req, staged: true))
      }
      try await app.testing().test(.GET, "test-new-confirm") { res in
        let body = res.body.string
        #expect(body.contains("data-confirm-host"))
        #expect(body.contains("confirm-dialog.js"))
        for dialog in ["discard-draft-dialog", "remove-cover-dialog", "remove-sample-dialog"] {
          #expect(body.contains("<dialog id=\"\(dialog)\""), "dialog \(dialog)")
          #expect(body.contains("data-confirm-dialog=\"\(dialog)\""), "trigger for \(dialog)")
        }
        // Each dialog offers the safe choice and the action, and the discard text is the agreed one.
        #expect(body.components(separatedBy: "data-confirm-cancel").count == 4)
        #expect(body.components(separatedBy: "data-confirm-accept").count == 4)
        #expect(body.contains("Discard this draft? This can&#39;t be undone."))
        // The discard control is still a plain submit button for the discard form.
        #expect(
          body.contains("form=\"new-volume-discard\" data-confirm-dialog=\"discard-draft-dialog\""))
      }
    }
  }

  @Test("a sample chip added later by the script carries the confirmation hook")
  func sampleChipTemplateHasHook() async throws {
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-new-confirm-template") { req async throws -> View in
        try await req.view.render("volumes/new", await uploadContext(req: req, staged: false))
      }
      try await app.testing().test(.GET, "test-new-confirm-template") { res in
        let body = res.body.string
        let template =
          body.components(separatedBy: "<template data-sample-chip-template>").last ?? ""
        #expect(template.prefix(300).contains("data-confirm-dialog=\"remove-sample-dialog\""))
      }
    }
  }

  @Test("without a session there are no confirmation dialogs")
  func noDialogsWithoutSession() async throws {
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-new-confirm-none") { req async throws -> View in
        try await req.view.render(
          "volumes/new",
          NewVolumeContext(
            title: "", description: "", notes: "", titleError: false, reviewed: false,
            sessionAvailable: false,
            user: LeafUser(
              SessionUser(
                sub: "abc", name: "Sub", email: nil, roles: ["editor"], accessToken: "t",
                expiry: Date().addingTimeInterval(3600))),
            meta: await PageMeta.make(req)))
      }
      try await app.testing().test(.GET, "test-new-confirm-none") { res in
        #expect(!res.body.string.contains("<dialog"))
      }
    }
  }
}
