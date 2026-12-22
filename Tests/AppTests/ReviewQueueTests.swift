import Foundation
import Testing
import VaporTesting

@testable import App

@Suite("Review queue")
struct ReviewQueueTests {
  // The shape catalog-api's listPendingSubmissions returns (server/pending_queue.go).
  private let volumeJSON = """
    {"items":[{"record":{"id":"v-1","recordId":"vol-9","version":1,"title":"Rusthaven",
    "state":"submitted","submittedBy":"auth0|abc","submittedAt":"2026-12-16T20:01:02Z"},
    "references":[{"type":"publisher","id":"pub-3","state":"submitted"}]}],"total":41}
    """
  private let entityJSON = """
    {"items":[{"record":{"id":"p-1","recordId":"pub-3","version":1,"name":"Alpha Games",
    "submittedBy":"auth0|abc","submittedAt":"2026-12-15T01:02:03.456Z"},
    "usedBy":[{"id":"vol-9","version":1,"title":"Rusthaven"}],"usedByTotal":23,
    "duplicates":[{"id":"pub-1","version":2,"name":"Alpha Games","state":"published"}]}],"total":1}
    """

  private func decode(_ json: String) throws -> PendingQueuePage {
    try JSONDecoder().decode(PendingQueuePage.self, from: Data(json.utf8))
  }

  // MARK: decoding and mapping

  @Test("a pending volume page decodes, with its unpublished links")
  func decodesVolumePage() throws {
    let page = try decode(volumeJSON)
    #expect(page.total == 41)
    #expect(page.items[0].record.displayName == "Rusthaven")
    #expect(page.items[0].references?.first?.state == "submitted")
  }

  @Test("a pending entity page decodes, with its users and duplicates")
  func decodesEntityPage() throws {
    let item = try #require(try decode(entityJSON).items.first)
    #expect(item.record.displayName == "Alpha Games")
    #expect(item.usedByTotal == 23)
    #expect(item.duplicates?.first?.id == "pub-1")
  }

