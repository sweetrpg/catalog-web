import Foundation
import NIOConcurrencyHelpers
import Testing
import Vapor
import VaporTesting

@testable import App

@Suite("Draft expiry notice")
struct DraftNoticeTests {
  private let now = Date(timeIntervalSince1970: 1_800_000_000)  // 2027-01-15 08:00:00 UTC

  private func draft(
    _ id: String = "drf-1", record: String = "new", in seconds: TimeInterval, expired: Bool = false
  ) -> VolumeDraft {
    let formatter = ISO8601DateFormatter()
    return VolumeDraft(
      id: id, recordId: record, expiresAt: formatter.string(from: now.addingTimeInterval(seconds)),
      expired: expired)
  }

  private func notice(_ drafts: [VolumeDraft], keepDays: Int = 30) -> LeafDraftNotice? {
    I18n.ensureLoaded()
    return buildDraftNotice(
      drafts: drafts, now: now, table: I18n.tables["en"] ?? [:], basePath: "/catalog",
      returnTo: "/catalog/browse", keepDays: keepDays)
  }

  private let day: TimeInterval = 86_400

  @Test("a draft with more than a week left shows nothing")
  func farAway() {
    #expect(notice([draft(in: 8 * day)]) == nil)
    #expect(notice([]) == nil)
  }

  @Test("seven days or fewer shows the date and the days left")
  func warns() throws {
    let seven = try #require(notice([draft(in: 7 * day)]))
    #expect(seven.message == "Your draft expires in 7 days, on 2027-01-22 UTC.")
    #expect(seven.level == "warning" && !seven.expired)
    let three = try #require(notice([draft(in: 2.5 * day)]))
    #expect(three.message.contains("in 3 days"))
  }

  @Test("a day or less left is the stronger wording")
  func urgent() throws {
    for seconds in [day, day / 2, 60] {
      let urgent = try #require(notice([draft(in: seconds)]))
      #expect(urgent.message.contains("expires within a day"))
      #expect(urgent.message.contains("it will be lost"))
    }
  }

  @Test("an expired draft says when, and cannot be kept")
  func expired() throws {
    let result = try #require(notice([draft(in: -3 * day, expired: true)]))
    #expect(result.expired && result.level == "info")
    #expect(result.message == "Your draft expired on 2027-01-12 UTC. Its saved changes are gone.")
    #expect(result.discardLabel == "Dismiss")
    let byTime = try #require(notice([draft(in: -60)]))
    #expect(byTime.expired)
  }

  @Test("a live draft that is due wins over an expired one; a live one far off does not")
  func priority() throws {
    let expired = draft("old", in: -2 * day, expired: true)
    let soon = try #require(notice([expired, draft("soon", in: 3 * day)]))
    #expect(!soon.expired && soon.keepURL.contains("/soon/"))
    let farLive = try #require(notice([expired, draft("far", in: 20 * day)]))
    #expect(farLive.expired && farLive.keepURL.contains("/old/"))
  }

  @Test("the buttons point at routes that exist, for a new volume and an edit")
  func links() throws {
    let fresh = try #require(notice([draft(in: 3 * day)]))
    #expect(fresh.continueURL == "/catalog/volumes/new")
    #expect(fresh.keepURL == "/catalog/my-submissions/drafts/drf-1/keep")
    #expect(fresh.discardURL == "/catalog/my-submissions/drafts/drf-1/discard")
    #expect(fresh.keepLabel == "Keep for 30 more days" && fresh.discardLabel == "Discard draft")
    #expect(fresh.returnTo == "/catalog/browse")
    let edit = try #require(notice([draft(record: "vol-9", in: 3 * day)], keepDays: 14))
    #expect(edit.continueURL == "/catalog/volumes/vol-9/edit")
    #expect(edit.keepLabel == "Keep for 14 more days")
  }

  @Test("a date catalog-api writes with fractional seconds is read, and a bad one is ignored")
  func dates() throws {
    let fractional = VolumeDraft(
      id: "d", recordId: "new", expiresAt: "2027-01-17T08:00:00.123Z", expired: false)
    #expect(notice([fractional]) != nil)
    let bad = VolumeDraft(id: "d", recordId: "new", expiresAt: "soon", expired: false)
    #expect(notice([bad]) == nil)
  }

  // MARK: the visitor's check

  private struct Counts {
    var lists = 0
    var renews = 0
    var answeredLate = 0
  }

