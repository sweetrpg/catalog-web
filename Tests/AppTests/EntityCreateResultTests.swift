import Foundation
import NIOConcurrencyHelpers
import Testing
import VaporTesting

@testable import App

@Suite("Standalone entity create")
struct EntityCreateResultTests {
  @Test(
    "responses classify as live, waiting, or a named failure",
    arguments: [
      (HTTPStatus.created, #"{"data":{"id":"p1"}}"#, EntityCreateOutcome.published(id: "p1")),
      (.accepted, #"{"id":"p2","version":1,"state":"submitted"}"#, .submitted(id: "p2")),
      (.accepted, "{}", .failed(.outcomeUnknown)),
      (.created, "{}", .failed(.outcomeUnknown)),
      (.badRequest, #"{"error":"submission_cap_reached"}"#, .failed(.capReached)),
      (.unauthorized, "{}", .failed(.signInRequired)),
      (.badRequest, "{}", .failed(.invalidRequest)),
      (.forbidden, "{}", .failed(.forbidden)),
      (.tooManyRequests, "{}", .failed(.tooManyRequests)),
      (.gatewayTimeout, "", .failed(.outcomeUnknown)),
      (.internalServerError, "", .failed(.outcomeUnknown)),
      (.badGateway, "", .failed(.unavailable)),
    ])
  func classifies(status: HTTPStatus, body: String, expected: EntityCreateOutcome) {
    #expect(EntityCreateOutcome.classify(status: status, body: Data(body.utf8)) == expected)
  }

  @Test("every failure has a message in the English table")
  func messagesExist() {
    I18n.ensureLoaded()
    let table = I18n.tables["en"] ?? [:]
    for failure in EntityCreateFailure.allCases {
      #expect(table[failure.messageKey] != nil)
    }
  }

  private func withFake<T>(
    status: HTTPStatus, body: String, bodies: NIOLockedValueBox<[String]> = .init([]),
    _ run: (Application) async throws -> T
  ) async throws -> T {
    let fake = try await Application.make(Environment(name: "testing", arguments: ["vapor"]))
    fake.http.server.configuration.hostname = "127.0.0.1"
    fake.http.server.configuration.port = 0
    fake.post("publishers") { req -> Response in
      bodies.withLockedValue { $0.append(req.body.string ?? "") }
      return Response(
        status: status, headers: ["content-type": "application/json"], body: .init(string: body))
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
        app.entityCreateTimeout = .seconds(30)
        app.views.use(.leaf)
        app.post("publishers", "new") { req async throws -> Response in
          try await submitCreate(
            req: req, path: "/publishers", fields: publisherFields,
            resolveUser: { _ in
              SessionUser(
                sub: "u1", name: "S", email: nil, roles: ["submitter"], accessToken: "tok",
                expiry: Date().addingTimeInterval(3600))
            })
        }
        return try await run(app)
      }
      try await fake.asyncShutdown()
      return result
    } catch {
      try? await fake.asyncShutdown()
      throw error
    }
  }

  private func post(_ app: Application, _ check: (TestingHTTPResponse) -> Void) async throws {
    try await app.testing().test(
      .POST, "publishers/new",
      beforeRequest: {
        try $0.content.encode(["name": "Acme", "address": "1 Main"], as: .urlEncodedForm)
      },
      afterResponse: check)
  }

  @Test("a 401 sends the user to log in")
  func signInRequired() async throws {
    try await withFake(status: .unauthorized, body: "{}") { app in
      try await post(app) {
        #expect($0.status == .seeOther)
        #expect($0.headers.first(name: .location)?.contains("/auth/login") == true)
      }
    }
  }

  @Test("a live create goes to the new record's page")
  func published() async throws {
    try await withFake(status: .created, body: #"{"data":{"id":"p1"}}"#) { app in
      try await post(app) {
        #expect($0.status == .seeOther)
        #expect($0.headers.first(name: .location) == "/publishers/p1")
      }
    }
  }

  @Test("a submitter's 202 goes to My submissions, not to a page that does not exist yet")
  func submitted() async throws {
    try await withFake(status: .accepted, body: #"{"id":"p2","version":1,"state":"submitted"}"#) {
      app in
      try await post(app) {
        #expect($0.status == .seeOther)
        #expect($0.headers.first(name: .location) == "/my-submissions?type=publisher")
      }
    }
  }

  @Test(
    "a refusal shows the form again as 422 with the entries kept",
    arguments: [
      (HTTPStatus.badRequest, #"{"error":"submission_cap_reached"}"#, "too many submissions"),
      (.badRequest, "{}", "not accepted"),
      (.badGateway, "", "not available right now"),
      (.internalServerError, "", "My submissions or the catalog"),
    ])
  func refused(status: HTTPStatus, body: String, message: String) async throws {
    try await withFake(status: status, body: body) { app in
      try await post(app) {
        #expect($0.status == .unprocessableEntity)
        #expect($0.body.string.contains(message))
        #expect($0.body.string.contains(#"name="address" value="1 Main""#))
        #expect($0.body.string.contains("role=\"alert\""))
      }
    }
  }
}
