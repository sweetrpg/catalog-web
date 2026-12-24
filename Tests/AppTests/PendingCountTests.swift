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

  // MARK: the real totals path

  /// A fake catalog-api for `fetchReviewQueueTotals`: `pending-count` answers with `count`, each
  /// one-row pending list answers with its type's total from `lists`, and every other route
  /// (the unfinished lists) is absent, which the totals read as no unfinished count. `hits`
  /// records each path.
  private func withTotalsFake(
    count: (HTTPStatus, String), lists: [String: Int] = [:],
    _ test: (Application, NIOLockedValueBox<[String]>) async throws -> Void
  ) async throws {
    let hits = NIOLockedValueBox<[String]>([])
    let fake = try await Application.make(Environment(name: "testing", arguments: ["vapor"]))
    fake.http.server.configuration.hostname = "127.0.0.1"
    fake.http.server.configuration.port = 0
    fake.get("review-queue", "pending-count") { _ async -> Response in
      hits.withLockedValue { $0.append("pending-count") }
      return Response(
        status: count.0, headers: ["content-type": "application/json"],
        body: .init(string: count.1))
    }
    fake.get("review-queue", "pending") { req async -> Response in
      let type = req.query[String.self, at: "type"] ?? ""
      hits.withLockedValue { $0.append("pending:\(type)") }
      return Response(
        status: .ok, headers: ["content-type": "application/json"],
        body: .init(string: #"{"items":[],"total":\#(lists[type] ?? 0)}"#))
    }
    fake.get("**") { _ async -> Response in Response(status: .notFound) }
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
        try await test(app, hits)
      }
    } catch {
      try? await fake.asyncShutdown()
      throw error
    }
    try await fake.asyncShutdown()
  }

  /// The totals as "type=n,..." (or "nil"), and whether the reviewer's failure marker is set.
  private func totals(_ app: Application) async throws -> (String, Bool) {
    var out = ""
    // The in-flight lookups are shared per reviewer across the whole process, so tests running
    // side by side each use their own.
    let reviewer = UUID().uuidString
    app.get("totals") { req async -> String in
      let found = await req.catalogAPI.fetchReviewQueueTotals(
        reviewer: reviewer, token: "tok-1", limit: .seconds(10))
      let failed: Bool? = await req.cacheService.get(
        "catalog:review-queue-totals-failed:\(reviewer)")
      let pairs = found?.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
      return "\(pairs?.joined(separator: ",") ?? "nil")|\(failed != nil)"
    }
    try await app.testing().test(.GET, "totals") { out = $0.body.string }
    let parts = out.split(separator: "|", omittingEmptySubsequences: false)
    return (String(parts[0]), parts[1] == "true")
  }

  private let counted = "license=4,person=2,publisher=1,studio=0,volume=3"

  @Test("with pending-count, the totals add edits and no per-type list is read")
  func totalsUseOneCall() async throws {
    let body = #"{"volume":1,"publisher":1,"studio":0,"person":2,"license":4,"edits":{"volume":2}}"#
    try await withTotalsFake(count: (.ok, body)) { app, hits in
      let (text, failed) = try await totals(app)
      #expect(text == counted && !failed)
      #expect(!hits.withLockedValue { $0 }.contains { $0.hasPrefix("pending:") })
    }
  }

  @Test("a catalog-api without pending-count falls back to each type's list total, edits zero")
  func fallbackCountsEachType() async throws {
    let lists = ["volume": 3, "publisher": 1, "studio": 0, "person": 2, "license": 4]
    try await withTotalsFake(count: (.notFound, "{}"), lists: lists) { app, hits in
      let (text, failed) = try await totals(app)
      #expect(text == counted && !failed)
      let paths = hits.withLockedValue { $0 }
      #expect(Set(paths.filter { $0.hasPrefix("pending:") }).count == 5)
    }
  }

  @Test("a failing pending-count hides the badge and does not fall back")
  func serverErrorHidesBadge() async throws {
    try await withTotalsFake(count: (.internalServerError, "{}")) { app, hits in
      let (text, failed) = try await totals(app)
      #expect(text == "nil" && failed)
      #expect(hits.withLockedValue { $0 } == ["pending-count"])
    }
  }

  @Test("a rejected token hides the badge and does not fall back")
  func unauthorizedDoesNotFallBack() async throws {
    try await withTotalsFake(count: (.unauthorized, "{}")) { app, hits in
      let (text, failed) = try await totals(app)
      #expect(text == "nil" && failed)
      #expect(hits.withLockedValue { $0 } == ["pending-count"])
    }
  }

  @Test("an anonymous visitor's page makes no review-queue call")
  func anonymousMakesNoCall() async throws {
    try await withTotalsFake(count: (.ok, "{}")) { app, hits in
      var pending = -1
      app.get("page") { req async -> String in
        pending = await PageMeta.make(req).reviewPending
        return "ok"
      }
      try await app.testing().test(.GET, "page") { _ in }
      #expect(pending == 0)
      #expect(hits.withLockedValue { $0.isEmpty })
    }
  }

  @Test("only editors and admins count as reviewers, so submitters never reach the call")
  func submittersAreNotReviewers() {
    #expect(!canReview(["submitter"]) && !canReview(["viewer"]) && !canReview([]))
    #expect(canReview(["editor"]) && canReview(["admin"]))
  }
}