  private func withFake(
    drafts: String =
      #"[{"id":"drf-1","recordId":"new","expiresAt":"2999-01-01T00:00:00Z","expired":false}]"#,
    listStatus: HTTPStatus = .ok, listDelay: Duration = .zero, renewStatus: HTTPStatus = .ok,
    _ test: (Application, NIOLockedValueBox<Counts>) async throws -> Void
  ) async throws {
    I18n.ensureLoaded()
    let counts = NIOLockedValueBox(Counts())
    let stop = NIOLockedValueBox(false)
    let fake = try await Application.make(Environment(name: "testing", arguments: ["vapor"]))
    fake.http.server.configuration.hostname = "127.0.0.1"
    fake.http.server.configuration.port = 0
    fake.get("volume-drafts") { _ async -> Response in
      counts.withLockedValue { $0.lists += 1 }
      if listDelay > .zero, await holdAnswer(listDelay, stop: stop) {
        counts.withLockedValue { $0.answeredLate += 1 }
      }
      return Response(
        status: listStatus, headers: ["content-type": "application/json"],
        body: .init(string: drafts))
    }
    fake.put("volume-drafts", ":id", "renew") { _ async -> Response in
      counts.withLockedValue { $0.renews += 1 }
      return Response(status: renewStatus, body: .init(string: "{}"))
    }
    do { try await fake.startup() } catch {
      try? await fake.asyncShutdown()
      throw error
    }
    let port = try #require(fake.http.server.shared.localAddress?.port)
    do {
      try await withApp { app in
        app.views.use(.leaf)
        app.memoryCache = NIOLockedValueBox([:])
        app.draftListTimeout = .seconds(listDelay > .zero ? 1 : 30)
        app.memoryEditSessions = NIOLockedValueBox([:])
        app.editSessionRedisConfigured = true
        app.backendConfig = BackendConfig(
          catalogAPIURL: "http://127.0.0.1:\(port)", gameSystemsAPIURL: "unused",
          profilesAPIURL: "unused", gameRoomAPIURL: "unused", adminAPIURL: nil,
          volumeTagsLimit: 20)
        defer { stop.withLockedValue { $0 = true } }
        try await test(app, counts)
      }
    } catch {
      try? await fake.asyncShutdown()
      throw error
    }
    try await fake.asyncShutdown()
  }

  private func user(_ roles: [String]) -> SessionUser {
    SessionUser(
      sub: "abc", name: "P", email: nil, roles: roles, accessToken: "tok-1",
      expiry: Date().addingTimeInterval(3600))
  }

  /// Runs the check for a visitor with `roles` on a real request and reports what it found.
  private func check(
    _ app: Application, roles: [String], at date: Date? = nil
  ) async throws -> String {
    var out = ""
    // A route per call: a second registration at the same path would never be reached.
    let path = "check-\(UUID().uuidString)"
    app.get(.constant(path)) { req async -> String in
      let found = await req.draftNotice(for: user(roles), now: date ?? Date())
      return "\(found.notice?.message ?? "none")|\(found.checkFailed)"
    }
    try await app.testing().test(.GET, path) { out = $0.body.string }
    return out
  }

  @Test("a submitter's list is fetched once and cached, and the notice reads from it")
  func cached() async throws {
    let soon =
      #"[{"id":"drf-1","recordId":"new","expiresAt":"2027-01-17T08:00:00Z","expired":false}]"#
    try await withFake(drafts: soon) { app, counts in
      for _ in 0..<3 {
        let result = try await check(app, roles: ["submitter"], at: now)
        #expect(result == "Your draft expires in 2 days, on 2027-01-17 UTC.|false")
      }
      #expect(counts.withLockedValue { $0.lists } == 1)
    }
  }

  @Test("editors, admins, and visitors who cannot edit cost no call")
  func noCallForOthers() async throws {
    try await withFake { app, counts in
      for roles in [["editor"], ["admin"], ["viewer"], []] as [[String]] {
        let result1 = try await check(app, roles: roles)
        #expect(result1 == "none|false")
      }
      #expect(counts.withLockedValue { $0.lists } == 0)
    }
  }

  @Test("a failing list says the drafts could not be checked, and is not retried at once")
  func failureIsRemembered() async throws {
    try await withFake(listStatus: .internalServerError) { app, counts in
      for _ in 0..<3 {
        let result = try await check(app, roles: ["submitter"])
        #expect(result == "none|true")
      }
      #expect(counts.withLockedValue { $0.lists } == 1)
    }
  }

