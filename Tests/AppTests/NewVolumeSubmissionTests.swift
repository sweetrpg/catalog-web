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
    for key in ["title", "description", "notes", "tags", "properties", "credits", "licenseIds"] {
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
        == .published(id: "v1", missingCredits: 1, unattachedAssets: 2))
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
        #expect(body.contains("/browse"))
      }
    }
  }
}
