import Foundation
import NIOConcurrencyHelpers
import Testing
import VaporTesting

@testable import App

@Suite("Own pending options")
struct OwnPendingOptionsTests {
  /// A stand-in catalog-api on a free port. The port is read back after binding, so concurrent
  /// suites never collide, and the server is shut down before this returns or throws.
  private func withFakeQueue<T>(
    status: HTTPStatus, body: String, hold: NIOLockedValueBox<Bool>? = nil,
    _ run: (Application, NIOLockedValueBox<String>) async throws -> T
  ) async throws -> T {
    let seen = NIOLockedValueBox("")
    let fake = try await Application.make(Environment(name: "testing", arguments: ["vapor"]))
    fake.http.server.configuration.hostname = "127.0.0.1"
    fake.http.server.configuration.port = 0
    fake.get("review-queue", "pending") { req -> Response in
      seen.withLockedValue { $0 = req.url.query ?? "" }
      // Held until the test releases it, so the reply is never ready inside the timeout.
      while hold?.withLockedValue({ $0 }) == true { try await Task.sleep(for: .milliseconds(20)) }
      return Response(
        status: status, headers: ["content-type": "application/json"], body: .init(string: body))
    }
    try await fake.startup()
    guard let port = fake.http.server.shared.localAddress?.port else {
      try await fake.asyncShutdown()
      throw Abort(.internalServerError, reason: "fake catalog-api has no port")
    }
    do {
      let result = try await withBackend(port: port) { try await run($0, seen) }
      try await fake.asyncShutdown()
      return result
    } catch {
      try? await fake.asyncShutdown()
      throw error
    }
  }

  private func withBackend<T>(port: Int, _ run: (Application) async throws -> T) async throws -> T {
    try await withApp { app in
      app.backendConfig = BackendConfig(
        catalogAPIURL: "http://127.0.0.1:\(port)", gameSystemsAPIURL: "unused",
        profilesAPIURL: "unused", gameRoomAPIURL: "unused", adminAPIURL: nil,
        volumeTagsLimit: 20)
      app.ownPendingTimeout = .seconds(30)
      return try await run(app)
    }
  }

  private static let page =
    #"{"items":[{"record":{"recordId":"p7","version":1,"name":"Mine Press"}},{"record":{"recordId":"p1","version":1,"name":"Dupe"}}],"total":2}"#

  private func options(_ app: Application, published: [(id: String, name: String)]) async throws
    -> [String]
  {
    app.get("test-options") { req async throws -> [String] in
      await NewVolumePickers.withOwnPending(type: "publisher", req: req, token: "t") {
        published
      }.map { "\($0.id)=\($0.name)" }
    }
    var out: [String] = []
    try await app.testing().test(.GET, "test-options") { res in
      out = try res.content.decode([String].self)
    }
    return out
  }

  @Test("own pending records are appended, marked pending, and asked for with owner=me")
  func appendsMarkedPending() async throws {
    try await withFakeQueue(status: .ok, body: Self.page) { app, seen in
      let result = try await options(app, published: [("p1", "Dupe"), ("p2", "Other")])
      #expect(result == ["p1=Dupe", "p2=Other", "p7=Mine Press (pending)"])
      let query = seen.withLockedValue { $0 }
      #expect(query.contains("owner=me"))
      #expect(query.contains("type=publisher"))
      #expect(query.contains("limit=\(ownPendingLimit)"))
    }
  }

  @Test("a catalog-api error status leaves the published options alone")
  func failsOpenOnStatus() async throws {
    try await withFakeQueue(status: .internalServerError, body: "{}") { app, _ in
      let result = try await options(app, published: [("p2", "Other")])
      #expect(result == ["p2=Other"])
    }
  }

  @Test("a reply that never comes within the timeout leaves the published options alone")
  func failsOpenOnTimeout() async throws {
    let hold = NIOLockedValueBox(true)
    try await withFakeQueue(status: .ok, body: Self.page, hold: hold) { app, _ in
      app.ownPendingTimeout = .milliseconds(100)
      let result = try await options(app, published: [("p2", "Other")])
      hold.withLockedValue { $0 = false }
      #expect(result == ["p2=Other"])
    }
  }

  @Test("an undecodable reply leaves the published options alone")
  func failsOpenOnDecodeError() async throws {
    try await withFakeQueue(status: .ok, body: "not json") { app, _ in
      let result = try await options(app, published: [("p2", "Other")])
      #expect(result == ["p2=Other"])
    }
  }

  @Test("a refused connection leaves the published options alone")
  func failsOpenOnConnectionRefused() async throws {
    // Bind to learn a free port, then close it so nothing listens there.
    let probe = try await Application.make(Environment(name: "testing", arguments: ["vapor"]))
    probe.http.server.configuration.hostname = "127.0.0.1"
    probe.http.server.configuration.port = 0
    try await probe.startup()
    let port = probe.http.server.shared.localAddress?.port ?? 1
    try await probe.asyncShutdown()
    try await withBackend(port: port) { app in
      let result = try await options(app, published: [("p2", "Other")])
      #expect(result == ["p2=Other"])
    }
  }

  @Test("a name with markup is escaped in the chips and cannot close the options script")
  func namesAreEscaped() async throws {
    let hostile = "</script><img src=x onerror=alert(1)><!--<script>"
    let volume = VolumeViewModel(
      id: "1", title: "Rusthaven", description: "", notes: "",
      tags: [], systemNames: [], publisherNames: [], studioNames: [], licenseNames: [])
    var session = testEditSession(for: volume)
    session.fields["licenseIds"] = .stringArray(["l1"])
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-edit") { [session] req async throws -> View in
        try await req.view.render(
          "volumes/edit",
          EditContext(
            volume: try LeafVolumeEditForm(
              volume: volume, session: session, userSub: "u", req: req,
              licenseOptions: [("l1", hostile)]),
            canUploadCover: false, submitError: nil, user: nil, meta: await PageMeta.make(req)))
      }
      try await app.testing().test(.GET, "test-edit") { res in
        #expect(res.status == .ok)
        #expect(res.body.string.contains("&lt;img src=x onerror"))
        #expect(!res.body.string.contains("<!--"))
        #expect(res.body.string.contains(#"\u003c!--\u003cscript\u003e"#))
      }
    }
  }
}