  @Test("a slow catalog-api gives up at its timeout, then reads as could-not-check")
  func slowListIsBounded() async throws {
    try await withFake(listDelay: .seconds(30)) { app, counts in
      let result2 = try await check(app, roles: ["submitter"])
      #expect(result2 == "none|true")
      // The page answered while the fake was still holding its reply back.
      #expect(counts.withLockedValue { $0.answeredLate } == 0)
    }
  }

  @Test("forgetting the list makes the next check fetch again")
  func forgetting() async throws {
    try await withFake { app, counts in
      let forgotten = NIOLockedValueBox(false)
      app.get("forget") { req async -> String in
        await req.forgetDraftList(for: user(["submitter"]))
        forgotten.withLockedValue { $0 = true }
        return "ok"
      }
      _ = try await check(app, roles: ["submitter"])
      try await app.testing().test(.GET, "forget") { _ in }
      #expect(forgotten.withLockedValue { $0 })
      app.get("check2") { req async -> String in
        _ = await req.draftNotice(for: user(["submitter"]))
        return "ok"
      }
      try await app.testing().test(.GET, "check2") { _ in }
      #expect(counts.withLockedValue { $0.lists } == 2)
    }
  }

  // MARK: the page

  private func page(_ configure: @escaping @Sendable (inout PageMeta) -> Void) async throws
    -> String
  {
    var body = ""
    try await withApp { app in
      app.views.use(.leaf)
      app.get("t") { req async throws -> View in
        var meta = await PageMeta.make(req)
        configure(&meta)
        return try await req.view.render(
          "volumes/draft-unavailable",
          DraftUnavailableContext(
            message: "m", myURL: "/my-submissions", backURL: "/volumes",
            user: LeafUser(
              SessionUser(
                sub: "a", name: "P", email: nil, roles: ["submitter"], accessToken: "t",
                expiry: Date().addingTimeInterval(3600))), meta: meta))
      }
      try await app.testing().test(.GET, "t") { body = $0.body.string }
    }
    return body
  }

  @Test("the notice renders its message and the three actions, escaped")
  func renders() async throws {
    let live = try #require(notice([draft(in: 2 * day)]))
    let body = try await page {
      $0.draftNotice = live
      $0.hasDraftNotice = true
    }
    #expect(body.contains("Your draft expires in 2 days"))
    #expect(body.contains("href=\"/catalog/volumes/new\""))
    #expect(body.contains("action=\"/catalog/my-submissions/drafts/drf-1/keep\""))
    #expect(body.contains("action=\"/catalog/my-submissions/drafts/drf-1/discard\""))
    #expect(body.contains("name=\"returnTo\" value=\"/catalog/browse\""))
    #expect(body.contains("data-confirm-dialog=\"draft-notice-drf-1\""))
    #expect(body.contains("Keep for 30 more days"))
    #expect(body.contains(">Continue<"))
  }

