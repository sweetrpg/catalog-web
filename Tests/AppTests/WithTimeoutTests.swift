import Foundation
import NIOConcurrencyHelpers
import Testing
import VaporTesting

@testable import App

@Suite("Badge timeout")
struct WithTimeoutTests {
  private struct Boom: Error {}

  private func elapsed(_ body: () async -> Void) async -> Double {
    let start = Date()
    await body()
    return Date().timeIntervalSince(start)
  }

  @Test("a fast operation returns its value")
  func fastOperation() async {
    let value = await withTimeout(.seconds(2)) { 7 }
    #expect(value == 7)
  }

  @Test("a throwing operation returns nil")
  func throwingOperation() async {
    let value: Int? = await withTimeout(.seconds(2)) { throw Boom() }
    #expect(value == nil)
  }

  @Test("a slow operation returns nil at the limit, not when it finishes")
  func slowOperation() async {
    var value: Int? = 1
    let took = await elapsed {
      value = await withTimeout(.milliseconds(100)) {
        try await Task.sleep(for: .seconds(5))
        return 1
      }
    }
    #expect(value == nil)
    #expect(took < 1.5)
  }

  @Test("an operation that ignores cancellation still releases the caller at the limit")
  func uncancellableOperation() async {
    var value: Int? = 1
    let took = await elapsed {
      value = await withTimeout(.milliseconds(50)) {
        // Awaiting a detached task's value does not stop the wait when this one is cancelled.
        try await Task.detached { try await Task.sleep(for: .seconds(3)) }.value
        return 1
      }
    }
    #expect(value == nil)
    // Released near the limit, far short of the 3 s the work takes; the slack covers a loaded
    // runner, and the lower bound shows it waited for the limit rather than returning at once.
    #expect(took >= 0.04)
    #expect(took < 1.5)
  }

  @Test("the review totals give up at their limit while catalog-api holds every reply")
  func totalsGiveUpOnAnUnreachableBackend() async throws {
    let hold = NIOLockedValueBox(true)
    defer { hold.withLockedValue { $0 = false } }
    let fake = try await Application.make(Environment(name: "testing", arguments: ["vapor"]))
    fake.http.server.configuration.hostname = "127.0.0.1"
    fake.http.server.configuration.port = 0
    fake.get(.catchall) { _ -> Response in
      // Bounded so a regression ends the test instead of hanging it.
      for _ in 0..<500 where hold.withLockedValue({ $0 }) {
        try await Task.sleep(for: .milliseconds(20))
      }
      return Response(status: .ok, body: .init(string: "{}"))
    }
    try await fake.startup()
    guard let port = fake.http.server.shared.localAddress?.port else {
      try await fake.asyncShutdown()
      throw Abort(.internalServerError, reason: "fake catalog-api has no port")
    }
    do {
      try await withApp { app in
        app.backendConfig = BackendConfig(
          catalogAPIURL: "http://127.0.0.1:\(port)", gameSystemsAPIURL: "unused",
          profilesAPIURL: "unused", gameRoomAPIURL: "unused", adminAPIURL: nil,
          volumeTagsLimit: 20)
        app.get("probe-totals") { req async throws -> String in
          let totals = await req.catalogAPI.fetchReviewQueueTotals(
            reviewer: "r", token: "t", limit: .milliseconds(300))
          return "\(totals == nil)"
        }
        try await app.testing().test(.GET, "probe-totals") { res in
          #expect(res.body.string == "true")
        }
        hold.withLockedValue { $0 = false }
      }
      try await fake.asyncShutdown()
    } catch {
      try? await fake.asyncShutdown()
      throw error
    }
  }

  @Test("concurrent callers with one key share a run; another key and a later call run again")
  func singleFlightSharesOneRun() async {
    let flight = SingleFlight<Int>()
    let runs = NIOLockedValueBox(0)
    let work: @Sendable () async -> Int = {
      runs.withLockedValue { $0 += 1 }
      try? await Task.sleep(for: .milliseconds(100))
      return 5
    }
    async let first = flight.run(key: "a", work)
    async let second = flight.run(key: "a", work)
    async let third = flight.run(key: "a", work)
    let results = await [first, second, third]
    #expect(results == [5, 5, 5])
    #expect(runs.withLockedValue { $0 } == 1)
    _ = await flight.run(key: "a", work)
    #expect(runs.withLockedValue { $0 } == 2)
    async let sameKey = flight.run(key: "a", work)
    async let otherKey = flight.run(key: "b", work)
    _ = await [sameKey, otherKey]
    #expect(runs.withLockedValue { $0 } == 4)
  }
}
