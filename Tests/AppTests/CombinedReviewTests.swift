import Foundation
import NIOConcurrencyHelpers
import Testing
import Vapor
import VaporTesting

@testable import App

@Suite("Combined review page")
struct CombinedReviewTests {
  private let viewJSON = """
    {"current":4,
    "submissions":[{"version":6,"submittedBy":"u2","submittedAt":"2026-12-02T00:00:00Z"},
    {"version":5,"submittedBy":"u1","submittedAt":"2026-12-01T00:00:00Z"}],
    "slots":[
    {"field":"title","kind":"value","current":"Rusthaven",
    "proposals":[{"content":"Rusthaven 2e","by":[5]},{"content":"Rust Haven","by":[6]}],
    "liveChanged":[6],"needsChoice":true},
    {"field":"publisher_ids","key":"pub-9","kind":"item","current":null,
    "proposals":[{"content":"pub-9","by":[5]}],"needsChoice":true},
    {"field":"tags","key":"horror","kind":"name","current":"horror",
    "proposals":[{"content":null,"by":[6]}],"needsChoice":true},
    {"field":"zzz_unknown","kind":"value","current":null,
    "proposals":[{"content":{"ids":["s1"],"titles":["Alpha","Beta"]},"by":[5,6]}],
    "needsChoice":true}],
    "entries":[{"type":"person","id":"per-1","version":1,"state":"submitted"}],
    "token":"abc","unfinished":true}
    """

  private struct Seen {
    let path: String
    let authorization: String?
  }