  @Test("a page rendered from a POST returns to the Referer's page, not its own POST-only URL")
  func returnTargetForPost() async throws {
    try await withFake { app, _ in
      app.get("page") { req async -> String in req.draftReturnTarget }
      app.post("page") { req async -> String in req.draftReturnTarget }
      var got: [String] = []
      try await app.testing().test(.GET, "page?type=volume&p=2") { got.append($0.body.string) }
      try await app.testing().test(
        .POST, "page",
        beforeRequest: {
          $0.headers.replaceOrAdd(name: .referer, value: "https://x.test/volumes/new?a=1")
        }
      ) { got.append($0.body.string) }
      try await app.testing().test(
        .POST, "page",
        beforeRequest: { $0.headers.replaceOrAdd(name: .referer, value: "https://x.test") }
      ) { got.append($0.body.string) }
      try await app.testing().test(.POST, "page") { got.append($0.body.string) }
      #expect(
        got == [
          "/page?type=volume&p=2", "/volumes/new?a=1", "/my-submissions?type=volume",
          "/my-submissions?type=volume",
        ])
    }
  }

  @Test("an expired notice offers Continue and Dismiss but no Keep")
  func rendersExpired() async throws {
    let gone = try #require(notice([draft(in: -2 * day, expired: true)]))
    let body = try await page {
      $0.draftNotice = gone
      $0.hasDraftNotice = true
    }
    #expect(body.contains("Your draft expired on"))
    #expect(!body.contains("/keep\""))
    #expect(body.contains(">Dismiss<"))
  }

  @Test("an unchecked draft list is said, and with nothing to say the page has no notice")
  func rendersFailureAndNothing() async throws {
    let failed = try await page { $0.draftCheckFailed = true }
    #expect(failed.contains("Draft reminders could not be checked"))
    let none = try await page { _ in }
    #expect(!none.contains("Draft reminders") && !none.contains("draft-notice-"))
  }

  // MARK: keeping and discarding from the notice

  private func registerMine(_ app: Application) throws {
    var controller = MySubmissionsController()
    controller.sectionTimeout = .seconds(30)
    controller.resolveUser = { _ in user(["submitter"]) }
    try app.register(collection: controller)
    app.get("dump") { req async -> String in
      await req.editSessions.get(userID: "abc", recordType: recordTypeVolume)?.reservationId
        ?? "none"
    }
  }

  private func post(_ app: Application, _ path: String, returnTo: String? = nil) async throws
    -> TestingHTTPResponse
  {
    var response: TestingHTTPResponse?
    try await app.testing().test(
      .POST, path,
      beforeRequest: {
        if let returnTo { try $0.content.encode(["returnTo": returnTo], as: .urlEncodedForm) }
      },
      afterResponse: { response = $0 })
    return try #require(response)
  }

  private func store(_ app: Application, reservation: String) {
    app.memoryEditSessions?.withLockedValue {
      $0["edit-session:abc:volume"] = EditSession(
        recordId: "new", fields: [:], stagedCoverAssetId: nil, sampleAssetIds: nil,
        createdAt: Date(), updatedAt: Date(), reservationId: reservation)
    }
  }

  @Test("keeping a live draft renews it, keeps the session, drops the cached list, and returns")
  func keeps() async throws {
    try await withFake { app, counts in
      try registerMine(app)
      store(app, reservation: "drf-1")
      app.memoryCache?.withLockedValue { $0["catalog:drafts:abc"] = Data("[]".utf8) }
      let res = try await post(app, "my-submissions/drafts/drf-1/keep", returnTo: "/volumes/new")
      #expect(res.status == .seeOther)
      #expect(res.headers.first(name: .location) == "/volumes/new")
      #expect(counts.withLockedValue { $0.renews } == 1)
      try await app.testing().test(.GET, "dump") { #expect($0.body.string == "drf-1") }
      #expect(app.memoryCache?.withLockedValue { $0["catalog:drafts:abc"] } == nil)
    }
  }

  @Test("a return address off this site is ignored")
  func returnIsSameSite() async throws {
    try await withFake { app, _ in
      try registerMine(app)
      for target in ["https://evil.example/x", "//evil.example/x"] {
        let res = try await post(app, "my-submissions/drafts/drf-1/keep", returnTo: target)
        #expect(res.headers.first(name: .location) == "/my-submissions?type=volume")
      }
    }
  }

  @Test("an expired draft, or one that is not yours, is not kept")
  func keepGuards() async throws {
    let expired =
      #"[{"id":"drf-1","recordId":"new","expiresAt":"2020-01-01T00:00:00Z","expired":true}]"#
    try await withFake(drafts: expired) { app, counts in
      try registerMine(app)
      let result3 = try await post(app, "my-submissions/drafts/drf-1/keep").status
      #expect(result3 == .seeOther)
      #expect(counts.withLockedValue { $0.renews } == 0)
    }
    try await withFake { app, counts in
      try registerMine(app)
      let result4 = try await post(app, "my-submissions/drafts/drf-other/keep").status
      #expect(result4 == .seeOther)
      let result5 = try await post(app, "my-submissions/drafts/a.b/keep").status
      #expect(result5 == .notFound)
      #expect(counts.withLockedValue { $0.renews } == 0)
    }
  }

  @Test("a renewal that fails, or a list that cannot be read, says the draft was not kept")
  func keepFailures() async throws {
    try await withFake(renewStatus: .conflict) { app, _ in
      try registerMine(app)
      let res = try await post(app, "my-submissions/drafts/drf-1/keep")
      #expect(res.status == .unprocessableEntity)
      #expect(res.body.string.contains("could not be kept"))
    }
    try await withFake(listStatus: .internalServerError) { app, counts in
      try registerMine(app)
      let res = try await post(app, "my-submissions/drafts/drf-1/keep")
      #expect(res.status == .unprocessableEntity)
      #expect(counts.withLockedValue { $0.renews } == 0)
    }
  }
}
