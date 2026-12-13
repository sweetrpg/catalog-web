import Foundation
import Testing
import VaporTesting

@testable import App

@Suite("Volume created notice")
struct VolumeCreatedNoticeTests {
  @Test(
    "a redirect count is a small non-negative number",
    arguments: [(nil, 0), (0, 0), (3, 3), (-4, 0), (500, 99)] as [(Int?, Int)])
  func counts(raw: Int?, expected: Int) {
    #expect(noticeCount(raw) == expected)
  }

  private func render(missingCredits: Int, unattached: Int) async throws -> String {
    let volume = VolumeViewModel(
      id: "1", title: "Rusthaven", description: "", notes: "",
      tags: [], systemNames: [], publisherNames: [], studioNames: [], licenseNames: [])
    var body = ""
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-created") { req async throws -> View in
        try await req.view.render(
          "volumes/detail",
          DetailContext(
            volume: try LeafVolumeDetail(volume, req: req), canEdit: true, canDelete: false,
            isDeleted: false, justProposed: false, missingCredits: missingCredits,
            unattachedAssets: unattached, review: nil, conflicts: [], hasConflicts: false,
            libraryStatus: LeafLibraryStatus(.unavailable), user: nil,
            meta: await PageMeta.make(req)))
      }
      try await app.testing().test(.GET, "test-created") { res in body = res.body.string }
    }
    return body
  }

  @Test("the volume page names the credits and images that were not saved")
  func showsBothNotices() async throws {
    let body = try await render(missingCredits: 2, unattached: 3)
    #expect(body.contains("The volume was created, but 2 credit(s) could not be saved"))
    #expect(body.contains("The volume was created, but 3 uploaded image(s)"))
  }

  @Test("with nothing missing there is no notice")
  func noNoticeWhenNothingMissing() async throws {
    let body = try await render(missingCredits: 0, unattached: 0)
    #expect(!body.contains("could not be saved"))
    #expect(!body.contains("could not be attached"))
  }
}
