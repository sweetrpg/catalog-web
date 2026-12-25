import Foundation
import NIOConcurrencyHelpers
import Redis
import Testing
import Vapor
import VaporTesting

@testable import App

@Suite("Lost draft")
struct DraftLostTests {
  private let now = Date(timeIntervalSince1970: 1_800_000_000)  // 2027-01-15 08:00:00 UTC
  private let saved = "2027-01-14T08:00:00Z"

  private func draft(
    _ id: String = "drf-1", record: String = "new", saved: String? = "2027-01-14T08:00:00Z",
    expired: Bool = false
  ) -> VolumeDraft {
    VolumeDraft(
      id: id, recordId: record, expiresAt: "2027-01-30T08:00:00Z", expired: expired,
      lastSavedAt: saved)
  }

  // MARK: reading the draft list

  @Test(
    "a draft read from catalog-api carries lastSavedAt, and older ones read as nil")
  func decodesDates() throws {
    let both = Data(
      #"{"id":"d","recordId":"new","expiresAt":"x","expired":false,"lastSavedAt":"s"}"#
        .utf8)
    let decoded = try JSONDecoder().decode(VolumeDraft.self, from: both)
    #expect(decoded.lastSavedAt == "s")
    let old = Data(#"{"id":"d","recordId":"new","expiresAt":"x","expired":false}"#.utf8)
    let legacy = try JSONDecoder().decode(VolumeDraft.self, from: old)
    #expect(legacy.lastSavedAt == nil)
  }

  // MARK: whether the content is there

  private func contentState(
    _ draft: VolumeDraft, session: EditSession?, storeUp: Bool = true
  ) async throws -> DraftContent {
    var out = DraftContent.kept
    try await withApp { app in
      if storeUp { app.memoryEditSessions = NIOLockedValueBox([:]) }
      app.memoryCache = NIOLockedValueBox([:])
      app.get("t") { req async -> String in
        if let session {
          try? await req.editSessions.set(
            userID: "u", recordType: recordTypeVolume, session: session)
        }
        let user = SessionUser(
          sub: "u", name: "U", email: nil, roles: ["submitter"], accessToken: "t",
          expiry: Date().addingTimeInterval(3600))
        return "\(await req.draftContent(draft, user: user))"
      }
      try await app.testing().test(.GET, "t") { res in
        out =
          res.body.string == "kept" ? .kept : res.body.string == "lost" ? .lost : .unknown
      }
    }
    return out
  }

  private func session(record: String = "new", reservation: String? = "drf-1") -> EditSession {
    EditSession(
      recordId: record, fields: [:], stagedCoverAssetId: nil, sampleAssetIds: nil,
      createdAt: Date(), updatedAt: Date(), reservationId: reservation)
  }

  @Test("a saved draft with its session is kept")
  func sessionPresent() async throws {
    #expect(try await contentState(draft(), session: session()) == .kept)
  }

  @Test("a saved draft with no session is lost")
  func sessionMissing() async throws {
    #expect(try await contentState(draft(), session: nil) == .lost)
  }

  @Test("a session for another reservation or another record does not keep the draft")
  func sessionMismatch() async throws {
    #expect(try await contentState(draft(), session: session(reservation: "drf-9")) == .lost)
    #expect(try await contentState(draft(), session: session(record: "vol-1")) == .lost)
    #expect(try await contentState(draft(), session: session(reservation: nil)) == .lost)
  }

  @Test("a session store that does not answer is unknown, never lost")
  func storeDown() async throws {
    #expect(try await contentState(draft(), session: nil, storeUp: false) == .unknown)
  }

  @Test("a configured session store that refuses connections is unknown, and remembered")
  func configuredStoreDown() async throws {
    var states: [String] = []
    try await withApp { app in
      app.memoryCache = NIOLockedValueBox([:])
      app.redis(.editSession).configuration = try RedisConfiguration(
        hostname: "127.0.0.1", port: 1)
      app.editSessionRedisConfigured = true
      let drafts = [draft()]
      app.get("t") { req async -> String in
        let user = SessionUser(
          sub: "u", name: "U", email: nil, roles: ["submitter"], accessToken: "t",
          expiry: Date().addingTimeInterval(3600))
        let state = await req.draftContent(drafts[0], user: user)
        let down: Bool? = await req.cacheService.get("catalog:edit-session-down")
        return "\(state)-\(down == true)"
      }
      for _ in 0..<2 {
        try await app.testing().test(.GET, "t") { states.append($0.body.string) }
      }
    }
    #expect(states == ["unknown-true", "unknown-true"])
  }

  @Test("a store remembered as down is not read at all, even when a session is there")
  func downFlagSkipsTheRead() async throws {
    var states: [String] = []
    try await withApp { app in
      app.memoryEditSessions = NIOLockedValueBox([:])
      app.memoryCache = NIOLockedValueBox([:])
      let stored = session()
      app.get("t") { req async -> String in
        try? await req.editSessions.set(
          userID: "u", recordType: recordTypeVolume, session: stored)
        let user = SessionUser(
          sub: "u", name: "U", email: nil, roles: ["submitter"], accessToken: "t",
          expiry: Date().addingTimeInterval(3600))
        let before = await req.draftContent(draft(), user: user)
        await req.cacheService.set("catalog:edit-session-down", value: true, ttlSeconds: 30)
        let after = await req.draftContent(draft(), user: user)
        return "\(before)-\(after)"
      }
      try await app.testing().test(.GET, "t") { states.append($0.body.string) }
    }
    #expect(states == ["kept-unknown"])
  }

  @Test("a draft never saved has no content to lose")
  func neverSaved() async throws {
    #expect(try await contentState(draft(saved: nil), session: nil) == .kept)
  }

  @Test("an expired draft is expired, not lost")
  func expiredIsNotLost() async throws {
    #expect(try await contentState(draft(expired: true), session: nil) == .kept)
  }

  // MARK: the notice and My submissions

  private func notice(_ drafts: [VolumeDraft], lost: Set<String>) -> LeafDraftNotice? {
    I18n.ensureLoaded()
    return buildDraftNotice(
      drafts: drafts, now: now, table: I18n.tables["en"] ?? [:], basePath: "/catalog",
      returnTo: "/catalog/browse", keepDays: 30, lost: lost)
  }

  @Test("a lost draft's notice says so and offers Start again, ahead of an expiry warning")
  func lostNotice() throws {
    let soon = draft("drf-2", record: "vol-2")
    let found = try #require(notice([soon, draft()], lost: ["drf-1"]))
    #expect(found.lost && found.message == "Your draft was lost. Its saved changes are gone.")
    #expect(found.discardURL == "/catalog/my-submissions/drafts/drf-1/discard")
    #expect(found.continueURL == "/catalog/volumes/new")
  }

  @Test("with nothing lost the notice is as before")
  func notLostNotice() {
    #expect(notice([draft()], lost: [])?.lost != true)
  }

  private func myPage(lost: Set<String>, unknown: Bool = false) async throws -> String {
    var body = ""
    I18n.ensureLoaded()
    try await withApp { app in
      app.views.use(.leaf)
      app.get("t") { req async throws -> View in
        let user = SessionUser(
          sub: "u", name: "U", email: nil, roles: ["submitter"], accessToken: "t",
          expiry: Date().addingTimeInterval(3600))
        let context = MySubmissionsController.context(
          type: "volume", table: I18n.tables["en"] ?? [:], basePath: "", caps: nil, open: nil,
          decided: nil, drafts: [self.draft()], user: user, meta: await PageMeta.make(req),
          lostDrafts: lost, draftContentUnknown: unknown)
        return try await req.view.render("my-submissions", context)
      }
      try await app.testing().test(.GET, "t") { body = $0.body.string }
    }
    return body
  }

  @Test("My submissions marks a lost draft and offers Start again back to its entry page")
  func myPageLost() async throws {
    let body = try await myPage(lost: ["drf-1"])
    #expect(body.contains("This draft was lost."))
    #expect(body.contains("name=\"returnTo\" value=\"/volumes/new\""))
    #expect(body.contains(">Start again<"))
  }

  @Test("My submissions with an unchecked store says drafts cannot be checked, not lost")
  func myPageUnknown() async throws {
    let body = try await myPage(lost: [], unknown: true)
    #expect(body.contains("Your drafts cannot be checked right now."))
    #expect(!body.contains("This draft was lost."))
  }

  // MARK: the entry page

  private struct Api {
    let drafts = NIOLockedValueBox<String>("[]")
    let reserves = NIOLockedValueBox(0)
    let discards = NIOLockedValueBox(0)
  }

  private func withApi(
    drafts: String, _ test: (Application, Api) async throws -> Void
  ) async throws {
    I18n.ensureLoaded()
    let api = Api()
    api.drafts.withLockedValue { $0 = drafts }
    let fake = try await Application.make(Environment(name: "testing", arguments: ["vapor"]))
    fake.http.server.configuration.hostname = "127.0.0.1"
    fake.http.server.configuration.port = 0
    fake.get("volume-drafts") { _ async -> Response in
      Response(
        status: .ok, headers: ["content-type": "application/json"],
        body: .init(string: api.drafts.withLockedValue { $0 }))
    }
    fake.post("volume-drafts") { _ async -> Response in
      api.reserves.withLockedValue { $0 += 1 }
      // A fresh reservation has never been saved.
      api.drafts.withLockedValue {
        $0 =
          #"[{"id":"drf-2","recordId":"new","expiresAt":"2999-01-01T00:00:00Z","expired":false}]"#
      }
      return Response(
        status: .ok, headers: ["content-type": "application/json"],
        body: .init(string: #"{"required":true,"id":"drf-2","recordId":"new"}"#))
    }
    fake.delete("volume-drafts", ":id") { _ async -> Response in
      api.discards.withLockedValue { $0 += 1 }
      api.drafts.withLockedValue { $0 = "[]" }
      return Response(status: .noContent)
    }
    fake.get("volumes", ":id") { _ async -> Response in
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
        app.memoryCache = NIOLockedValueBox([:])
        app.memoryEditSessions = NIOLockedValueBox([:])
        app.editSessionRedisConfigured = true
        app.draftListTimeout = .seconds(30)
        app.backendConfig = BackendConfig(
          catalogAPIURL: "http://127.0.0.1:\(port)", gameSystemsAPIURL: "unused",
          profilesAPIURL: "unused", gameRoomAPIURL: "unused", adminAPIURL: nil,
          volumeTagsLimit: 20)
        var newVolume = NewVolumeController()
        newVolume.resolveUser = { _ in
          SessionUser(
            sub: "abc", name: "P", email: nil, roles: ["submitter"], accessToken: "tok-1",
            expiry: Date().addingTimeInterval(3600))
        }
        try app.register(collection: newVolume)
        var mine = MySubmissionsController()
        mine.sectionTimeout = .seconds(30)
        mine.resolveUser = newVolume.resolveUser
        try app.register(collection: mine)
        var volumes = VolumesController()
        volumes.resolveUser = newVolume.resolveUser
        try app.register(collection: volumes)
        try await test(app, api)
      }
    } catch {
      try? await fake.asyncShutdown()
      throw error
    }
    try await fake.asyncShutdown()
  }

  private let savedDraft =
    #"[{"id":"drf-1","recordId":"new","expiresAt":"2999-01-01T00:00:00Z","expired":false,"lastSavedAt":"2027-01-14T08:00:00Z"}]"#
  private let unsavedDraft =
    #"[{"id":"drf-1","recordId":"new","expiresAt":"2999-01-01T00:00:00Z","expired":false}]"#

  private func openNew(_ app: Application) async throws -> (HTTPStatus, String) {
    var out: (HTTPStatus, String) = (.ok, "")
    try await app.testing().test(.GET, "volumes/new") { out = ($0.status, $0.body.string) }
    return out
  }

  @Test("opening a new volume over a saved draft whose content is gone says it was lost")
  func entryLost() async throws {
    try await withApi(drafts: savedDraft) { app, api in
      let (status, body) = try await openNew(app)
      #expect(status == .ok)
      #expect(body.contains("Your draft was lost") && body.contains(">Start again<"))
      #expect(!body.contains("name=\"title\""))
      #expect(api.reserves.withLockedValue { $0 } == 0)
    }
  }

  @Test("a draft never saved opens the empty form, and the saved one with its session opens too")
  func entryNotLost() async throws {
    try await withApi(drafts: unsavedDraft) { app, _ in
      let (_, body) = try await openNew(app)
      #expect(!body.contains("Your draft was lost"))
    }
    try await withApi(drafts: savedDraft) { app, _ in
      app.memoryEditSessions?.withLockedValue {
        $0["edit-session:abc:volume"] = EditSession(
          recordId: "new", fields: [:], stagedCoverAssetId: nil, sampleAssetIds: nil,
          createdAt: Date(), updatedAt: Date(), reservationId: "drf-1")
      }
      let (_, body) = try await openNew(app)
      #expect(!body.contains("Your draft was lost"))
    }
  }

  @Test("Start again discards the lost draft and the next open reserves afresh, with no loop")
  func startAgainDoesNotLoop() async throws {
    try await withApi(drafts: savedDraft) { app, api in
      var location: String?
      try await app.testing().test(
        .POST, "my-submissions/drafts/drf-1/discard",
        beforeRequest: { try $0.content.encode(["returnTo": "/volumes/new"], as: .urlEncodedForm) }
      ) { location = $0.headers.first(name: .location) }
      #expect(location == "/volumes/new")
      #expect(api.discards.withLockedValue { $0 } == 1)
      let (_, body) = try await openNew(app)
      #expect(!body.contains("Your draft was lost"))
      #expect(api.reserves.withLockedValue { $0 } == 1)
      let (_, again) = try await openNew(app)
      #expect(!again.contains("Your draft was lost"))
    }
  }

  @Test("an editor holds no draft, so nothing is checked")
  func editorIsNotChecked() async throws {
    try await withApi(drafts: savedDraft) { app, _ in
      var result: VolumeDraft?
      app.get("t") { req async -> String in
        let user = SessionUser(
          sub: "abc", name: "E", email: nil, roles: ["editor"], accessToken: "t",
          expiry: Date().addingTimeInterval(3600))
        result = await req.lostDraft(recordID: "new", user: user)
        return "ok"
      }
      try await app.testing().test(.GET, "t") { _ in }
      #expect(result == nil)
    }
  }

  @Test("editing a volume over a saved draft whose content is gone says it was lost")
  func editEntryLost() async throws {
    let editDraft =
      #"[{"id":"drf-1","recordId":"vol-1","expiresAt":"2999-01-01T00:00:00Z","expired":false,"lastSavedAt":"2027-01-14T08:00:00Z"}]"#
    try await withApi(drafts: editDraft) { app, api in
      try await app.testing().test(.GET, "volumes/vol-1/edit") { res in
        #expect(res.body.string.contains("Your draft was lost"))
        #expect(res.body.string.contains("name=\"returnTo\" value=\"/volumes/vol-1/edit\""))
      }
      #expect(api.reserves.withLockedValue { $0 } == 0)
    }
  }
}
