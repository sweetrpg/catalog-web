import Foundation
import NIOConcurrencyHelpers
import Testing
import VaporTesting

@testable import App

@Suite("Entity revise")
struct EntityReviseTests {
  private static let versions = """
    [{"id":"v2","recordId":"pub-1","version":2,"name":"Acme","address":"1 Main","notes":"",
    "state":"returned","submittedBy":"canon-1","submittedAt":"2026-12-01T00:00:00Z"}]
    """
  private static let outcome = #"{"state":"returned","comment":"Add the address","changes":[]}"#

  /// A stand-in catalog-api on a free port that records each resubmit body.
  private func withFake<T>(
    resubmit: HTTPStatus = .accepted, versionsStatus: HTTPStatus = .ok, sub: String = "u1",
    canonical: String = "canon-1",
    roles: [String] = ["submitter"], bodies: NIOLockedValueBox<[String]> = .init([]),
    _ run: (Application) async throws -> T
  ) async throws -> T {
    let fake = try await Application.make(Environment(name: "testing", arguments: ["vapor"]))
    fake.http.server.configuration.hostname = "127.0.0.1"
    fake.http.server.configuration.port = 0
    let json: HTTPHeaders = ["content-type": "application/json"]
    // The canonical ID differs from the session's Auth0 subject, so comparing the subject fails.
    fake.get("profile") { _ in
      Response(
        status: .ok, headers: json, body: .init(string: #"{"user_id":"\#(canonical)"}"#))
    }
    fake.get("publishers", "pub-1", "versions") { _ in
      Response(status: versionsStatus, headers: json, body: .init(string: Self.versions))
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
          volumeTagsLimit: 20,
          usersAPIURL: "http://127.0.0.1:\(port)")
        app.views.use(.leaf)
        app.entityReviseTimeout = .seconds(30)
        var controller = MySubmissionsController()
        controller.resolveUser = { _ in
          SessionUser(
            sub: sub, name: "S", email: nil, roles: roles, accessToken: "tok",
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

  @Test("an editor who is not the submitter gets 404 on both the form and the submit")
  func nonOwnerIsNotFound() async throws {
    let bodies = NIOLockedValueBox<[String]>([])
    try await withFake(sub: "someone-else", canonical: "canon-2", roles: ["editor"], bodies: bodies)
    { app in
      try await app.testing().test(.GET, Self.path) { #expect($0.status == .notFound) }
      try await app.testing().test(
        .POST, Self.path,
        beforeRequest: { try $0.content.encode(["address": "x"], as: .urlEncodedForm) },
        afterResponse: { #expect($0.status == .notFound) })
    }
    #expect(bodies.withLockedValue { $0 }.isEmpty)
  }

  @Test(
    "a refusal other than a conflict also shows the form as 422",
    arguments: [HTTPStatus.badRequest, .forbidden, .tooManyRequests, .internalServerError])
  func otherRefusals(status: HTTPStatus) async throws {
    try await withFake(resubmit: status) { app in
      try await app.testing().test(
        .POST, Self.path,
        beforeRequest: { try $0.content.encode(["address": "2 Side"], as: .urlEncodedForm) },
        afterResponse: {
          #expect($0.status == .unprocessableEntity)
          #expect($0.body.string.contains(#"name="address" value="2 Side""#))
        })
    }
  }

  @Test("a POST for a type with no revise form is 404 and sends nothing")
  func unknownTypePost() async throws {
    let bodies = NIOLockedValueBox<[String]>([])
    try await withFake(bodies: bodies) { app in
      try await app.testing().test(
        .POST, "my-submissions/volume/vol-1/2/revise",
        beforeRequest: { try $0.content.encode(["title": "x"], as: .urlEncodedForm) },
        afterResponse: { #expect($0.status == .notFound) })
    }
    #expect(bodies.withLockedValue { $0 }.isEmpty)
  }

  @Test("clearing a field is sent as an empty value, and catalog-api's refusal shows as 422")
  func clearingAField() async throws {
    let bodies = NIOLockedValueBox<[String]>([])
    try await withFake(resubmit: .badRequest, bodies: bodies) { app in
      try await app.testing().test(
        .POST, Self.path,
        beforeRequest: { try $0.content.encode(["name": ""], as: .urlEncodedForm) },
        afterResponse: { #expect($0.status == .unprocessableEntity) })
    }
    let sent = bodies.withLockedValue { $0 }
    #expect(sent.count == 1)
    let decoded = try JSONDecoder().decode([String: String].self, from: Data(sent[0].utf8))
    #expect(decoded == ["name": ""])
  }

  @Test("a body that cannot be read is 422 and resubmits nothing")
  func malformedBody() async throws {
    let bodies = NIOLockedValueBox<[String]>([])
    try await withFake(bodies: bodies) { app in
      try await app.testing().test(
        .POST, Self.path,
        beforeRequest: { req in
          req.headers.contentType = .json
          req.body = ByteBuffer(string: "{not json")
        },
        afterResponse: { #expect($0.status == .unprocessableEntity) })
    }
    #expect(bodies.withLockedValue { $0 }.isEmpty)
  }

  @Test("a version list that fails shows a message as 422 with no form")
  func loadFailure() async throws {
    try await withFake(versionsStatus: .internalServerError) { app in
      try await app.testing().test(.GET, Self.path) { res in
        #expect(res.status == .unprocessableEntity)
        #expect(res.body.string.contains("role=\"alert\""))
        #expect(!res.body.string.contains(#"<form class="form""#))
      }
    }
  }

  @Test("a select whose stored value is not an option keeps that value selected")
  func storedSelectValueIsKept() {
    func field(_ value: String) -> LeafEntityFieldInput {
      LeafEntityFieldInput(
        key: "status", label: "Status", value: value, isTextarea: false, isSelect: true,
        selectOptions: ["Draft", "Accepted"].map {
          LeafSelectOption(value: $0, isSelected: $0 == value)
        })
    }
    let kept = keepingStoredChoices([field("Archived"), field("Draft")])
    #expect(kept[0].selectOptions.first?.value == "Archived")
    #expect(kept[0].selectOptions.first?.isSelected == true)
    #expect(kept[1].selectOptions.map(\.value) == ["Draft", "Accepted"])
  }
}
