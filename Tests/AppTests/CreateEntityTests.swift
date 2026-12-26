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
