import Foundation
import NIOConcurrencyHelpers
import Testing
import Vapor
import VaporTesting

@testable import App

@Suite("Draft reservation")
struct DraftReservationTests {
  private struct Seen {
    let method: String
    let path: String
    let authorization: String?
    let body: String
  }

  private struct Reply {
    var status: HTTPStatus = .ok
    var body = #"{"required":true,"id":"drf-1","recordId":"new"}"#
    var drop = false
  }

  private func withFake(
    reserve: Reply = Reply(), renew: Reply = Reply(body: "{}"),
    release: Reply = Reply(status: .noContent, body: ""),
    drafts: Reply = Reply(
      body: """
        [{"id":"drf-1","recordId":"new","expiresAt":"2027-01-10T00:00:00Z","expired":false},
        {"id":"drf-2","recordId":"vol-9","expiresAt":"2026-12-01T00:00:00Z","expired":true}]
        """),
    _ test: (Application, NIOLockedValueBox<[Seen]>) async throws -> Void
  ) async throws {
    I18n.ensureLoaded()
    let seen = NIOLockedValueBox<[Seen]>([])
    let fake = try await Application.make(Environment(name: "testing", arguments: ["vapor"]))
    fake.http.server.configuration.hostname = "127.0.0.1"
    fake.http.server.configuration.port = 0
    fake.post("volume-drafts") { req async -> Response in
      seen.withLockedValue {
        $0.append(
          Seen(
            method: "POST", path: req.url.path,
            authorization: req.headers.bearerAuthorization?.token, body: req.body.string ?? ""))
      }
      if reserve.drop {
        return Response(
          status: .ok, headers: ["content-length": "100"],
          body: .init(stream: { writer in _ = writer.write(.error(Abort(.internalServerError))) }))
      }
      return Response(
        status: reserve.status, headers: ["content-type": "application/json"],
        body: .init(string: reserve.body))
    }
    fake.delete("volume-drafts", ":id") { req async -> Response in
      seen.withLockedValue {
        $0.append(
          Seen(
            method: "DELETE", path: req.url.path,
            authorization: req.headers.bearerAuthorization?.token, body: ""))
      }
      if release.drop { return Self.dropped() }
      return Response(status: release.status, body: .init(string: release.body))
    }
    fake.put("volume-drafts", ":id", "renew") { req async -> Response in
      seen.withLockedValue {
        $0.append(
          Seen(
            method: "PUT", path: req.url.path,
            authorization: req.headers.bearerAuthorization?.token, body: ""))
      }
      if renew.drop { return Self.dropped() }
      return Response(
        status: renew.status, headers: ["content-type": "application/json"],
        body: .init(string: renew.body))
    }
    fake.get("volume-drafts") { _ async -> Response in
      Response(
        status: drafts.status, headers: ["content-type": "application/json"],
        body: .init(string: drafts.body))
    }
    fake.get("volumes", ":id") { req async -> Response in
      Response(
        status: .ok, headers: ["content-type": "application/vnd.api+json"],
        body: .init(
          string:
            #"{"data":{"id":"vol-1","type":"volumes","attributes":{"title":"Rusthaven","description":"","notes":""}}}"#
        ))
    }
    fake.get("**") { _ async -> Response in Response(status: .internalServerError) }
    do { try await fake.startup() } catch {
      try? await fake.asyncShutdown()
      throw error
    }
    let port = try #require(fake.http.server.shared.localAddress?.port)
    do {
      try await withApp { app in
        app.views.use(.leaf)
        app.memoryEditSessions = NIOLockedValueBox([:])
        app.memoryCache = NIOLockedValueBox([:])
        app.editSessionRedisConfigured = true
        app.backendConfig = BackendConfig(
          catalogAPIURL: "http://127.0.0.1:\(port)", gameSystemsAPIURL: "unused",
          profilesAPIURL: "unused", gameRoomAPIURL: "unused", adminAPIURL: nil,
          volumeTagsLimit: 20)
        try await test(app, seen)
      }
    } catch {
      try? await fake.asyncShutdown()
      throw error
    }
    try await fake.asyncShutdown()
  }

  private func register(_ app: Application, roles: [String]) throws {
    var controller = NewVolumeController()
    controller.resolveUser = { _ in
      SessionUser(
        sub: "abc", name: "Person", email: nil, roles: roles, accessToken: "tok-1",
        expiry: Date().addingTimeInterval(3600))
    }
    try app.register(collection: controller)
    app.get("dump") { req async -> String in
      await req.editSessions.get(userID: "abc", recordType: recordTypeVolume)?.reservationId
        ?? "none"
    }
  }