  private func withFake(
    status: HTTPStatus = .ok, body: String? = nil,
    _ test: (Application, NIOLockedValueBox<[Seen]>) async throws -> Void
  ) async throws {
    I18n.ensureLoaded()
    let seen = NIOLockedValueBox<[Seen]>([])
    let fake = try await Application.make(Environment(name: "testing", arguments: ["vapor"]))
    fake.http.server.configuration.hostname = "127.0.0.1"
    fake.http.server.configuration.port = 0
    let payload = body ?? viewJSON
    fake.get(":plural", ":id", "review") { req async -> Response in
      seen.withLockedValue {
        $0.append(Seen(path: req.url.path, authorization: req.headers.bearerAuthorization?.token))
      }
      return Response(
        status: status, headers: ["content-type": "application/json"], body: .init(string: payload))
    }
    do { try await fake.startup() } catch {
      try? await fake.asyncShutdown()
      throw error
    }
    let port = try #require(fake.http.server.shared.localAddress?.port)
    do {
      try await withApp { app in
        app.views.use(.leaf)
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

  private func register(_ app: Application, roles: [String]?) throws {
    var controller = CombinedReviewController()
    controller.resolveUser = { _ in
      roles.map {
        SessionUser(
          sub: "rev", name: "Reviewer", email: nil, roles: $0, accessToken: "tok-9",
          expiry: Date().addingTimeInterval(3600))
      }
    }
    try app.register(collection: controller)
  }

  @Test("a reviewer sees every slot, its proposals, who made them, and the live-change warning")
  func rendersSlots() async throws {
    try await withFake { app, seen in
      try register(app, roles: ["editor"])
      try await app.testing().test(.GET, "review-queue/volume/vol-1/combined") { res in
        #expect(res.status == .ok)
        let body = res.body.string
        #expect(body.contains("Rusthaven 2e") && body.contains("Rust Haven"))
        #expect(body.contains("(Version 5)") && body.contains("(Version 6)"))
        #expect(body.contains("Changed since the base of: Version 6"))
        #expect(body.contains("Publishers"))
        #expect(body.contains("<em>Remove</em>"))
        #expect(body.contains("Not on the list"))
        #expect(body.contains("zzz_unknown"))
        #expect(body.contains("Alpha, Beta"))
        #expect(body.contains("per-1"))
        #expect(body.contains("not finished"))
        let v5 = try #require(body.range(of: "Version 5: "))
        let v6 = try #require(body.range(of: "Version 6: "))
        #expect(v5.lowerBound < v6.lowerBound)
        #expect(!body.contains("type=\"radio\""))
      }
      let call = seen.withLockedValue { $0.first }
      #expect(call?.path == "/volumes/vol-1/review")
      #expect(call?.authorization == "tok-9")
    }
  }

  @Test(
    "each record type reads its own plural route",
    arguments: [
      ("publisher", "/publishers/x-1/review"), ("studio", "/studios/x-1/review"),
      ("person", "/persons/x-1/review"), ("license", "/licenses/x-1/review"),
    ])
  func routesPerType(type: String, path: String) async throws {
    try await withFake { app, seen in
      try register(app, roles: ["admin"])
      try await app.testing().test(.GET, "review-queue/\(type)/x-1/combined") {
        #expect($0.status == .ok)
      }
      #expect(seen.withLockedValue { $0.first?.path } == path)
    }
  }

  @Test(
    "an unknown type or an unsafe record ID is refused before any API call",
    arguments: ["review-queue/book/x-1/combined", "review-queue/volume/a.b/combined"])
  func refusesBadPaths(path: String) async throws {
    try await withFake { app, seen in
      try register(app, roles: ["editor"])
      try await app.testing().test(.GET, path) { #expect($0.status == .notFound) }
      #expect(seen.withLockedValue { $0.isEmpty })
    }
  }

  @Test("an anonymous visitor is sent to sign in, and a non-reviewer is refused")
  func access() async throws {
    try await withFake { app, seen in
      try register(app, roles: nil)
      try await app.testing().test(.GET, "review-queue/volume/vol-1/combined") {
        #expect($0.status == .seeOther)
        #expect($0.headers.first(name: .location)?.hasPrefix("/auth/login?return_to=") == true)
      }
      #expect(seen.withLockedValue { $0.isEmpty })
    }
    try await withFake { app, seen in
      try register(app, roles: ["submitter"])
      try await app.testing().test(.GET, "review-queue/volume/vol-1/combined") {
        #expect($0.status == .forbidden)
      }
      #expect(seen.withLockedValue { $0.isEmpty })
    }
  }

  @Test(
    "catalog-api failures map to not found or bad gateway",
    arguments: [(HTTPStatus.notFound, HTTPStatus.notFound), (.internalServerError, .badGateway)])
  func upstreamFailures(upstream: HTTPStatus, expected: HTTPStatus) async throws {
    try await withFake(status: upstream, body: "{}") { app, _ in
      try register(app, roles: ["editor"])
      try await app.testing().test(.GET, "review-queue/volume/vol-1/combined") {
        #expect($0.status == expected)
      }
    }
  }

  @Test("slot text reads each JSON shape")
  func jsonText() {
    #expect(JSONValue.null.text == "")
    #expect(JSONValue.number(3).text == "3")
    #expect(JSONValue.number(2.5).text == "2.5")
    #expect(JSONValue.bool(true).text == "true")
    #expect(JSONValue.array([.string("a"), .null, .string("b")]).text == "a, b")
    #expect(
      JSONValue.object(["role": .string("Author"), "person": .string("p1")]).text
        == "person: p1, role: Author")
  }

  @Test("null lists, a missing token, and missing flags still render")
  func nullsAndMissing() async throws {
    let json = """
      {"current":2,"submissions":null,"slots":[
      {"field":"title","kind":"value","current":"A","proposals":null,"liveChanged":null},
      {"field":"notes","proposals":[{"content":"B","by":null}]}],"entries":null}
      """
    try await withFake(body: json) { app, _ in
      try register(app, roles: ["editor"])
      try await app.testing().test(.GET, "review-queue/volume/vol-1/combined") { res in
        #expect(res.status == .ok)
        #expect(res.body.string.contains("Current version 2"))
        #expect(res.body.string.contains(">B"))
      }
    }
  }

  @Test("an unreadable catalog-api body is a bad gateway, not a server error")
  func unreadable() async throws {
    try await withFake(body: #"{"slots":{"not":"a list"}}"#) { app, _ in
      try register(app, roles: ["editor"])
      try await app.testing().test(.GET, "review-queue/volume/vol-1/combined") {
        #expect($0.status == .badGateway)
      }
    }
  }

  @Test("cover and sample slots show their asset ids, and odd content shapes do not break the page")
  func imageAndOddSlots() async throws {
    let json = """
      {"current":1,"submissions":[],"entries":[],"slots":[
      {"field":"cover_asset_id","kind":"value","current":"vol-1","proposals":[{"content":"stg-9","by":[2]}]},
      {"field":"sample_asset_ids","kind":"value","current":null,
      "proposals":[{"content":["stg-1","stg-2"],"by":[2]}]},
      {"field":"systems","kind":"value","current":{"titles":"not a list"},
      "proposals":[{"content":7,"by":[2]}]}]}
      """
    try await withFake(body: json) { app, _ in
      try register(app, roles: ["editor"])
      try await app.testing().test(.GET, "review-queue/volume/vol-1/combined") { res in
        #expect(res.status == .ok)
        let body = res.body.string
        #expect(body.contains("Cover image") && body.contains("stg-9"))
        #expect(body.contains("Sample images") && body.contains("stg-1, stg-2"))
        #expect(body.contains("titles: not a list"))
        #expect(body.contains(">7"))
      }
    }
  }

  @Test("the review token never reaches the page")
  func tokenHidden() async throws {
    try await withFake { app, _ in
      try register(app, roles: ["editor"])
      try await app.testing().test(.GET, "review-queue/volume/vol-1/combined") {
        #expect(!$0.body.string.contains("\"abc\"") && !$0.body.string.contains("value=\"abc"))
      }
    }
  }

  @Test("a viewer is refused and an anonymous visitor is sent to sign in before any path check")
  func accessOrder() async throws {
    try await withFake { app, seen in
      try register(app, roles: ["viewer"])
      try await app.testing().test(.GET, "review-queue/volume/vol-1/combined") {
        #expect($0.status == .forbidden)
      }
      #expect(seen.withLockedValue { $0.isEmpty })
    }
    try await withFake { app, _ in
      try register(app, roles: nil)
      try await app.testing().test(.GET, "review-queue/book/a.b/combined") {
        #expect($0.status == .seeOther)
      }
    }
  }
}
