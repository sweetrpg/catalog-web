import Foundation
import Testing
import VaporTesting

@testable import App

@Suite("My submissions menu link")
struct MySubmissionsNavLinkTests {
  private func header(roles: [String]?) async throws -> String {
    var body = ""
    try await withApp { app in
      app.views.use(.leaf)
      app.get("t") { req async throws -> View in
        let user = roles.map {
          LeafUser(
            SessionUser(
              sub: "abc", name: "Someone", email: nil, roles: $0, accessToken: "t",
              expiry: Date().addingTimeInterval(3600)))
        }
        return try await req.view.render(
          "home",
          HomeContext(statCards: [], tagCloud: [], user: user, meta: await PageMeta.make(req)))
      }
      try await app.testing().test(.GET, "t") { body = $0.body.string }
    }
    return body
  }

  @Test(
    "the link shows for every role that can open the page, and for no one else",
    arguments: [
      (["submitter"], true), (["editor"], true), (["admin"], true),
      (["submitter", "editor"], true), (["reader"], false), ([], false), (nil, false),
    ] as [([String]?, Bool)])
  func linkByRole(roles: [String]?, shown: Bool) async throws {
    let link = #"<a class="avatar-menu-item" href="/my-submissions">My submissions</a>"#
    #expect(try await header(roles: roles).contains(link) == shown)
  }
}
