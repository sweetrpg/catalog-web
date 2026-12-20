import Foundation
import Testing
import VaporTesting

@testable import App

@Suite("Review queue header link")
struct ReviewNavLinkTests {
  private func header(roles: [String]?, pending: Int = 0) async throws -> String {
    var body = ""
    try await withApp { app in
      app.views.use(.leaf)
      app.get("t") { req async throws -> View in
        var meta = await PageMeta.make(req)
        meta.reviewPending = pending
        let user = roles.map {
          LeafUser(
            SessionUser(
              sub: "abc", name: "Someone", email: nil, roles: $0, accessToken: "t",
              expiry: Date().addingTimeInterval(3600)))
        }
        return try await req.view.render(
          "home", HomeContext(statCards: [], tagCloud: [], user: user, meta: meta))
      }
      try await app.testing().test(.GET, "t") { body = $0.body.string }
    }
    return body
  }

  @Test(
    "the link shows for editors and admins whatever the count, and never for others",
    arguments: [
      (["editor"], 0, true), (["admin"], 0, true), (["editor"], 7, true), (["admin"], 3, true),
      (["editor", "submitter"], 0, true), (["submitter"], 0, false), ([], 0, false),
    ] as [([String], Int, Bool)])
  func linkByRole(roles: [String], pending: Int, shown: Bool) async throws {
    let body = try await header(roles: roles, pending: pending)
    #expect(body.contains(#"href="/review-queue""#) == shown)
  }

  @Test("an anonymous visitor gets no link")
  func anonymous() async throws {
    #expect(!(try await header(roles: nil)).contains("/review-queue"))
  }

  @Test("a pending count shows as a badge and none shows no badge")
  func badge() async throws {
    #expect(try await header(roles: ["editor"], pending: 7).contains(#"nav-badge"#))
    #expect(!(try await header(roles: ["editor"], pending: 0)).contains(#"nav-badge"#))
  }

  @Test("the badge lookup returns at once on a cache miss instead of waiting for catalog-api")
  func cachedTotalsNeverWait() async throws {
    try await withApp { app in
      app.backendConfig = BackendConfig(
        catalogAPIURL: "http://127.0.0.1:1", gameSystemsAPIURL: "unused",
        profilesAPIURL: "unused", gameRoomAPIURL: "unused", adminAPIURL: nil, volumeTagsLimit: 20)
      app.get("t") { req async throws -> String in
        let start = Date()
        let totals = await req.catalogAPI.cachedReviewQueueTotals(reviewer: "r", token: "t")
        return "\(totals == nil) \(Date().timeIntervalSince(start) < 0.5)"
      }
      try await app.testing().test(.GET, "t") { #expect($0.body.string == "true true") }
    }
  }
}
