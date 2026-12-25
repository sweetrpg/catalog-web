import Foundation
import NIOConcurrencyHelpers
import Testing
import Vapor
import VaporTesting

@testable import App

/// A value of any encodable type, for building JSON bodies in tests.
struct AnyEncodable: Encodable, @unchecked Sendable {
  private let encodeValue: (Encoder) throws -> Void
  init<T: Encodable>(_ value: T) { encodeValue = { try value.encode(to: $0) } }
  func encode(to encoder: Encoder) throws { try encodeValue(encoder) }
}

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
    var delay: Duration = .zero
  }

  private func withFake(
    reserve: Reply = Reply(), reserveWhenRevising: Reply? = nil,
    renew: Reply = Reply(body: "{}"), release: Reply = Reply(status: .noContent, body: ""),
    drafts: Reply = Reply(
      body: """
        [{"id":"drf-1","recordId":"new","expiresAt":"2027-01-10T00:00:00Z","expired":false},
        {"id":"drf-2","recordId":"vol-9","expiresAt":"2026-12-01T00:00:00Z","expired":true}]
        """),
    create: Reply = Reply(
      status: .accepted, body: #"{"id":"v-1","version":1,"state":"submitted"}"#),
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
      let reply =
        (req.body.string ?? "").contains("revisesVersion")
        ? (reserveWhenRevising ?? reserve) : reserve
      if reply.drop {
        return Response(
          status: .ok, headers: ["content-length": "100"],
          body: .init(stream: { writer in _ = writer.write(.error(Abort(.internalServerError))) }))
      }
      return Response(
        status: reply.status, headers: ["content-type": "application/json"],
        body: .init(string: reply.body))
    }
    fake.post("volumes") { req async -> Response in
      seen.withLockedValue {
        $0.append(
          Seen(
            method: "CREATE", path: req.url.path,
            authorization: req.headers.bearerAuthorization?.token, body: req.body.string ?? ""))
      }
      return Response(
        status: create.status, headers: ["content-type": "application/json"],
        body: .init(string: create.body))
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
      if renew.delay > .zero { try? await Task.sleep(for: renew.delay) }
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
        // Long enough that a slow connect on a busy runner is not read as a hung renewal.
        app.draftRenewals = DraftRenewals(timeout: .seconds(30))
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

  // MARK: review fixes

  private func save(_ app: Application) async throws -> HTTPStatus {
    var status = HTTPStatus.ok
    try await app.testing().test(
      .POST, "volumes/new/edit/session/fields",
      beforeRequest: { try $0.content.encode(["title": "x"], as: .json) },
      afterResponse: { status = $0.status })
    await app.draftRenewals.drain()
    return status
  }

  private func methods(_ seen: NIOLockedValueBox<[Seen]>) -> [String] {
    seen.withLockedValue { $0.map { "\($0.method) \($0.path)" } }
  }

  @Test("a returned version being revised asks for its own slot, so a submitter at the limit can")
  func revisingAsksForItsOwnSlot() async throws {
    try await withFake(
      reserve: Reply(status: .badRequest, body: #"{"error":"submission_cap_reached"}"#),
      reserveWhenRevising: Reply(body: #"{"required":true,"id":"drf-3","recordId":"vol-1"}"#)
    ) { app, seen in
      try registerEdit(app, roles: ["submitter"])
      try register(app, roles: ["submitter"])
      try await app.testing().test(.GET, "volumes/vol-1/edit?resubmit=3") { res in
        #expect(!res.body.string.contains("submission slots are in use"))
      }
      struct Sent: Decodable, Equatable {
        let recordId: String
        let revisesVersion: Int?
      }
      let sent = try postedBodies(seen).map {
        try JSONDecoder().decode(Sent.self, from: Data($0.utf8))
      }
      #expect(sent == [Sent(recordId: "vol-1", revisesVersion: 3)])
      try await app.testing().test(.GET, "dump") { #expect($0.body.string == "drf-3") }
    }
  }

  @Test("without a returned version, at the limit, the edit shows no-slots and sends no version")
  func plainEditAtLimit() async throws {
    try await withFake(
      reserve: Reply(status: .badRequest, body: #"{"error":"submission_cap_reached"}"#)
    ) { app, seen in
      try registerEdit(app, roles: ["submitter"])
      try await app.testing().test(.GET, "volumes/vol-1/edit") {
        #expect($0.body.string.contains("submission slots are in use"))
      }
      #expect(postedBodies(seen) == [#"{"recordId":"vol-1"}"#])
    }
  }

  @Test("a nonsense resubmit parameter asks for a plain slot")
  func tamperedResubmit() async throws {
    try await withFake { app, seen in
      try registerEdit(app, roles: ["submitter"])
      for query in ["resubmit=0", "resubmit=-2", "resubmit=abc"] {
        try await app.testing().test(.GET, "volumes/vol-1/edit?\(query)") { _ in }
      }
      #expect(postedBodies(seen).allSatisfy { !$0.contains("revisesVersion") })
    }
  }

  @Test("a first save whose write fails gives the slot back, in order")
  func firstSaveWriteFailureReleases() async throws {
    try await withFake { app, seen in
      app.memoryEditSessions = nil
      app.editSessionRedisConfigured = false
      try register(app, roles: ["submitter"])
      let status = try await save(app)
      #expect(status == .unprocessableEntity)
      #expect(methods(seen) == ["POST /volume-drafts", "DELETE /volume-drafts/drf-1"])
    }
  }

  @Test("submitting with nothing autosaved sends the slot the form took")
  func submitWithoutAutosave() async throws {
    try await withFake { app, seen in
      try register(app, roles: ["submitter"])
      try await app.testing().test(
        .POST, "volumes/new",
        beforeRequest: { try $0.content.encode(["title": "Rusthaven"], as: .urlEncodedForm) },
        afterResponse: { #expect($0.status == .ok) })
      let calls = methods(seen)
      #expect(calls == ["POST /volume-drafts", "CREATE /volumes"])
      let create = try #require(seen.withLockedValue { $0.last })
      #expect(create.body.contains("\"reservationId\":\"drf-1\""))
    }
  }

  @Test("a submit that can get no slot still goes to catalog-api, which decides")
  func submitWithoutSlotStillSent() async throws {
    try await withFake(
      reserve: Reply(status: .badRequest, body: #"{"error":"submission_cap_reached"}"#)
    ) { app, seen in
      try register(app, roles: ["submitter"])
      try await app.testing().test(
        .POST, "volumes/new",
        beforeRequest: { try $0.content.encode(["title": "Rusthaven"], as: .urlEncodedForm) },
        afterResponse: { _ in })
      let create = try #require(seen.withLockedValue { $0.last })
      #expect(create.method == "CREATE" && !create.body.contains("reservationId"))
    }
  }

  @Test("the session's expiry comes from DRAFT_TTL_DAYS, read once, with a bad value reported")
  func ttlParsing() {
    var warnings: [String] = []
    func days(_ raw: String?) -> Int {
      BackendConfig.draftTTLDays(from: raw) { warnings.append($0) }
    }
    #expect(days(nil) == 30 && days("") == 30 && days("7") == 7 && days("3650") == 3650)
    #expect(warnings.isEmpty)
    #expect(days("0") == 30 && days("-1") == 30 && days("3651") == 30 && days("soon") == 30)
    #expect(warnings.count == 4)
  }

  @Test("the slot just taken is never stored")
  func justTakenNotStored() throws {
    var session = EditSession(
      recordId: "v-1", fields: [:], stagedCoverAssetId: nil, sampleAssetIds: nil,
      createdAt: Date(), updatedAt: Date())
    session.reservationId = "drf-9"
    session.slotJustTaken = true
    let json = String(decoding: try JSONEncoder().encode(session), as: UTF8.self)
    #expect(json.contains("drf-9") && !json.contains("slotJustTaken"))
  }

  // MARK: renew and release

  private func store(_ app: Application, reservation: String?, recordID: String = "new") {
    app.memoryEditSessions?.withLockedValue {
      $0["edit-session:abc:volume"] = EditSession(
        recordId: recordID, fields: [:], stagedCoverAssetId: nil, sampleAssetIds: nil,
        createdAt: Date(), updatedAt: Date(), reservationId: reservation)
    }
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

  @Test(
    "a session with no slot renews nothing; a first save reserves, then renews to record the save")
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
      // The renewal is what records the first save (lastSavedAt), so a lost draft can be told.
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
    controller.sectionTimeout = .seconds(30)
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

  // MARK: limits and write errors

  private func post(_ app: Application, _ path: String, _ json: [String: AnyEncodable]) async throws
    -> (HTTPStatus, String)
  {
    var out: (HTTPStatus, String) = (.ok, "")
    try await app.testing().test(
      .POST, "volumes/new/edit/session/\(path)",
      beforeRequest: { try $0.content.encode(json, as: .json) },
      afterResponse: { out = ($0.status, $0.body.string) })
    return out
  }

  @Test(
    "a field over its web limit is refused whole, names the field, and writes nothing",
    arguments: [
      ("fields", "title", String(repeating: "t", count: 301), "The title is longer than 300"),
      (
        "fields", "description", String(repeating: "d", count: 20_001),
        "The description is longer than 20000"
      ),
      ("fields", "notes", String(repeating: "n", count: 20_001), "The notes is longer than 20000"),
    ])
  func textLimits(path: String, field: String, value: String, message: String) async throws {
    try await withFake { app, seen in
      try register(app, roles: ["editor"])
      let (status, body) = try await post(app, path, [field: AnyEncodable(value)])
      #expect(status == .unprocessableEntity)
      #expect(body.contains(message))
      try await app.testing().test(.GET, "dump") { #expect($0.body.string == "none") }
      #expect(seen.withLockedValue { $0.isEmpty })
    }
  }

  private static func ids(_ n: Int) -> [String] { (0..<n).map { "id\($0)" } }
  private static func text(_ n: Int, _ c: Character = "x") -> String {
    String(repeating: c, count: n)
  }

  /// Every limit: the path, the body, and whether it is accepted.
  private static let limitCases: [(String, [String: AnyEncodable], HTTPStatus)] = [
    ("fields", ["title": AnyEncodable(text(300))], .noContent),
    ("fields", ["title": AnyEncodable(text(301))], .unprocessableEntity),
    ("fields", ["description": AnyEncodable(text(20_000))], .noContent),
    ("fields", ["description": AnyEncodable(text(20_001))], .unprocessableEntity),
    ("fields", ["notes": AnyEncodable(text(20_000))], .noContent),
    ("fields", ["notes": AnyEncodable(text(20_001))], .unprocessableEntity),
    ("fields", ["tags": AnyEncodable(ids(50))], .noContent),
    ("fields", ["tags": AnyEncodable(ids(51))], .unprocessableEntity),
    ("fields", ["tags": AnyEncodable([text(64)])], .noContent),
    ("fields", ["tags": AnyEncodable([text(65)])], .unprocessableEntity),
    ("associations", ["publisherIds": AnyEncodable(ids(100))], .noContent),
    ("associations", ["publisherIds": AnyEncodable(ids(101))], .unprocessableEntity),
    ("associations", ["licenseIds": AnyEncodable(ids(101))], .unprocessableEntity),
    (
      "credits",
      [
        "credits": AnyEncodable(
          Array(repeating: ["personId": "p", "contributionType": "A"], count: 200))
      ],
      .noContent
    ),
    (
      "credits",
      [
        "credits": AnyEncodable(
          Array(repeating: ["personId": "p", "contributionType": "A"], count: 201))
      ],
      .unprocessableEntity
    ),
    (
      "properties",
      ["properties": AnyEncodable([["name": text(100), "value": text(1_000), "kind": "string"]])],
      .noContent
    ),
    (
      "properties",
      ["properties": AnyEncodable([["name": text(101), "value": "v", "kind": "string"]])],
      .unprocessableEntity
    ),
    (
      "properties",
      ["properties": AnyEncodable([["name": "n", "value": text(1_001), "kind": "string"]])],
      .unprocessableEntity
    ),
    (
      "properties",
      [
        "properties": AnyEncodable(
          Array(repeating: ["name": "n", "value": "v", "kind": "string"], count: 101))
      ],
      .unprocessableEntity
    ),
  ]

  @Test("each web limit is accepted at its maximum and refused one past it", arguments: limitCases)
  func limits(path: String, body: [String: AnyEncodable], expected: HTTPStatus) async throws {
    try await withFake { app, _ in
      try register(app, roles: ["editor"])
      let (status, _) = try await post(app, path, body)
      #expect(status == expected)
    }
  }

  @Test("lengths count Unicode scalars, so a family emoji or stacked accents count as several")
  func limitsCountScalars() async throws {
    let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466}"  // 7 scalars
    let accented = "e\u{301}"  // 2 scalars
    let atMax = String(repeating: family, count: 42) + String(repeating: "a", count: 6)
    #expect(atMax.unicodeScalars.count == 300 && atMax.count == 48)
    let accentedMax = String(repeating: accented, count: 150)
    #expect(accentedMax.unicodeScalars.count == 300 && accentedMax.count == 150)
    try await withFake { app, _ in
      try register(app, roles: ["editor"])
      #expect(try await post(app, "fields", ["title": AnyEncodable(atMax)]).0 == .noContent)
      #expect(
        try await post(app, "fields", ["title": AnyEncodable(atMax + "a")]).0
          == .unprocessableEntity)
      #expect(try await post(app, "fields", ["title": AnyEncodable(accentedMax)]).0 == .noContent)
      #expect(
        try await post(app, "fields", ["title": AnyEncodable(accentedMax + accented)]).0
          == .unprocessableEntity)
    }
  }

  @Test("the edit form's submit applies the same limits and writes and sends nothing when over")
  func submitEditLimits() async throws {
    try await withFake { app, seen in
      try registerEdit(app, roles: ["editor"])
      try register(app, roles: ["editor"])
      store(app, reservation: nil, recordID: "vol-1")
      try await app.testing().test(
        .POST, "volumes/vol-1/edit",
        beforeRequest: {
          try $0.content.encode(
            ["title": Self.text(301), "description": "", "notes": ""], as: .urlEncodedForm)
        },
        afterResponse: {
          #expect($0.status == .unprocessableEntity)
          #expect($0.body.string.contains("The title is longer than 300"))
        })
      #expect(seen.withLockedValue { $0.isEmpty })
    }
  }

  @Test("a renewal that hangs never slows the save")
  func slowRenewalDoesNotDelaySave() async throws {
    try await withFake(renew: Reply(body: "{}", delay: .seconds(4))) { app, seen in
      try register(app, roles: ["submitter"])
      store(app, reservation: "drf-1")
      let started = ContinuousClock.now
      var status = HTTPStatus.ok
      try await app.testing().test(
        .POST, "volumes/new/edit/session/fields",
        beforeRequest: { try $0.content.encode(["title": "x"], as: .json) },
        afterResponse: { status = $0.status })
      #expect(status == .noContent)
      #expect(ContinuousClock.now - started < .seconds(2))
      await app.draftRenewals.drain()
      #expect(methods(seen) == ["PUT /volume-drafts/drf-1/renew"])
    }
  }

  @Test("saves renew a draft once per interval, and a failed renewal is tried again")
  func renewalsAreThrottled() async throws {
    try await withFake { app, seen in
      try register(app, roles: ["submitter"])
      store(app, reservation: "drf-1")
      for _ in 0..<3 { _ = try await save(app) }
      #expect(methods(seen) == ["PUT /volume-drafts/drf-1/renew"])
    }
    try await withFake(renew: Reply(status: .internalServerError, body: "{}")) { app, seen in
      try register(app, roles: ["submitter"])
      store(app, reservation: "drf-1")
      for _ in 0..<2 { _ = try await save(app) }
      #expect(methods(seen).count == 2)
    }
  }

  @Test("a failed write of a later save says the draft could not be saved")
  func laterSaveWriteError() async throws {
    try await withFake { app, _ in
      app.memoryEditSessions = nil
      app.editSessionRedisConfigured = false
      try register(app, roles: ["editor"])
      let (status, body) = try await post(app, "fields", ["title": AnyEncodable("x")])
      #expect(status == .unprocessableEntity)
      #expect(body.contains("could not be saved right now"))
    }
  }

  @Test("a submit with gating off needs no slot and sends none")
  func submitGatingOff() async throws {
    try await withFake(reserve: Reply(body: #"{"required":false}"#)) { app, seen in
      try register(app, roles: ["submitter"])
      try await app.testing().test(.GET, "volumes/new") { #expect($0.status == .ok) }
      try await app.testing().test(
        .POST, "volumes/new",
        beforeRequest: { try $0.content.encode(["title": "Rusthaven"], as: .urlEncodedForm) },
        afterResponse: { #expect($0.status == .ok) })
      let create = try #require(seen.withLockedValue { $0.last })
      #expect(create.method == "CREATE" && !create.body.contains("reservationId"))
    }
  }

  @Test(
    "catalog-api's size refusals on create read as too big",
    arguments: [
      (HTTPStatus.payloadTooLarge, ""), (.badRequest, #"{"error":"field_too_long"}"#),
      (.badRequest, #"{"error":"too_many_items"}"#), (.badRequest, #"{"error":"body_too_large"}"#),
    ])
  func tooBigOnCreate(status: HTTPStatus, body: String) {
    #expect(
      CreateOutcome.classify(status: status, headers: [:], body: Data(body.utf8))
        == .failed(.tooBig))
  }
}
