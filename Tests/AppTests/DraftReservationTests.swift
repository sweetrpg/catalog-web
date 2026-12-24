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
    reserve: Reply = Reply(), reserveWhenRevising: Reply? = nil,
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
      return Response(status: .noContent)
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
      #expect(status != .noContent)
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
}
