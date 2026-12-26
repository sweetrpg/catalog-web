import Foundation
import Testing
import VaporTesting

@testable import App

@Suite("Own pending options")
struct OwnPendingOptionsTests {
  // Stand-in catalog-api, as in CreateEntityTests; ports are suite-distinct.
  private func withFakeQueue<T>(
    port: Int, status: HTTPStatus, body: String, _ run: (Application, Locked) async throws -> T
  ) async throws -> T {
    let seen = Locked()
    let fake = try await Application.make(Environment(name: "testing", arguments: ["vapor"]))
    fake.http.server.configuration.hostname = "127.0.0.1"
    fake.http.server.configuration.port = port
    fake.get("review-queue", "pending") { req -> Response in
      seen.set(req.url.query ?? "")
      return Response(
        status: status, headers: ["content-type": "application/json"], body: .init(string: body))
    }
    do {
      try await fake.startup()
    } catch {
      try? await fake.asyncShutdown()
      throw error
    }
    defer { Task { try? await fake.asyncShutdown() } }
    return try await withApp { app in
      app.backendConfig = BackendConfig(
        catalogAPIURL: "http://127.0.0.1:\(port)", gameSystemsAPIURL: "unused",
        profilesAPIURL: "unused", gameRoomAPIURL: "unused", adminAPIURL: nil,
        volumeTagsLimit: 20)
      return try await run(app, seen)
    }
  }

  final class Locked: @unchecked Sendable {
    private let lock = NSLock()
    private var value = ""
    func set(_ new: String) {
      lock.lock()
      value = new
      lock.unlock()
    }
    func get() -> String {
      lock.lock()
      defer { lock.unlock() }
      return value
    }
  }

  private static let page =
    #"{"items":[{"record":{"recordId":"p7","version":1,"name":"Mine Press"}},{"record":{"recordId":"p1","version":1,"name":"Dupe"}}],"total":2}"#

  private func options(_ app: Application, published: [(id: String, name: String)]) async throws
    -> [String]
  {
    app.get("test-options") { req async throws -> [String] in
      await NewVolumePickers.withOwnPending(
        published, type: "publisher", req: req, token: "t"
      ).map { "\($0.id)=\($0.name)" }
    }
    var out: [String] = []
    try await app.testing().test(.GET, "test-options") { res in
      out = try res.content.decode([String].self)
    }
    return out
  }

  @Test("own pending records are appended, marked pending, and asked for with owner=me")
  func appendsMarkedPending() async throws {
    try await withFakeQueue(port: 18_861, status: .ok, body: Self.page) { app, seen in
      let result = try await options(app, published: [("p1", "Dupe"), ("p2", "Other")])
      #expect(result == ["p1=Dupe", "p2=Other", "p7=Mine Press (pending)"])
      #expect(seen.get().contains("owner=me"))
      #expect(seen.get().contains("type=publisher"))
    }
  }

  @Test("a catalog-api failure leaves the published options alone")
  func failsOpen() async throws {
    try await withFakeQueue(port: 18_862, status: .internalServerError, body: "{}") { app, _ in
      let result = try await options(app, published: [("p2", "Other")])
      #expect(result == ["p2=Other"])
    }
  }
}