  @Test("a volume row opens its review screen, with or without new entries")
  func volumeRowMapping() throws {
    let item = LeafPendingItem(
      try #require(try decode(volumeJSON).items.first), type: "volume", basePath: "/catalog")
    #expect(item.reviewURL == "/catalog/review-queue/volumes/vol-9/versions/1")
    #expect(item.submittedOn == "2026-12-16")
    #expect(item.hasReferences)
    #expect(item.references.first?.type == "publisher")
  }

  @Test("a volume with no new entries still opens its review screen")
  func volumeWithoutEntriesLinks() throws {
    let json = """
      {"items":[{"record":{"id":"v","recordId":"vol-2","version":3,"title":"Edit","submittedBy":"auth0|x"}}],"total":1}
      """
    let item = LeafPendingItem(
      try #require(try decode(json).items.first), type: "volume", basePath: "")
    #expect(item.reviewURL == "/review-queue/volumes/vol-2/versions/3")
    #expect(!item.hasReferences)
    #expect(
      !item.reviewURL.contains("/volumes/vol-2/versions/3/")
        && item.reviewURL.hasPrefix("/review-queue"))
  }

  @Test(
    "the submitter shows as a name when the API gives one, else a short id with the full id as title"
  )
  func submitterDisplayRules() {
    let named = submitterDisplay(name: " Pat Lee ", id: "google-oauth2|109566654079865459923")
    #expect(named.label == "Pat Lee")
    #expect(named.title == "google-oauth2|109566654079865459923")
    let unnamed = submitterDisplay(name: nil, id: "google-oauth2|109566654079865459923")
    #expect(unnamed.label == "10956665")
    #expect(unnamed.title == "google-oauth2|109566654079865459923")
    #expect(submitterDisplay(name: "", id: "abc").label == "abc")
    #expect(submitterDisplay(name: nil, id: nil).label.isEmpty)
  }

  @Test("an entity row has no review link yet and says how many more volumes use it")
  func entityRowMapping() throws {
    let item = LeafPendingItem(
      try #require(try decode(entityJSON).items.first), type: "publisher", basePath: "")
    #expect(!item.hasReviewURL)
    #expect(item.usedBy.count == 1)
    #expect(item.usedByMore == 22)
    #expect(item.hasDuplicates)
    #expect(item.submittedOn == "2026-12-15")
  }

  @Test("the header badge sums every type")
  func totalsSum() {
    #expect(reviewQueueTotal(["volume": 2, "publisher": 1, "studio": 0, "person": 4]) == 7)
    #expect(reviewQueueTotal([:]) == 0)
  }

  // MARK: real router

  @Test(
    "the queue route is registered and sends a signed-out visitor to login, with and without a type",
    arguments: ["review-queue", "review-queue?type=publisher", "review-queue?type=bogus&page=9"])
  func routeResolvesAndRedirectsAnonymous(path: String) async throws {
    try await withApp { app in
      app.views.use(.leaf)
      try app.register(collection: ReviewQueueController())
      try await app.testing().test(.GET, path) { res in
        #expect(res.status == .seeOther)
        #expect((res.headers.first(name: .location) ?? "").hasPrefix("/auth/login?return_to="))
      }
    }
  }

  // MARK: rendering

  private func render(
    req: Request, items: [LeafPendingItem], failed: Bool, reviewer: Bool = true, pending: Int = 0
  ) async -> ReviewQueueContext {
    var meta = await PageMeta.make(req)
    meta.reviewPending = pending
    return ReviewQueueContext(
      type: "volume", typeLabel: "Volumes",
      tabs: [
        LeafQueueTab(
          type: "volume", label: "Volumes", count: 3, hasCount: true, isActive: true,
          url: "/review-queue?type=volume"),
        LeafQueueTab(
          type: "publisher", label: "Publishers", count: 0, hasCount: false, isActive: false,
          url: "/review-queue?type=publisher"),
      ],
      items: items, hasItems: !items.isEmpty, loadFailed: failed,
      retryURL: "/review-queue?type=volume",
      pagination: makePagination(
        totalCount: 0, page: 1, basePath: "", path: "/review-queue", query: [:]),
      user: LeafUser(
        SessionUser(
          sub: "abc", name: "Sub", email: nil, roles: reviewer ? ["editor"] : ["submitter"],
          accessToken: "t", expiry: Date().addingTimeInterval(3600))),
      meta: meta)
  }

  @Test("the page lists pending volumes with a review link, tabs with counts, and the active tab")
  func rendersList() async throws {
    let item = LeafPendingItem(
      try #require(try decode(volumeJSON).items.first), type: "volume", basePath: "")
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-queue") { req async throws -> View in
        try await req.view.render(
          "review-queue/list", await render(req: req, items: [item], failed: false))
      }
      try await app.testing().test(.GET, "test-queue") { res in
        let body = res.body.string
        #expect(body.contains("Rusthaven"))
        #expect(body.contains("href=\"/review-queue/volumes/vol-9/versions/1\""))
        #expect(body.contains(">Review</a>"))
        #expect(!body.contains("href=\"/volumes/vol-9/versions/1\""))
        #expect(body.contains("2026-12-16"))
        #expect(body.contains("Volumes (3)"))
        #expect(body.contains("aria-current=\"page\""))
        #expect(!body.contains("Nothing is waiting"))
      }
    }
  }

  @Test("an empty queue says so, and a failed load says so with a retry and no empty list")
  func emptyAndFailedStates() async throws {
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-queue-empty") { req async throws -> View in
        try await req.view.render(
          "review-queue/list", await render(req: req, items: [], failed: false))
      }
      app.get("test-queue-failed") { req async throws -> View in
        try await req.view.render(
          "review-queue/list", await render(req: req, items: [], failed: true))
      }
      try await app.testing().test(.GET, "test-queue-empty") { res in
        #expect(res.body.string.contains("Nothing is waiting for review."))
      }
      try await app.testing().test(.GET, "test-queue-failed") { res in
        let body = res.body.string
        #expect(body.contains("could not be loaded"))
        #expect(body.contains("Try again"))
        #expect(!body.contains("Nothing is waiting"))
        #expect(!body.contains("<table"))
      }
    }
  }

  @Test("an editor sees the header link with a pending count; a submitter does not")
  func headerLinkIsForReviewers() async throws {
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-nav-reviewer") { req async throws -> View in
        try await req.view.render(
          "review-queue/list", await render(req: req, items: [], failed: false, pending: 7))
      }
      app.get("test-nav-submitter") { req async throws -> View in
        try await req.view.render(
          "review-queue/list",
          await render(req: req, items: [], failed: false, reviewer: false, pending: 7))
      }
      app.get("test-nav-zero") { req async throws -> View in
        try await req.view.render(
          "review-queue/list", await render(req: req, items: [], failed: false, pending: 0))
      }
      try await app.testing().test(.GET, "test-nav-reviewer") { res in
        let body = res.body.string
        #expect(body.contains("href=\"/review-queue\""))
        #expect(body.contains("aria-label=\"Review queue, 7 pending\""))
        #expect(body.contains("class=\"nav-badge\""))
      }
      try await app.testing().test(.GET, "test-nav-submitter") { res in
        #expect(!res.body.string.contains("href=\"/review-queue\""))
      }
      try await app.testing().test(.GET, "test-nav-zero") { res in
        let body = res.body.string
        #expect(body.contains("href=\"/review-queue\""))
        #expect(!body.contains("nav-badge"))
      }
    }
  }
}
