import Foundation
import NIOConcurrencyHelpers
import Testing
import Vapor
import VaporTesting

@testable import App

@Suite("My submission outcome")
struct MySubmissionOutcomeTests {
  private let outcomeJSON = """
    {"state":"partially_accepted","resultingVersion":7,"comment":"Thanks <b>a lot</b>",
    "changes":[
    {"field":"title","proposed":"Rusthaven 2e","outcome":"replaced","result":"Rust Haven"},
    {"field":"tags","key":"horror","proposed":null,"outcome":"not_applied","result":"horror"},
    {"field":"notes","proposed":"x","outcome":"surprising","result":"x"}]}
    """

  private struct Seen {
    let path: String
    let authorization: String?
  }

  private func withFake(
    status: HTTPStatus = .ok, body: String? = nil, drop: Bool = false,
    _ test: (Application, NIOLockedValueBox<[Seen]>) async throws -> Void
  ) async throws {
    I18n.ensureLoaded()
    let seen = NIOLockedValueBox<[Seen]>([])
    let fake = try await Application.make(Environment(name: "testing", arguments: ["vapor"]))
    fake.http.server.configuration.hostname = "127.0.0.1"
    fake.http.server.configuration.port = 0
    let payload = body ?? outcomeJSON
    fake.get(":plural", ":id", "versions", ":version", "outcome") { req async -> Response in
      seen.withLockedValue {
        $0.append(
          Seen(path: req.url.path, authorization: req.headers.bearerAuthorization?.token))
      }
      if drop {
        return Response(
          status: .ok, headers: ["content-length": "100"],
          body: .init(stream: { writer in _ = writer.write(.error(Abort(.internalServerError))) }))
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
    var controller = MySubmissionsController()
    controller.sectionTimeout = .seconds(30)
    controller.resolveUser = { _ in
      roles.map {
        SessionUser(
          sub: "abc", name: "Submitter", email: nil, roles: $0, accessToken: "tok-1",
          expiry: Date().addingTimeInterval(3600))
      }
    }
    try app.register(collection: controller)
  }

  private let path = "my-submissions/publisher/pub-1/3/outcome"

  @Test("the page shows the state, resulting version, comment, and what happened to each change")
  func rendersOutcome() async throws {
    try await withFake { app, seen in
      try register(app, roles: ["submitter"])
      try await app.testing().test(.GET, path) { res in
        #expect(res.status == .ok)
        let body = res.body.string
        #expect(body.contains("Resulting version: 7"))
        #expect(body.contains("href=\"/publishers/pub-1\""))
        #expect(body.contains("Replaced by another value") && body.contains("Not applied"))
        #expect(body.contains("surprising"))
        #expect(body.contains("Rust Haven") && body.contains("Rusthaven 2e"))
        #expect(body.contains("Thanks &lt;b&gt;a lot&lt;/b&gt;"))
        #expect(!body.contains("<b>a lot</b>"))
      }
      let call = try #require(seen.withLockedValue { $0.first })
      #expect(call.path == "/publishers/pub-1/versions/3/outcome" && call.authorization == "tok-1")
    }
  }

  @Test(
    "no recorded result, or a null change list, reads as nothing recorded",
    arguments: [
      (HTTPStatus.notFound, "{}"), (.ok, #"{"state":"live","changes":null}"#),
      (.ok, #"{"changes":[]}"#),
    ])
  func nothingRecorded(status: HTTPStatus, body: String) async throws {
    try await withFake(status: status, body: body) { app, _ in
      try register(app, roles: ["submitter"])
      try await app.testing().test(.GET, path) { res in
        #expect(res.status == .ok)
        #expect(res.body.string.contains("decided without a combined review"))
      }
    }
  }

  @Test("a failed read is a notice on the page, never an error status")
  func failedRead() async throws {
    for status in [HTTPStatus.internalServerError, .forbidden, .badGateway] {
      try await withFake(status: status, body: "{}") { app, _ in
        try register(app, roles: ["submitter"])
        try await app.testing().test(.GET, path) { res in
          #expect(res.status == .ok)
          #expect(res.body.string.contains("could not be loaded"))
          #expect(!res.body.string.contains("decided without a combined review"))
        }
      }
    }
    try await withFake(drop: true) { app, _ in
      try register(app, roles: ["submitter"])
      try await app.testing().test(.GET, path) {
        #expect($0.status == .ok && $0.body.string.contains("could not be loaded"))
      }
    }
    try await withFake(body: "not json") { app, _ in
      try register(app, roles: ["submitter"])
      try await app.testing().test(.GET, path) {
        #expect($0.status == .ok && $0.body.string.contains("could not be loaded"))
      }
    }
  }

  @Test("an expired session goes to sign in")
  func signIn() async throws {
    try await withFake(status: .unauthorized, body: "{}") { app, _ in
      try register(app, roles: ["submitter"])
      try await app.testing().test(.GET, path) {
        #expect($0.status == .seeOther)
        #expect($0.headers.first(name: .location)?.hasPrefix("/auth/login?return_to=") == true)
      }
    }
  }

  @Test("a bad type, record ID, or version, a viewer, and an anonymous visitor never reach the API")
  func guards() async throws {
    try await withFake { app, seen in
      try register(app, roles: ["submitter"])
      for bad in [
        "my-submissions/book/pub-1/3/outcome", "my-submissions/publisher/a.b/3/outcome",
        "my-submissions/publisher/pub-1/x/outcome", "my-submissions/publisher/pub-1/-1/outcome",
        "my-submissions/publisher/pub-1/0/outcome",
        "my-submissions/publisher/pub-1/99999999999999999999/outcome",
      ] {
        try await app.testing().test(.GET, bad) { #expect($0.status == .notFound) }
      }
      #expect(seen.withLockedValue { $0.isEmpty })
    }
    try await withFake { app, seen in
      try register(app, roles: ["viewer"])
      try await app.testing().test(.GET, path) { #expect($0.status == .forbidden) }
      #expect(seen.withLockedValue { $0.isEmpty })
    }
    try await withFake { app, seen in
      try register(app, roles: nil)
      try await app.testing().test(.GET, path) { #expect($0.status == .seeOther) }
      #expect(seen.withLockedValue { $0.isEmpty })
    }
  }

  @Test("a volume's result links to the record and the resulting version")
  func volumeLinks() async throws {
    try await withFake { app, _ in
      try register(app, roles: ["submitter"])
      try await app.testing().test(.GET, "my-submissions/volume/vol-1/3/outcome") { res in
        let body = res.body.string
        #expect(body.contains("href=\"/volumes/vol-1\""))
        #expect(body.contains("href=\"/volumes/vol-1/versions/7\""))
      }
    }
  }

  @Test("the route plurals and the review queue types are the same five record types")
  func sameTypes() {
    #expect(Set(submissionRoutePlurals.keys) == Set(reviewQueueTypes))
  }

  @Test(
    "only rows a review decided link to a result",
    arguments: [
      ("live", true), ("rejected", true), ("returned", true), ("partially_accepted", true),
      ("submitted", false), ("withdrawn", false),
    ])
  func rowLinkStates(state: String, linked: Bool) {
    let row = leafOwnSubmission(
      recordId: "pub-1", version: 3, title: "T", state: state, submittedAt: nil, note: nil,
      type: "publisher", basePath: "", stateLabel: state)
    #expect(row.hasOutcome == linked)
  }

  @Test("only decided rows link to a result")
  func rowLink() {
    let decided = leafOwnSubmission(
      recordId: "pub-1", version: 3, title: "T", state: "live", submittedAt: nil, note: nil,
      type: "publisher", basePath: "/catalog", stateLabel: "Live")
    #expect(decided.hasOutcome)
    #expect(decided.outcomeURL == "/catalog/my-submissions/publisher/pub-1/3/outcome")
    let open = leafOwnSubmission(
      recordId: "pub-1", version: 3, title: "T", state: "submitted", submittedAt: nil, note: nil,
      type: "publisher", basePath: "", stateLabel: "Submitted")
    #expect(!open.hasOutcome)
  }
}
