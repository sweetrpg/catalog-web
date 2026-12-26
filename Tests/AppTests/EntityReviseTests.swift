import Foundation
import NIOConcurrencyHelpers
import Testing
import VaporTesting

@testable import App

@Suite("Entity revise")
struct EntityReviseTests {
  private static let versions = """
    [{"id":"v2","recordId":"pub-1","version":2,"name":"Acme","address":"1 Main","notes":"",
    "state":"returned","submittedAt":"2026-12-01T00:00:00Z"}]
    """
  private static let outcome = #"{"state":"returned","comment":"Add the address","changes":[]}"#

  /// A stand-in catalog-api on a free port that records each resubmit body.
  private func withFake<T>(
    resubmit: HTTPStatus = .accepted, bodies: NIOLockedValueBox<[String]> = .init([]),
    _ run: (Application) async throws -> T
  ) async throws -> T {
    let fake = try await Application.make(Environment(name: "testing", arguments: ["vapor"]))
    fake.http.server.configuration.hostname = "127.0.0.1"
    fake.http.server.configuration.port = 0
    let json: HTTPHeaders = ["content-type": "application/json"]
    fake.get("publishers", "pub-1", "versions") { _ in
      Response(status: .ok, headers: json, body: .init(string: Self.versions))
    }
    fake.get("publishers", "pub-1", "versions", "2", "outcome") { _ in
      Response(status: .ok, headers: json, body: .init(string: Self.outcome))
    }
    fake.post("publishers", "pub-1", "versions", "2", "resubmit") { req -> Response in
      bodies.withLockedValue { $0.append(req.body.string ?? "") }
      return Response(status: resubmit, headers: json, body: .init(string: "{}"))
    }
    try await fake.startup()
    guard let port = fake.http.server.shared.localAddress?.port else {
      try await fake.asyncShutdown()
      throw Abort(.internalServerError, reason: "fake catalog-api has no port")
    }
    do {
      let result = try await withApp { app in
        app.backendConfig = BackendConfig(
          catalogAPIURL: "http://127.0.0.1:\(port)", gameSystemsAPIURL: "unused",
          profilesAPIURL: "unused", gameRoomAPIURL: "unused", adminAPIURL: nil,
          volumeTagsLimit: 20)
        app.views.use(.leaf)
        var controller = MySubmissionsController()
        controller.resolveUser = { _ in
          SessionUser(
            sub: "u1", name: "S", email: nil, roles: ["submitter"], accessToken: "tok",
            expiry: Date().addingTimeInterval(3600))
        }
        try app.register(collection: controller)
        return try await run(app)
      }
      try await fake.asyncShutdown()
      return result
    } catch {
      try? await fake.asyncShutdown()
      throw error
    }
  }

  private static let path = "my-submissions/publisher/pub-1/2/revise"

  @Test("the form shows the returned values and the reviewer's comment above it")
  func showsValuesAndFeedback() async throws {
    try await withFake { app in
      try await app.testing().test(.GET, Self.path) { res in
        let body = res.body.string
        #expect(res.status == .ok)
        #expect(body.contains(#"name="address" value="1 Main""#))
        let comment = try #require(body.range(of: "Add the address"))
        let form = try #require(body.range(of: #"<form class="form""#))
        #expect(comment.lowerBound < form.lowerBound)
      }
    }
  }

  @Test("only the changed fields are sent, and a resubmit goes back to My submissions")
  func sendsOnlyChanges() async throws {
    let bodies = NIOLockedValueBox<[String]>([])
    try await withFake(bodies: bodies) { app in
      try await app.testing().test(
        .POST, Self.path,
        beforeRequest: { req in
          try req.content.encode(
            ["name": "Acme", "address": "2 Side", "notes": ""], as: .urlEncodedForm)
        },
        afterResponse: { res in
          #expect(res.status == .seeOther)
          #expect(res.headers.first(name: .location) == "/my-submissions?type=publisher")
        })
    }
    let sent = bodies.withLockedValue { $0 }
    #expect(sent.count == 1)
    let decoded = try JSONDecoder().decode([String: String].self, from: Data(sent[0].utf8))
    #expect(decoded == ["address": "2 Side"])
  }

  @Test("a refused resubmit shows the form again as 422 with the submitter's values kept")
  func refusalKeepsValues() async throws {
    try await withFake(resubmit: .conflict) { app in
      try await app.testing().test(
        .POST, Self.path,
        beforeRequest: { req in
          try req.content.encode(["address": "2 Side"], as: .urlEncodedForm)
        },
        afterResponse: { res in
          #expect(res.status == .unprocessableEntity)
          #expect(res.body.string.contains(#"name="address" value="2 Side""#))
          #expect(res.body.string.contains("role=\"alert\""))
        })
    }
  }

  @Test("a volume or unknown type has no revise form")
  func unknownTypeIsNotFound() async throws {
    try await withFake { app in
      try await app.testing().test(.GET, "my-submissions/volume/vol-1/2/revise") {
        #expect($0.status == .notFound)
      }
    }
  }
}
