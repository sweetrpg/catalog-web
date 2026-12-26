import Foundation
import Testing
import VaporTesting

@testable import App

@Suite("Create entity")
struct CreateEntityTests {
  // Same stand-in-server approach as ContributionCountTests; ports are suite-distinct.
  private func withFakePublishers<T>(
    port: Int, status: HTTPStatus, body: String, _ run: (Application) async throws -> T
  ) async throws -> T {
    let fake = try await Application.make(Environment(name: "testing", arguments: ["vapor"]))
    fake.http.server.configuration.hostname = "127.0.0.1"
    fake.http.server.configuration.port = port
    fake.post("publishers") { _ -> Response in
      Response(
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
      return try await run(app)
    }
  }

  private func create(
    _ app: Application, acceptPending: Bool
  ) async throws -> (status: HTTPStatus, body: String) {
    app.post("test-create") { req async throws -> Response in
      do {
        let id = try await req.catalogAPI.createEntity(
          path: "/publishers", token: "t", fields: ["name": "Acme"], acceptPending: acceptPending)
        return Response(status: .ok, body: .init(string: id))
      } catch let error as Abort {
        return Response(status: error.status, body: .init(string: "abort"))
      } catch {
        return Response(status: .internalServerError, body: .init(string: "other"))
      }
    }
    var result: (HTTPStatus, String) = (.internalServerError, "")
    try await app.testing().test(.POST, "test-create") { res in
      result = (res.status, res.body.string)
    }
    return result
  }

  @Test("a 202 with acceptPending returns the pending record's id")
  func acceptedWithFlagReturnsID() async throws {
    try await withFakePublishers(port: 18_851, status: .accepted, body: #"{"id":"p9","version":1}"#)
    { app in
      let result = try await create(app, acceptPending: true)
      #expect(result.status == .ok)
      #expect(result.body == "p9")
    }
  }

  @Test("a 202 without acceptPending is still a failure")
  func acceptedWithoutFlagFails() async throws {
    try await withFakePublishers(port: 18_852, status: .accepted, body: #"{"id":"p9"}"#) { app in
      let result = try await create(app, acceptPending: false)
      #expect(result.status == .accepted)
      #expect(result.body == "abort")
    }
  }

  private final class Posted: @unchecked Sendable {
    private let lock = NSLock()
    private var bodies: [String] = []
    func add(_ body: String) { lock.withLock { bodies.append(body) } }
    var all: [String] { lock.withLock { bodies } }
  }

  /// Posts a popup payload to the inline-create route as an editor, against a fake /licenses.
  private func postInlineLicense(
    fields: String, _ check: (TestingHTTPResponse, [String]) -> Void
  ) async throws {
    let posted = Posted()
    let fake = try await Application.make(Environment(name: "testing", arguments: ["vapor"]))
    fake.http.server.configuration.hostname = "127.0.0.1"
    fake.http.server.configuration.port = 0
    fake.post("licenses") { req -> Response in
      posted.add(req.body.string ?? "")
      return Response(
        status: .created, headers: ["content-type": "application/json"],
        body: .init(string: #"{"data":{"id":"l1","type":"licenses","attributes":{"title":"x"}}}"#))
    }
    do {
      try await fake.startup()
    } catch {
      try? await fake.asyncShutdown()
      throw error
    }
    let port = fake.http.server.shared.localAddress?.port ?? 0
    do {
      try await withApp { app in
        app.backendConfig = BackendConfig(
          catalogAPIURL: "http://127.0.0.1:\(port)", gameSystemsAPIURL: "unused",
          profilesAPIURL: "unused", gameRoomAPIURL: "unused", adminAPIURL: nil,
          volumeTagsLimit: 20)
        var controller = VolumesController()
        controller.resolveUser = { _ in
          SessionUser(
            sub: "abc", name: "E", email: nil, roles: ["editor"], accessToken: "tok",
            expiry: Date().addingTimeInterval(3600))
        }
        try app.register(collection: controller)
        try await app.testing().test(
          .POST, "volumes/1/create-entity",
          beforeRequest: { req in
            req.headers.contentType = .json
            req.body = ByteBuffer(string: #"{"entityType":"license","fields":\#(fields)}"#)
          },
          afterResponse: { res in check(res, posted.all) })
      }
    } catch {
      try? await fake.asyncShutdown()
      throw error
    }
    try await fake.asyncShutdown()
  }

  @Test("a license popup's name is sent to catalog-api as the license title")
  func inlineLicenseMapsNameToTitle() async throws {
    try await postInlineLicense(fields: #"{"name":"Open Game License"}"#) { res, posted in
      #expect(res.status == .created)
      #expect(posted.count == 1)
      #expect(posted.first?.contains(#""title":"Open Game License""#) == true)
      #expect(posted.first?.contains(#""name""#) == false)
    }
  }

  @Test("a license popup with an empty name is a 400 and never reaches catalog-api")
  func inlineLicenseRequiresName() async throws {
    try await postInlineLicense(fields: #"{"name":""}"#) { res, posted in
      #expect(res.status == .badRequest)
      #expect(posted.isEmpty)
    }
  }

  @Test("a 202 body without an id fails to decode instead of returning an empty id")
  func acceptedWithBadBodyFails() async throws {
    try await withFakePublishers(port: 18_853, status: .accepted, body: #"{"state":"submitted"}"#) {
      app in
      let result = try await create(app, acceptPending: true)
      #expect(result.status == .internalServerError)
      #expect(result.body == "other")
    }
  }
}
