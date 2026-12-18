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
        try await Task.detached { try await Task.sleep(for: .milliseconds(800)) }.value
        return 1
      }
    }
    #expect(value == nil)
    #expect(took < 0.6)
  }

  @Test("the review totals give up within their limit when catalog-api cannot answer")
  func totalsGiveUpOnAnUnreachableBackend() async throws {
    try await withApp { app in
      app.get("probe-totals") { req async throws -> String in
        let start = Date()
        let totals = await req.catalogAPI.fetchReviewQueueTotals(
          reviewer: "r", token: "t", limit: .milliseconds(300))
        let took = Date().timeIntervalSince(start)
        return "\(totals == nil) \(took < 1.5)"
      }
      try await app.testing().test(.GET, "probe-totals") { res in
        #expect(res.body.string == "true true")
      }
    }
  }

  @Test("a finished operation does not leave the call waiting for its timer")
  func returnsPromptlyWhenWorkFinishes() async {
    var value: Int?
    let took = await elapsed { value = await withTimeout(.seconds(30)) { 7 } }
    #expect(value == 7)
    #expect(took < 1)
  }

  @Test("concurrent callers share one run, and the next call starts a new one")
  func singleFlightSharesOneRun() async {
    let flight = SingleFlight<Int>()
    let runs = NIOLockedValueBox(0)
    let work: @Sendable () async -> Int = {
      runs.withLockedValue { $0 += 1 }
      try? await Task.sleep(for: .milliseconds(100))
      return 5
    }
    async let first = flight.run(work)
    async let second = flight.run(work)
    async let third = flight.run(work)
    let results = await [first, second, third]
    #expect(results == [5, 5, 5])
    #expect(runs.withLockedValue { $0 } == 1)
    _ = await flight.run(work)
    #expect(runs.withLockedValue { $0 } == 2)
  }
}
