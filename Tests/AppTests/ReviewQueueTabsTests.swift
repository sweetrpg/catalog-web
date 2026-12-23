import Foundation
import NIOConcurrencyHelpers
import Testing
import VaporTesting

@testable import App

@Suite("Review queue tabs and header badge")
struct ReviewQueueTabsTests {
  private let table = [
    "review_queue.type_volume": "Volumes", "review_queue.type_unfinished": "Unfinished",
  ]

  @Test("unfinished reviews are a peer tab after the record types, with its count")
  func unfinishedIsATab() {
    let tabs = reviewQueueTabs(
      basePath: "/catalog", table: table, counts: ["volume": 4], unfinished: 2, active: "volume")
    #expect(tabs.map(\.type) == reviewQueueTypes + ["unfinished"])
    let last = tabs[tabs.count - 1]
    #expect(last.label == "Unfinished" && last.count == 2 && last.hasCount)
    #expect(last.url == "/catalog/review-queue/unfinished" && !last.isActive)
    #expect(tabs[0].isActive && tabs[0].url == "/catalog/review-queue?type=volume")
  }

  @Test("the unfinished tab is the active one on its own page, and none else is")
  func unfinishedActive() {
    let tabs = reviewQueueTabs(
      basePath: "", table: table, counts: nil, unfinished: nil, active: "unfinished")
    #expect(tabs.filter(\.isActive).map(\.type) == ["unfinished"])
    #expect(tabs.allSatisfy { !$0.hasCount })
  }

  @Test("the tab row renders the unfinished tab with its count and current-page mark")
  func rendersTab() async throws {
    var body = ""
    try await withApp { app in
      app.views.use(.leaf)
      app.get("t") { req async throws -> View in
        try await req.view.render(
          "review-queue/unfinished",
          UnfinishedContext(
            tabs: reviewQueueTabs(
              basePath: "", table: self.table, counts: nil, unfinished: 3, active: "unfinished"),
            plans: [], hasPlans: false, loadFailed: false, errorMessage: "", hasError: false,
            retryURL: "", backURL: "", user: nil, meta: await PageMeta.make(req)))
      }
      try await app.testing().test(.GET, "t") { body = $0.body.string }
    }
    let tab = try #require(
      body.components(separatedBy: "<a ").first { $0.contains("/review-queue/unfinished") })
    let tokens = tab.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    #expect(tokens.contains(#"aria-current="page""#))
    #expect(tokens.contains("Unfinished (3)"))
    #expect(body.contains("<nav class=\"tag-cloud\""))
    #expect(!body.contains("review-queue/unfinished\">Unfinished reviews"))
  }

  private func lookup(fresh: [String: Int]?, lastKnown: [String: Int]?) async throws -> String {
    var result = ""
    try await withApp { app in
      app.memoryCache = NIOLockedValueBox([:])
      app.get("browse-page") { req async throws -> String in
        let cache = req.cacheService
        if let fresh {
          await cache.set("catalog:review-queue-totals", value: fresh, ttlSeconds: 60)
        }
        if let lastKnown {
          await cache.set(
            "catalog:review-queue-totals-last-known", value: lastKnown, ttlSeconds: 60)
        }
        let spawned = NIOLockedValueBox(0)
        let totals = await req.catalogAPI.cachedReviewQueueTotals(
          reviewer: "r", token: "t", spawn: { _ in spawned.withLockedValue { $0 += 1 } })
        return
          "\(totals.map(reviewQueueTotal).map(String.init) ?? "nil") \(spawned.withLockedValue { $0 })"
      }
      try await app.testing().test(.GET, "browse-page") { result = $0.body.string }
    }
    return result
  }

  @Test("a page other than the queue shows the fresh count and starts no refresh")
  func freshCount() async throws {
    #expect(try await lookup(fresh: ["volume": 3, "person": 1], lastKnown: nil) == "4 0")
  }

  @Test("once the fresh count has lapsed the last known count still shows, and a refresh starts")
  func lastKnownCount() async throws {
    #expect(try await lookup(fresh: nil, lastKnown: ["volume": 5]) == "5 1")
  }

  @Test("with no count ever fetched there is no badge yet, and a refresh starts")
  func neverFetched() async throws {
    #expect(try await lookup(fresh: nil, lastKnown: nil) == "nil 1")
  }

  @Test(
    "after a review action the cached counts are dropped, so a page does not show a stale badge")
  func forgetDropsBothCopies() async throws {
    var result = ""
    try await withApp { app in
      app.memoryCache = NIOLockedValueBox([:])
      app.get("after-accept") { req async throws -> String in
        let cache = req.cacheService
        await cache.set("catalog:review-queue-totals", value: ["volume": 3], ttlSeconds: 60)
        await cache.set(
          "catalog:review-queue-totals-last-known", value: ["volume": 3], ttlSeconds: 60)
        await cache.set("catalog:review-queue-totals-failed:r", value: true, ttlSeconds: 30)
        await req.catalogAPI.forgetReviewQueueTotals(reviewer: "r")
        let spawned = NIOLockedValueBox(0)
        let totals = await req.catalogAPI.cachedReviewQueueTotals(
          reviewer: "r", token: "t", spawn: { _ in spawned.withLockedValue { $0 += 1 } })
        let failed: Bool? = await cache.get("catalog:review-queue-totals-failed:r")
        return "\(totals == nil) \(spawned.withLockedValue { $0 }) \(failed == nil)"
      }
      try await app.testing().test(.GET, "after-accept") { result = $0.body.string }
    }
    #expect(result == "true 1 true")
  }

  @Test("the unfinished count rides in the totals but is not part of the header badge")
  func unfinishedNotInBadge() {
    #expect(reviewQueueTotal(["volume": 2, "person": 1, "unfinished": 9]) == 3)
  }
}
