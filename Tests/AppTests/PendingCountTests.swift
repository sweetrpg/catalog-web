import Foundation
import NIOConcurrencyHelpers
import Testing
import Vapor
import VaporTesting

@testable import App

@Suite("Review queue pending count")
struct PendingCountTests {
  private static func decode(_ json: String) throws -> [String: Int] {
    try JSONDecoder().decode(PendingCountResponse.self, from: Data(json.utf8)).totals
  }

  @Test("new and edited records of a type are added together")
  func addsEdits() throws {
    let totals = try Self.decode(
      #"{"volume":3,"publisher":1,"studio":0,"person":2,"license":4,"#
        + #""edits":{"volume":2,"publisher":5,"studio":1,"person":0,"license":0}}"#)
    #expect(totals == ["volume": 5, "publisher": 6, "studio": 1, "person": 2, "license": 4])
  }

  @Test("a catalog-api without edits, or with a null or partial one, counts the missing as zero")
  func missingEditsAreZero() throws {
    let base = #""volume":3,"publisher":1,"studio":0,"person":2,"license":4"#
    let expected = ["volume": 3, "publisher": 1, "studio": 0, "person": 2, "license": 4]
    #expect(try Self.decode("{\(base)}") == expected)
    #expect(try Self.decode("{\(base),\"edits\":null}") == expected)
    #expect(try Self.decode("{\(base),\"edits\":{}}") == expected)
    let partial = try Self.decode("{\(base),\"edits\":{\"person\":7}}")
    #expect(partial["person"] == 9 && partial["volume"] == 3)
  }

  @Test("an empty body reads as zero everywhere")
  func emptyBody() throws {
    let totals = try Self.decode("{}")
    #expect(totals.count == 5 && totals.values.allSatisfy { $0 == 0 })
  }

  private func withFake(
    status: HTTPStatus, body: String,
    _ test: (Application, NIOLockedValueBox<[String]>) async throws -> Void
  ) async throws {
    let seen = NIOLockedValueBox<[String]>([])
    let fake = try await Application.make(Environment(name: "testing", arguments: ["vapor"]))
    fake.http.server.configuration.hostname = "127.0.0.1"
    fake.http.server.configuration.port = 0
    fake.get("review-queue", "pending-count") { req async -> Response in
      seen.withLockedValue { $0.append(req.headers.bearerAuthorization?.token ?? "") }
      return Response(
        status: status, headers: ["content-type": "application/json"], body: .init(string: body))
    }
    do { try await fake.startup() } catch {
      try? await fake.asyncShutdown()
      throw error
    }
    let port = try #require(fake.http.server.shared.localAddress?.port)
    do {
      try await withApp { app in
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

  /// Runs the client call on a real request and reports "nil", the totals, or "error".
  private func fetch(_ app: Application) async throws -> String {
    var out = ""
    app.get("t") { req async -> String in
      do {
        guard let totals = try await req.catalogAPI.fetchPendingCountTotals(token: "tok-1") else {
          return "nil"
        }
        return totals.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(
          separator: ",")
      } catch {
        return "error"
      }
    }
    try await app.testing().test(.GET, "t") { out = $0.body.string }
    return out
  }

  @Test("one call returns the totals and sends the caller's token")
  func fetchesTotals() async throws {
    let body = #"{"volume":1,"publisher":0,"studio":0,"person":0,"license":0,"edits":{"volume":2}}"#
    try await withFake(status: .ok, body: body) { app, seen in
      let result = try await fetch(app)
      #expect(result == "license=0,person=0,publisher=0,studio=0,volume=3")
      #expect(seen.withLockedValue { $0 } == ["tok-1"])
    }
  }

  @Test("a catalog-api without the route says so, so the caller can count each type")
  func missingRouteIsNil() async throws {
    try await withFake(status: .notFound, body: "{}") { app, _ in
      let result = try await fetch(app)
      #expect(result == "nil")
    }
  }

  @Test("any other failure is an error, not a fallback")
  func otherFailureThrows() async throws {
    for status in [HTTPStatus.internalServerError, .forbidden, .unauthorized] {
      try await withFake(status: status, body: "{}") { app, _ in
        let result = try await fetch(app)
        #expect(result == "error")
      }
    }
  }
}
