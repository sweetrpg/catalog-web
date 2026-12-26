import Foundation
import Testing
import VaporTesting

@testable import App

@Suite("Entry users")
struct EntryUsersTests {
  /// A stand-in catalog-api on a free port; `body` answers every pending-queue request.
  private func lookup(
    status: HTTPStatus = .ok, body: String, references: [PendingReference]
  ) async throws -> [String: EntryUsers] {
    let fake = try await Application.make(Environment(name: "testing", arguments: ["vapor"]))
    fake.http.server.configuration.hostname = "127.0.0.1"
    fake.http.server.configuration.port = 0
    fake.get("review-queue", "pending") { _ -> Response in
      Response(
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
        var found: [String: EntryUsers] = [:]
        app.get("test-users") { req async throws -> String in
          found = await entryUsers(references, excluding: "vol-1", req: req, token: "t")
          return "ok"
        }
        try await app.testing().test(.GET, "test-users") { _ in }
        return found
      }
      try await fake.asyncShutdown()
      return result
    } catch {
      try? await fake.asyncShutdown()
      throw error
    }
  }

  private static let ref = PendingReference(type: "publisher", id: "pub-1", state: "submitted")
  private static let key = entryFieldKey(ref)

  @Test("the other volumes using an entry are listed, this one is not, and the overflow is counted")
  func listsOthers() async throws {
    let body = """
      {"items":[{"record":{"recordId":"pub-1","version":1,"name":"Acme"},
      "usedBy":[{"id":"vol-1","version":1,"title":"This"},{"id":"vol-2","version":3,"title":"Other"}],
      "usedByTotal":25}],"total":1}
      """
    let result = try await lookup(body: body, references: [Self.ref])
    let users = try #require(result[Self.key])
    #expect(users.uses.map(\.title) == ["Other"])
    #expect(users.uses.first?.url == "/volumes/vol-2/versions/3")
    #expect(users.more == 23)
  }

  @Test("an entry that is not in the queue has no other users")
  func notInQueue() async throws {
    let result = try await lookup(body: #"{"items":[],"total":0}"#, references: [Self.ref])
    #expect(result[Self.key]?.uses.isEmpty == true)
  }

  @Test("a catalog-api failure leaves the entry's list empty instead of failing the page")
  func failsOpen() async throws {
    let result = try await lookup(status: .internalServerError, body: "{}", references: [Self.ref])
    #expect(result[Self.key]?.uses.isEmpty == true)
    #expect(result[Self.key]?.more == 0)
  }
}