  private static func dropped() -> Response {
    Response(
      status: .ok, headers: ["content-length": "100"],
      body: .init(stream: { writer in _ = writer.write(.error(Abort(.internalServerError))) }))
  }

  private func postedBodies(_ seen: NIOLockedValueBox<[Seen]>) -> [String] {
    seen.withLockedValue { $0.filter { $0.method == "POST" }.map(\.body) }
  }

  @Test(
    "a reply maps to a reservation, no slot needed, or a named failure",
    arguments: [
      (HTTPStatus.ok, #"{"required":true,"id":"drf-1"}"#, DraftReserve.reserved(id: "drf-1")),
      (.ok, "{}", .notRequired),
      (.ok, #"{"required":false}"#, .notRequired),
      (.ok, #"{"required":true}"#, .failed(.unavailable)),
      (.ok, #"{"required":true,"id":"../x"}"#, .failed(.unavailable)),
      (.conflict, #"{"error":"draft_exists"}"#, .failed(.exists)),
      (.conflict, #"{"error":"draft_invalid"}"#, .failed(.unavailable)),
      (.badRequest, #"{"error":"submission_cap_reached"}"#, .failed(.capReached)),
      (.badRequest, #"{"error":"invalid_request"}"#, .failed(.unavailable)),
      (.unauthorized, "", .failed(.signInRequired)),
      (.notFound, "", .failed(.notFound)),
      (.serviceUnavailable, "{}", .failed(.unavailable)),
      (.internalServerError, "", .failed(.unavailable)),
    ])
  func classifies(status: HTTPStatus, body: String, expected: DraftReserve) {
    #expect(DraftReserve.classify(status: status, body: Data(body.utf8)) == expected)
  }

  @Test("every draft failure has an English message")
  func messagesExist() {
    I18n.ensureLoaded()
    let table = I18n.tables["en"] ?? [:]
    for failure in DraftFailure.allCases {
      #expect(table[failure.messageKey] != nil, "\(failure.messageKey)")
    }
  }

  @Test("a submitter opening the new-volume form reserves a slot for it, once")
  func reservesOnOpen() async throws {
    try await withFake { app, seen in
      try register(app, roles: ["submitter"])
      try await app.testing().test(.GET, "volumes/new") { res in
        #expect(res.status == .ok)
        #expect(res.body.string.contains("name=\"title\""))
      }
      #expect(postedBodies(seen) == [#"{"recordId":"new"}"#])
      let call = try #require(seen.withLockedValue { $0.first })
      #expect(call.path == "/volume-drafts" && call.authorization == "tok-1")
    }
  }

  @Test("an editor needs no slot and none is asked for")
  func editorSkips() async throws {
    try await withFake { app, seen in
      try register(app, roles: ["editor"])
      try await app.testing().test(.GET, "volumes/new") { #expect($0.status == .ok) }
      #expect(seen.withLockedValue { $0.isEmpty })
    }
  }

  @Test("a gating-off answer lets the form open with no slot")
  func notRequiredOpens() async throws {
    try await withFake(reserve: Reply(body: #"{"required":false}"#)) { app, _ in
      try register(app, roles: ["submitter"])
      try await app.testing().test(.GET, "volumes/new") {
        #expect($0.status == .ok && $0.body.string.contains("name=\"title\""))
      }
    }
  }

  @Test("a session that already exists is not asked for another slot")
  func existingSessionSkips() async throws {
    try await withFake { app, seen in
      try register(app, roles: ["submitter"])
      app.memoryEditSessions?.withLockedValue {
        $0["edit-session:abc:volume"] = EditSession(
          recordId: newVolumeRecordID, fields: [:], stagedCoverAssetId: nil, sampleAssetIds: nil,
          createdAt: Date(), updatedAt: Date(), reservationId: "drf-1")
      }
      try await app.testing().test(.GET, "volumes/new") { #expect($0.status == .ok) }
      #expect(seen.withLockedValue { $0.isEmpty })
    }
  }

  @Test(
    "no slot means a plain page, no form, and a link to My submissions",
    arguments: [
      (HTTPStatus.conflict, #"{"error":"draft_exists"}"#, "draft of another volume"),
      (.badRequest, #"{"error":"submission_cap_reached"}"#, "submission slots are in use"),
      (.serviceUnavailable, "{}", "Drafts are unavailable"),
      (.internalServerError, "", "Drafts are unavailable"),
    ])
  func failurePages(status: HTTPStatus, body: String, message: String) async throws {
    try await withFake(reserve: Reply(status: status, body: body)) { app, seen in
      try register(app, roles: ["submitter"])
      try await app.testing().test(.GET, "volumes/new") { res in
        #expect(res.status == .unprocessableEntity)
        let page = res.body.string
        #expect(page.contains(message))
        #expect(page.contains("href=\"/my-submissions?type=volume\""))
        #expect(!page.contains("name=\"title\""))
      }
      #expect(seen.withLockedValue { !$0.contains { $0.method == "DELETE" } })
    }
  }

  @Test("a dropped connection and a rejected token end the open without a form")
  func dropAndSignIn() async throws {
    try await withFake(reserve: Reply(drop: true)) { app, _ in
      try register(app, roles: ["submitter"])
      try await app.testing().test(.GET, "volumes/new") {
        #expect(
          $0.status == .unprocessableEntity && $0.body.string.contains("Drafts are unavailable"))
      }
    }
    try await withFake(reserve: Reply(status: .unauthorized, body: "")) { app, _ in
      try register(app, roles: ["submitter"])
      try await app.testing().test(.GET, "volumes/new") {
        #expect($0.status == .seeOther)
        #expect($0.headers.first(name: .location)?.hasPrefix("/auth/login") == true)
      }
    }
  }

  @Test("the first save of a new volume stores the slot in the session; later saves leave it")
  func firstSaveCarriesTheSlot() async throws {
    try await withFake { app, seen in
      try register(app, roles: ["submitter"])
      let save: (String) async throws -> Void = { title in
        try await app.testing().test(
          .POST, "volumes/new/edit/session/fields",
          beforeRequest: { try $0.content.encode(["title": title], as: .json) }
        ) { #expect($0.status == .noContent) }
      }
      try await save("Rusthaven")
      try await app.testing().test(.GET, "dump") { #expect($0.body.string == "drf-1") }
      try await save("Rusthaven 2")
      #expect(postedBodies(seen).count == 1)
      try await app.testing().test(.GET, "dump") { #expect($0.body.string == "drf-1") }
    }
  }

  @Test("a first save with no slot is a form error and writes no session")
  func firstSaveWithoutSlot() async throws {
    try await withFake(
      reserve: Reply(status: .badRequest, body: #"{"error":"submission_cap_reached"}"#)
    ) { app, _ in
      try register(app, roles: ["submitter"])
      try await app.testing().test(
        .POST, "volumes/new/edit/session/fields",
        beforeRequest: { try $0.content.encode(["title": "x"], as: .json) }
      ) { #expect($0.status == .unprocessableEntity) }
      try await app.testing().test(.GET, "dump") { #expect($0.body.string == "none") }
    }
  }

  @Test("an editor's first save stores a session with no slot")
  func editorFirstSave() async throws {
    try await withFake { app, seen in
      try register(app, roles: ["editor"])
      try await app.testing().test(
        .POST, "volumes/new/edit/session/fields",
        beforeRequest: { try $0.content.encode(["title": "x"], as: .json) }
      ) { #expect($0.status == .noContent) }
      try await app.testing().test(.GET, "dump") { #expect($0.body.string == "none") }
      #expect(seen.withLockedValue { $0.isEmpty })
    }
  }

  @Test("the create body carries the session's slot, and a session without one sends none")
  func createCarriesTheSlot() throws {
    var session = EditSession(
      recordId: newVolumeRecordID, fields: [:], stagedCoverAssetId: nil, sampleAssetIds: nil,
      createdAt: Date(), updatedAt: Date())
    session.reservationId = "drf-1"
    #expect(
      CreateVolumeBody.make(title: "T", description: "", notes: "", session: session)
        .reservationId == "drf-1")
    session.reservationId = nil
    let body = CreateVolumeBody.make(title: "T", description: "", notes: "", session: session)
    #expect(body.reservationId == nil)
    #expect(
      !String(decoding: try JSONEncoder().encode(body), as: UTF8.self).contains("reservationId"))
  }

  @Test("a session saved with a slot round-trips it, and an older one without decodes")
  func sessionRoundTrip() throws {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    var session = EditSession(
      recordId: "v-1", fields: [:], stagedCoverAssetId: nil, sampleAssetIds: nil,
      createdAt: Date(timeIntervalSince1970: 0), updatedAt: Date(timeIntervalSince1970: 0))
    session.reservationId = "drf-9"
    let json = try encoder.encode(session)
    #expect(String(decoding: json, as: UTF8.self).contains("\"reservationId\":\"drf-9\""))
    #expect(try decoder.decode(EditSession.self, from: json).reservationId == "drf-9")
    let old =
      #"{"recordId":"v-1","fields":{},"createdAt":"1970-01-01T00:00:00Z","updatedAt":"1970-01-01T00:00:00Z"}"#
    #expect(try decoder.decode(EditSession.self, from: Data(old.utf8)).reservationId == nil)
  }

  // MARK: starting an edit

  private func registerEdit(_ app: Application, roles: [String]) throws {
    var controller = VolumesController()
    controller.resolveUser = { _ in
      SessionUser(
        sub: "abc", name: "Person", email: nil, roles: roles, accessToken: "tok-1",
        expiry: Date().addingTimeInterval(3600))
    }
    try app.register(collection: controller)
  }

  @Test("starting an edit with no slot shows the plain page and writes no session")
  func editStartWithoutSlot() async throws {
    try await withFake(
      reserve: Reply(status: .conflict, body: #"{"error":"draft_exists"}"#)
    ) { app, seen in
      try registerEdit(app, roles: ["submitter"])
      try register(app, roles: ["submitter"])
      try await app.testing().test(.GET, "volumes/vol-1/edit") { res in
        #expect(res.status == .ok)
        #expect(res.body.string.contains("draft of another volume"))
        #expect(!res.body.string.contains("name=\"title\""))
      }
      #expect(postedBodies(seen) == [#"{"recordId":"vol-1"}"#])
      try await app.testing().test(.GET, "dump") { #expect($0.body.string == "none") }
    }
  }

  @Test("a slot taken for a session that cannot be written is given back")
  func orphanedSlotIsReleased() async throws {
    try await withFake { app, seen in
      app.memoryEditSessions = nil
      app.editSessionRedisConfigured = false
      try registerEdit(app, roles: ["submitter"])
      try await app.testing().test(.GET, "volumes/vol-1/edit") { _ in }
      let calls = seen.withLockedValue { $0.map { "\($0.method) \($0.path)" } }
      #expect(calls == ["POST /volume-drafts", "DELETE /volume-drafts/drf-1"])
    }
  }

  @Test("an edit session that already exists reuses its slot instead of asking again")
  func editResumeReuses() async throws {
    try await withFake { app, seen in
      try registerEdit(app, roles: ["submitter"])
      app.memoryEditSessions?.withLockedValue {
        $0["edit-session:abc:volume"] = EditSession(
          recordId: "vol-1", fields: [:], stagedCoverAssetId: nil, sampleAssetIds: nil,
          createdAt: Date(), updatedAt: Date(), reservationId: "drf-1")
      }
      try await app.testing().test(.GET, "volumes/vol-1/edit") { _ in }
      #expect(postedBodies(seen).isEmpty)
    }
  }

  @Test("an editor starting an edit asks for no slot")
  func editorEditStart() async throws {
    try await withFake { app, seen in
      try registerEdit(app, roles: ["editor"])
      try await app.testing().test(.GET, "volumes/vol-1/edit") { _ in }
      #expect(postedBodies(seen).isEmpty)
    }
  }

  // MARK: renew and release

  private func store(_ app: Application, reservation: String?, recordID: String = "new") {
    app.memoryEditSessions?.withLockedValue {
      $0["edit-session:abc:volume"] = EditSession(
        recordId: recordID, fields: [:], stagedCoverAssetId: nil, sampleAssetIds: nil,
        createdAt: Date(), updatedAt: Date(), reservationId: reservation)
    }
  }

  private func save(_ app: Application) async throws -> HTTPStatus {
    var status = HTTPStatus.ok
    try await app.testing().test(
      .POST, "volumes/new/edit/session/fields",
      beforeRequest: { try $0.content.encode(["title": "x"], as: .json) },
      afterResponse: { status = $0.status })
    return status
  }

  private func methods(_ seen: NIOLockedValueBox<[Seen]>) -> [String] {
    seen.withLockedValue { $0.map { "\($0.method) \($0.path)" } }
  }

  @Test("a save renews the session's draft slot")
  func saveRenews() async throws {
    try await withFake { app, seen in
      try register(app, roles: ["submitter"])
      store(app, reservation: "drf-1")
      #expect(try await save(app) == .noContent)
      #expect(methods(seen) == ["PUT /volume-drafts/drf-1/renew"])
      #expect(seen.withLockedValue { $0.first?.authorization } == "tok-1")
    }
  }

  @Test(
    "a failed renewal never fails the save",
    arguments: [HTTPStatus.conflict, .internalServerError, .unauthorized])
  func renewFailsOpen(status: HTTPStatus) async throws {
    try await withFake(renew: Reply(status: status, body: "{}")) { app, seen in
      try register(app, roles: ["submitter"])
      store(app, reservation: "drf-1")
      #expect(try await save(app) == .noContent)
      #expect(methods(seen) == ["PUT /volume-drafts/drf-1/renew"])
    }
  }

  @Test("a dropped connection on the renewal never fails the save")
  func renewDropFailsOpen() async throws {
    try await withFake(renew: Reply(drop: true)) { app, _ in
      try register(app, roles: ["submitter"])
      store(app, reservation: "drf-1")
      #expect(try await save(app) == .noContent)
    }
  }

  @Test("a session with no slot renews nothing; a first save reserves, then renews once")
  func noRenewWithoutSlot() async throws {
    try await withFake { app, seen in
      try register(app, roles: ["editor"])
      store(app, reservation: nil)
      #expect(try await save(app) == .noContent)
      #expect(seen.withLockedValue { $0.isEmpty })
    }
    try await withFake { app, seen in
      try register(app, roles: ["submitter"])
      #expect(try await save(app) == .noContent)
      #expect(methods(seen) == ["POST /volume-drafts", "PUT /volume-drafts/drf-1/renew"])
    }
  }

  private func discard(_ app: Application) async throws -> HTTPStatus {
    var status = HTTPStatus.ok
    try await app.testing().test(
      .POST, "volumes/new/edit/session/discard",
      beforeRequest: { try $0.content.encode(["redirect": "/volumes/new"], as: .urlEncodedForm) },
      afterResponse: { status = $0.status })
    return status
  }

  @Test("discarding a session deletes it, then releases its slot")
  func discardReleases() async throws {
    try await withFake { app, seen in
      try register(app, roles: ["submitter"])
      store(app, reservation: "drf-1")
      #expect(try await discard(app) == .seeOther)
      #expect(methods(seen) == ["DELETE /volume-drafts/drf-1"])
      try await app.testing().test(.GET, "dump") { #expect($0.body.string == "none") }
    }
  }

  @Test("a release that fails still discards the session and redirects")
  func discardReleaseFailureStillDiscards() async throws {
    for reply in [Reply(status: .internalServerError, body: ""), Reply(drop: true)] {
      try await withFake(release: reply) { app, seen in
        try register(app, roles: ["submitter"])
        store(app, reservation: "drf-1")
        #expect(try await discard(app) == .seeOther)
        #expect(methods(seen) == ["DELETE /volume-drafts/drf-1"])
        try await app.testing().test(.GET, "dump") { #expect($0.body.string == "none") }
      }
    }
  }

  @Test("discarding a session with no slot releases nothing")
  func discardWithoutSlot() async throws {
    try await withFake { app, seen in
      try register(app, roles: ["editor"])
      store(app, reservation: nil)
      #expect(try await discard(app) == .seeOther)
      #expect(seen.withLockedValue { $0.isEmpty })
    }
  }

  // MARK: discarding from My submissions

  private func registerMine(_ app: Application, roles: [String]?) throws {
    var controller = MySubmissionsController()
    controller.resolveUser = { _ in
      roles.map {
        SessionUser(
          sub: "abc", name: "Person", email: nil, roles: $0, accessToken: "tok-1",
          expiry: Date().addingTimeInterval(3600))
      }
    }
    try app.register(collection: controller)
    app.get("dump") { req async -> String in
      await req.editSessions.get(userID: "abc", recordType: recordTypeVolume)?.reservationId
        ?? "none"
    }
  }

  private func discardDraft(_ app: Application, _ id: String) async throws -> TestingHTTPResponse {
    var response: TestingHTTPResponse?
    try await app.testing().test(.POST, "my-submissions/drafts/\(id)/discard") { response = $0 }
    return try #require(response)
  }

  @Test("discarding one of your drafts releases it and the session that holds it")
  func listDiscard() async throws {
    try await withFake { app, seen in
      try registerMine(app, roles: ["submitter"])
      store(app, reservation: "drf-1")
      let res = try await discardDraft(app, "drf-1")
      #expect(res.status == .seeOther)
      #expect(res.headers.first(name: .location) == "/my-submissions?type=volume")
      #expect(methods(seen) == ["DELETE /volume-drafts/drf-1"])
      try await app.testing().test(.GET, "dump") { #expect($0.body.string == "none") }
    }
  }

  @Test("dismissing an expired draft leaves a session that holds another slot alone")
  func listDismissKeepsOtherSession() async throws {
    try await withFake { app, seen in
      try registerMine(app, roles: ["submitter"])
      store(app, reservation: "drf-1")
      #expect(try await discardDraft(app, "drf-2").status == .seeOther)
      #expect(methods(seen) == ["DELETE /volume-drafts/drf-2"])
      try await app.testing().test(.GET, "dump") { #expect($0.body.string == "drf-1") }
    }
  }

  @Test("a draft that is not in your list is never discarded")
  func notYourDraft() async throws {
    try await withFake { app, seen in
      try registerMine(app, roles: ["submitter"])
      let res = try await discardDraft(app, "drf-other")
      #expect(res.status == .seeOther)
      #expect(seen.withLockedValue { $0.isEmpty })
    }
  }

  @Test("a draft that cannot be released stays, with the reason and the session kept")
  func listDiscardFailure() async throws {
    try await withFake(release: Reply(status: .internalServerError, body: "")) { app, _ in
      try registerMine(app, roles: ["submitter"])
      store(app, reservation: "drf-1")
      let res = try await discardDraft(app, "drf-1")
      #expect(res.status == .unprocessableEntity)
      #expect(res.body.string.contains("could not be discarded"))
      try await app.testing().test(.GET, "dump") { #expect($0.body.string == "drf-1") }
    }
  }

  @Test("with the draft list unreadable nothing is discarded")
  func listUnreadable() async throws {
    try await withFake(drafts: Reply(status: .internalServerError, body: "")) { app, seen in
      try registerMine(app, roles: ["submitter"])
      #expect(try await discardDraft(app, "drf-1").status == .unprocessableEntity)
      #expect(seen.withLockedValue { $0.isEmpty })
    }
  }

  @Test("a bad draft id, a viewer, and an anonymous visitor reach nothing")
  func discardGuards() async throws {
    try await withFake { app, seen in
      try registerMine(app, roles: ["submitter"])
      #expect(try await discardDraft(app, "a.b").status == .notFound)
      #expect(seen.withLockedValue { $0.isEmpty })
    }
    try await withFake { app, seen in
      try registerMine(app, roles: ["viewer"])
      #expect(try await discardDraft(app, "drf-1").status == .forbidden)
      #expect(seen.withLockedValue { $0.isEmpty })
    }
    try await withFake { app, seen in
      try registerMine(app, roles: nil)
      #expect(try await discardDraft(app, "drf-1").status == .seeOther)
      #expect(seen.withLockedValue { $0.isEmpty })
    }
  }

  @Test("the drafts list offers Discard for a live draft and Dismiss for an expired one")
  func draftsListButtons() async throws {
    var body = ""
    try await withApp { app in
      app.views.use(.leaf)
      app.get("t") { req async throws -> View in
        let user = SessionUser(
          sub: "abc", name: "P", email: nil, roles: ["submitter"], accessToken: "t",
          expiry: Date().addingTimeInterval(3600))
        let table = I18n.table(for: req)
        return try await req.view.render(
          "my-submissions",
          MySubmissionsController.context(
            type: "volume", table: table, basePath: "", caps: nil, open: nil, decided: nil,
            drafts: [
              VolumeDraft(
                id: "drf-1", recordId: "new", expiresAt: "2027-01-10T00:00:00Z", expired: false),
              VolumeDraft(
                id: "drf-2", recordId: "vol-9", expiresAt: "2026-12-01T00:00:00Z", expired: true),
            ], user: user, meta: await PageMeta.make(req)))
      }
      try await app.testing().test(.GET, "t") { body = $0.body.string }
    }
    #expect(body.contains("action=\"/my-submissions/drafts/drf-1/discard\""))
    #expect(body.contains("action=\"/my-submissions/drafts/drf-2/discard\""))
    #expect(body.contains(">Discard<") && body.contains(">Dismiss<"))
    #expect(body.contains("data-confirm-dialog=\"discard-draft-drf-1\""))
  }
}
