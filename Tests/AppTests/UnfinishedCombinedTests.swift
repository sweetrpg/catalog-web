import Foundation
import NIOConcurrencyHelpers
import Testing
import Vapor
import VaporTesting

@testable import App

@Suite("Unfinished combined reviews")
struct UnfinishedCombinedTests {
  private let listJSON = """
    {"items":[
    {"type":"publisher","record_id":"pub-1","started_by":"auth0|u1","started_at":"2026-12-02T00:00:00Z",
    "submitted":[6,5],"can_cancel":true},
    {"type":"volume","record_id":"vol-9","started_by":"auth0|u2","submitted":[3],"can_cancel":false}],
    "total":2}
    """

  private struct Seen {
    let method: String
    let path: String
    let authorization: String?
  }

  private struct Reply {
    var status: HTTPStatus = .ok
    var body = "{}"
  }

  private func withFake(
    list: Reply? = nil, action: Reply = Reply(),
    _ test: (Application, NIOLockedValueBox<[Seen]>) async throws -> Void
  ) async throws {
    I18n.ensureLoaded()
    let seen = NIOLockedValueBox<[Seen]>([])
    let fake = try await Application.make(Environment(name: "testing", arguments: ["vapor"]))
    fake.http.server.configuration.hostname = "127.0.0.1"
    fake.http.server.configuration.port = 0
    let combined = list ?? Reply(body: listJSON)
    func json(_ reply: Reply) -> Response {
      Response(
        status: reply.status, headers: ["content-type": "application/json"],
        body: .init(string: reply.body))
    }
    fake.get("review-queue", "unfinished") { _ async -> Response in
      json(Reply(body: #"{"items":[],"total":0}"#))
    }
    fake.get("review-queue", "unfinished-combined") { _ async -> Response in json(combined) }
    for method in [HTTPMethod.POST, .DELETE] {
      fake.on(method, ":plural", ":id", "review") { req async -> Response in
        seen.withLockedValue {
          $0.append(
            Seen(
              method: method.rawValue, path: req.url.path,
              authorization: req.headers.bearerAuthorization?.token))
        }
        return json(action)
      }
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
        try await test(app, seen)
      }
    } catch {
      try? await fake.asyncShutdown()
      throw error
    }
    try await fake.asyncShutdown()
  }

  private func register(_ app: Application, roles: [String]?) throws {
    var controller = UnfinishedReviewsController()
    controller.resolveUser = { _ in
      roles.map {
        SessionUser(
          sub: "rev", name: "Reviewer", email: nil, roles: $0, accessToken: "tok-9",
          expiry: Date().addingTimeInterval(3600))
      }
    }
    try app.register(collection: controller)
  }

  @Test("the page lists combined plans with their versions and a cancel only where allowed")
  func lists() async throws {
    try await withFake { app, _ in
      try register(app, roles: ["editor"])
      try await app.testing().test(.GET, "review-queue/unfinished") { res in
        #expect(res.status == .ok)
        let body = res.body.string
        #expect(body.contains("Combined reviews"))
        #expect(body.contains("Publisher pub-1") && body.contains("Volume vol-9"))
        #expect(body.contains("Version 5, Version 6"))
        #expect(body.contains("/review-queue/unfinished/combined/publisher/pub-1/resume"))
        #expect(body.contains("/review-queue/unfinished/combined/publisher/pub-1/cancel"))
        #expect(!body.contains("/review-queue/unfinished/combined/volume/vol-9/cancel"))
        #expect(body.contains("/review-queue/publisher/pub-1/combined"))
        #expect(body.contains("cancel-plan-dialog"))
        #expect(!body.contains("No review is waiting"))
      }
    }
  }

  @Test("a combined list that cannot be read leaves the page working")
  func listFailureIsSoft() async throws {
    try await withFake(list: Reply(status: .notFound)) { app, _ in
      try register(app, roles: ["editor"])
      try await app.testing().test(.GET, "review-queue/unfinished") { res in
        #expect(res.status == .ok)
        #expect(res.body.string.contains("No review is waiting"))
        #expect(!res.body.string.contains("Combined reviews"))
      }
    }
  }

  @Test("resume posts to the record's review route and returns to the list")
  func resumes() async throws {
    try await withFake { app, seen in
      try register(app, roles: ["editor"])
      try await app.testing().test(.POST, "review-queue/unfinished/combined/publisher/pub-1/resume")
      {
        #expect($0.status == .seeOther)
        #expect($0.headers.first(name: .location) == "/review-queue/unfinished")
      }
      let call = try #require(seen.withLockedValue { $0.first })
      #expect(call.method == "POST" && call.path == "/publishers/pub-1/review")
      #expect(call.authorization == "tok-9")
    }
  }

  @Test("cancel deletes the record's review plan and returns to the list")
  func cancels() async throws {
    try await withFake { app, seen in
      try register(app, roles: ["editor"])
      try await app.testing().test(.POST, "review-queue/unfinished/combined/publisher/pub-1/cancel")
      {
        #expect($0.status == .seeOther)
      }
      let call = try #require(seen.withLockedValue { $0.first })
      #expect(call.method == "DELETE" && call.path == "/publishers/pub-1/review")
    }
  }

  @Test("a plan that is no longer listed is reported gone and nothing is sent")
  func unlistedPlan() async throws {
    try await withFake { app, seen in
      try register(app, roles: ["editor"])
      try await app.testing().test(.POST, "review-queue/unfinished/combined/studio/st-1/resume") {
        #expect($0.status == .unprocessableEntity)
        #expect($0.body.string.contains("no longer unfinished"))
      }
      #expect(seen.withLockedValue { $0.isEmpty })
    }
  }

  @Test(
    "catalog-api refusals re-render the list as 422 with their own message",
    arguments: [
      (HTTPStatus.conflict, #"{"error":"review_in_progress"}"#, "Another review"),
      (.conflict, #"{"error":"stale_review"}"#, "changed since this plan"),
      (.conflict, #"{"error":"cannot_cancel"}"#, "past the point"),
      (.internalServerError, "{}", "could not complete"),
      (.notFound, "{}", "no longer unfinished"),
    ])
  func refusals(status: HTTPStatus, body: String, message: String) async throws {
    try await withFake(action: Reply(status: status, body: body)) { app, _ in
      try register(app, roles: ["editor"])
      try await app.testing().test(.POST, "review-queue/unfinished/combined/publisher/pub-1/resume")
      {
        #expect($0.status == .unprocessableEntity)
        #expect($0.body.string.contains(message))
      }
    }
  }

  @Test("an unsafe type or ID, a non-reviewer, and an anonymous visitor never reach the API")
  func guards() async throws {
    try await withFake { app, seen in
      try register(app, roles: ["editor"])
      for path in [
        "review-queue/unfinished/combined/book/x-1/resume",
        "review-queue/unfinished/combined/publisher/a.b/cancel",
      ] {
        try await app.testing().test(.POST, path) { #expect($0.status == .notFound) }
      }
      #expect(seen.withLockedValue { $0.isEmpty })
    }
    try await withFake { app, seen in
      try register(app, roles: ["submitter"])
      try await app.testing().test(.POST, "review-queue/unfinished/combined/publisher/pub-1/resume")
      {
        #expect($0.status == .forbidden)
      }
      #expect(seen.withLockedValue { $0.isEmpty })
    }
    try await withFake { app, seen in
      try register(app, roles: nil)
      try await app.testing().test(.POST, "review-queue/unfinished/combined/publisher/pub-1/resume")
      {
        #expect($0.status == .seeOther)
        #expect($0.headers.first(name: .location)?.hasPrefix("/auth/login") == true)
      }
      #expect(seen.withLockedValue { $0.isEmpty })
    }
  }

  @Test("a combined page decodes as an object or a bare list, with defaults for missing fields")
  func decoding() throws {
    let object = try JSONDecoder().decode(UnfinishedCombinedPage.self, from: Data(listJSON.utf8))
    #expect(object.total == 2 && object.items[0].submitted == [6, 5] && object.items[0].canCancel)
    let list = try JSONDecoder().decode(
      UnfinishedCombinedPage.self, from: Data(#"[{"type":"person","record_id":"p-1"}]"#.utf8))
    #expect(list.total == 1 && list.items[0].submitted.isEmpty && !list.items[0].canCancel)
    let sparse = try JSONDecoder().decode(UnfinishedCombinedPage.self, from: Data("{}".utf8))
    #expect(sparse.items.isEmpty && sparse.total == 0)
  }

  @Test(
    "a combined list that fails for any reason but a missing route says so and hides the count",
    arguments: [HTTPStatus.internalServerError, .forbidden, .unauthorized])
  func listFailureIsLoud(status: HTTPStatus) async throws {
    try await withFake(list: Reply(status: status)) { app, _ in
      try register(app, roles: ["editor"])
      try await app.testing().test(.GET, "review-queue/unfinished") { res in
        #expect(res.status == .ok)
        let body = res.body.string
        #expect(body.contains("could not be loaded, so this list may be incomplete"))
        #expect(!body.contains("No review is waiting"))
        #expect(!body.contains("Unfinished ("))
      }
    }
  }

  @Test("the unfinished tab counts combined plans with the volume plans")
  func tabCount() async throws {
    try await withFake { app, _ in
      try register(app, roles: ["editor"])
      try await app.testing().test(.GET, "review-queue/unfinished") {
        #expect($0.body.string.contains("Unfinished (2)"))
      }
    }
  }

  @Test("the start time shows as a date")
  func startedAtIsADate() async throws {
    try await withFake { app, _ in
      try register(app, roles: ["editor"])
      try await app.testing().test(.GET, "review-queue/unfinished") {
        #expect($0.body.string.contains("(2026-12-02)"))
        #expect(!$0.body.string.contains("T00:00:00Z"))
      }
    }
  }

  @Test("an expired session while resuming goes to sign in, and a failed list re-renders as 422")
  func actionReadFailures() async throws {
    try await withFake(list: Reply(status: .unauthorized)) { app, seen in
      try register(app, roles: ["editor"])
      try await app.testing().test(.POST, "review-queue/unfinished/combined/publisher/pub-1/resume")
      {
        #expect($0.status == .seeOther)
        #expect($0.headers.first(name: .location)?.hasPrefix("/auth/login") == true)
      }
      #expect(seen.withLockedValue { $0.isEmpty })
    }
    try await withFake(list: Reply(status: .internalServerError)) { app, seen in
      try register(app, roles: ["editor"])
      try await app.testing().test(.POST, "review-queue/unfinished/combined/publisher/pub-1/resume")
      {
        #expect($0.status == .unprocessableEntity)
        #expect($0.body.string.contains("could not complete"))
      }
      #expect(seen.withLockedValue { $0.isEmpty })
    }
  }

  @Test("an expired session on the action itself goes to sign in")
  func actionUnauthorized() async throws {
    try await withFake(action: Reply(status: .unauthorized)) { app, _ in
      try register(app, roles: ["editor"])
      try await app.testing().test(.POST, "review-queue/unfinished/combined/publisher/pub-1/resume")
      {
        #expect($0.status == .seeOther)
        #expect($0.headers.first(name: .location)?.hasPrefix("/auth/login") == true)
      }
    }
  }
}
