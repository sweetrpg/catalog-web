import Foundation
import NIOConcurrencyHelpers
import Testing
import Vapor
import VaporTesting

@testable import App

@Suite("Review queue edits")
struct ReviewEditsTests {
  private let editsJSON = """
    {"items":[
    {"type":"publisher","recordId":"pub-1","name":"Alpha Press","current":4,"submissions":2,
    "oldestSubmittedAt":"2026-12-01T10:00:00Z","unfinished":true},
    {"type":"publisher","recordId":"pub-2","name":"","current":1,"submissions":1},
    {"type":"studio","recordId":"st-1","name":"Wrong Type","current":1,"submissions":1},
    {"type":"publisher","recordId":"a.b","name":"Bad Id","current":1,"submissions":1},
    {"type":"publisher","recordId":"pub-3","name":"  <b>x</b>  ","current":"2","submissions":1.0,
    "oldestSubmittedAt":"soon"},
    {"type":"publisher","recordId":"pub-4","name":"   ","current":1,"submissions":1,
    "oldestSubmittedAt":"2026-12-02T01:02:03.456Z"}],
    "total":9}
    """

  private func withFake(
    edits: (HTTPStatus, String)? = nil, editsDelay: Duration = .zero,
    _ test: (Application, NIOLockedValueBox<[String]>) async throws -> Void
  ) async throws {
    I18n.ensureLoaded()
    let seen = NIOLockedValueBox<[String]>([])
    let stop = NIOLockedValueBox(false)
    let fake = try await Application.make(Environment(name: "testing", arguments: ["vapor"]))
    fake.http.server.configuration.hostname = "127.0.0.1"
    fake.http.server.configuration.port = 0
    let reply = edits ?? (.ok, editsJSON)
    fake.get("review-queue", "edits") { req async -> Response in
      seen.withLockedValue {
        $0.append(req.url.string + "|" + (req.headers.bearerAuthorization?.token ?? ""))
      }
      if editsDelay > .zero, await holdAnswer(editsDelay, stop: stop) {
        seen.withLockedValue { $0.append("answered-late") }
      }
      return Response(
        status: reply.0, headers: ["content-type": "application/json"],
        body: .init(string: reply.1))
    }
    fake.get("review-queue", "pending") { _ async -> Response in
      Response(
        status: .ok, headers: ["content-type": "application/json"],
        body: .init(string: #"{"items":[],"total":0}"#))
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
        app.backendConfig = BackendConfig(
          catalogAPIURL: "http://127.0.0.1:\(port)", gameSystemsAPIURL: "unused",
          profilesAPIURL: "unused", gameRoomAPIURL: "unused", adminAPIURL: nil,
          volumeTagsLimit: 20)
        defer { stop.withLockedValue { $0 = true } }
        try await test(app, seen)
      }
    } catch {
      try? await fake.asyncShutdown()
      throw error
    }
    try await fake.asyncShutdown()
  }

  private func register(
    _ app: Application, roles: [String]?, timeout: Duration = .seconds(30)
  ) throws {
    var controller = ReviewQueueController()
    controller.sectionTimeout = timeout
    controller.resolveUser = { _ in
      roles.map {
        SessionUser(
          sub: "rev", name: "R", email: nil, roles: $0, accessToken: "tok-9",
          expiry: Date().addingTimeInterval(3600))
      }
    }
    try app.register(collection: controller)
  }

  @Test("edited published records are listed with a link to their combined review")
  func lists() async throws {
    try await withFake { app, seen in
      try register(app, roles: ["editor"])
      try await app.testing().test(.GET, "review-queue?type=publisher") { res in
        #expect(res.status == .ok)
        let body = res.body.string
        #expect(body.contains("Edits to published records"))
        #expect(body.contains("href=\"/review-queue/publisher/pub-1/combined\""))
        #expect(body.contains("Alpha Press") && body.contains("Version 4"))
        #expect(body.contains("2026-12-01") && body.contains("Decision unfinished"))
        // A record with no name shows its ID; a row for another type or an unsafe ID is left out.
        #expect(body.contains("href=\"/review-queue/publisher/pub-2/combined\""))
        #expect(!body.contains("Wrong Type") && !body.contains("Bad Id"))
        #expect(!body.contains("a.b/combined"))
        // Nine in total, six returned, four listed: three are not returned (not five).
        #expect(body.contains("3 more records are not listed here."))
        // Names are escaped; a whitespace-only name falls back to the ID; a bad date shows nothing.
        #expect(body.contains("&lt;b&gt;x&lt;/b&gt;") && !body.contains("<b>x</b>"))
        #expect(body.contains(">pub-4</a>") && body.contains("2026-12-02"))
        #expect(body.contains("Version 2"))
      }
      let call = try #require(
        seen.withLockedValue { $0.first { $0.contains("/review-queue/edits") } })
      #expect(
        call.contains("type=publisher") && call.contains("limit=50") && call.hasSuffix("|tok-9"))
    }
  }

  @Test("a slow catalog-api list costs the queue its timeout at most and reads as failed")
  func slowList() async throws {
    try await withFake(editsDelay: .seconds(30)) { app, seen in
      try register(app, roles: ["editor"], timeout: .seconds(1))
      try await app.testing().test(.GET, "review-queue?type=publisher") { res in
        #expect(res.status == .ok)
        #expect(res.body.string.contains("could not be loaded. The new submissions above"))
        #expect(res.body.string.contains("Nothing is waiting for review."))
      }
      // The page answered while the fake was still holding its reply back.
      #expect(!seen.withLockedValue { $0.contains("answered-late") })
    }
  }

  @Test("an expired session on the list goes to sign in")
  func signIn() async throws {
    try await withFake(edits: (.unauthorized, "{}")) { app, _ in
      try register(app, roles: ["editor"])
      try await app.testing().test(.GET, "review-queue?type=publisher") {
        #expect($0.status == .seeOther)
        #expect($0.headers.first(name: .location)?.hasPrefix("/auth/login?return_to=") == true)
      }
    }
  }

  @Test("a catalog-api without the list shows no section and the page still works")
  func olderApi() async throws {
    try await withFake(edits: (.notFound, "{}")) { app, _ in
      try register(app, roles: ["editor"])
      try await app.testing().test(.GET, "review-queue?type=publisher") { res in
        #expect(res.status == .ok)
        #expect(!res.body.string.contains("Edits to published records"))
        #expect(res.body.string.contains("Nothing is waiting for review."))
      }
    }
  }

  @Test(
    "a failing list says so without touching the pending list",
    arguments: [HTTPStatus.internalServerError, .forbidden])
  func failure(status: HTTPStatus) async throws {
    try await withFake(edits: (status, "{}")) { app, _ in
      try register(app, roles: ["editor"])
      try await app.testing().test(.GET, "review-queue?type=publisher") { res in
        #expect(res.status == .ok)
        #expect(res.body.string.contains("could not be loaded. The new submissions above"))
        #expect(res.body.string.contains("Nothing is waiting for review."))
      }
    }
  }

  @Test("a list with no rows shows no section, and an unreadable body counts as a failure")
  func emptyAndUnreadable() async throws {
    try await withFake(edits: (.ok, #"{"items":null,"total":0}"#)) { app, _ in
      try register(app, roles: ["editor"])
      try await app.testing().test(.GET, "review-queue?type=publisher") {
        #expect(!$0.body.string.contains("Edits to published records"))
      }
    }
    try await withFake(edits: (.ok, "not json")) { app, _ in
      try register(app, roles: ["editor"])
      try await app.testing().test(.GET, "review-queue?type=publisher") {
        #expect($0.status == .ok && $0.body.string.contains("could not be loaded"))
      }
    }
  }

  @Test("only reviewers reach the queue, and nothing is asked of catalog-api for others")
  func access() async throws {
    try await withFake { app, seen in
      try register(app, roles: ["submitter"])
      try await app.testing().test(.GET, "review-queue?type=publisher") {
        #expect($0.status == .forbidden)
      }
      #expect(seen.withLockedValue { $0.isEmpty })
    }
    try await withFake { app, seen in
      try register(app, roles: nil)
      try await app.testing().test(.GET, "review-queue?type=publisher") {
        #expect($0.status == .seeOther)
      }
      #expect(seen.withLockedValue { $0.isEmpty })
    }
  }

  @Test("an unknown type falls back to volumes for the list too")
  func unknownType() async throws {
    try await withFake { app, seen in
      try register(app, roles: ["editor"])
      try await app.testing().test(.GET, "review-queue?type=book") { #expect($0.status == .ok) }
      let call = try #require(
        seen.withLockedValue { $0.first { $0.contains("/review-queue/edits") } })
      #expect(call.contains("type=volume"))
    }
  }

  @Test("an edit row decodes with every field missing")
  func decodesSparse() throws {
    let page = try JSONDecoder().decode(PendingEditsPage.self, from: Data("{}".utf8))
    #expect(page.items.isEmpty && page.total == 0)
    let row = try JSONDecoder().decode(PendingEdit.self, from: Data(#"{"recordId":"x"}"#.utf8))
    #expect(row.recordId == "x" && row.submissions == 0 && !row.unfinished)
  }
}
