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

  @Test("a missing credit reads as the person's name and the unescaped role")
  func creditLines() {
    #expect(
      missingCreditLines(
        ["p1:Cover%20Artist", "p2:Author", "nocolon", "p3:"], names: ["p1": "Ada Lovelace"],
        unknownPerson: "A person")
        == ["Ada Lovelace, Cover Artist", "A person, Author", "A person"])
  }

  @Test("images read as the cover or numbered samples, and anything else is dropped")
  func assetLines() {
    #expect(
      unattachedAssetLines(
        ["sample:a", "cover:b", "sample:c", "other:d"], cover: "Cover", samplePrefix: "Sample")
        == ["Sample 1", "Cover", "Sample 2"])
  }

  @Test(
    "only a UUID is accepted as a notice token",
    arguments: [
      (nil, false), ("", false), ("../x", false), ("abc", false),
      ("0b3f5c1e-6a52-4a45-9d2b-1f1a4f0c9d11", true),
    ] as [(String?, Bool)])
  func tokenValidation(raw: String?, valid: Bool) {
    #expect((CreatedNotice.validToken(raw) != nil) == valid)
  }

  @Test("the volume page lists the named credits and images instead of counts")
  func rendersNames() async throws {
    let volume = VolumeViewModel(
      id: "1", title: "Rusthaven", description: "", notes: "",
      tags: [], systemNames: [], publisherNames: [], studioNames: [], licenseNames: [])
    var body = ""
    try await withApp { app in
      app.views.use(.leaf)
      app.get("t") { req async throws -> View in
        try await req.view.render(
          "volumes/detail",
          DetailContext(
            volume: try LeafVolumeDetail(volume, req: req), canEdit: true, canDelete: false,
            isDeleted: false, justProposed: false, missingCredits: 1, unattachedAssets: 2,
            missingCreditLines: ["Ada Lovelace, Author"],
            unattachedAssetLines: ["Cover", "Sample 1"],
            hasMissingCreditLines: true, hasUnattachedAssetLines: true, review: nil,
            conflicts: [], hasConflicts: false, libraryStatus: LeafLibraryStatus(.unavailable),
            user: nil, meta: await PageMeta.make(req)))
      }
      try await app.testing().test(.GET, "t") { body = $0.body.string }
    }
    #expect(body.contains("<li>Ada Lovelace, Author</li>"))
    #expect(body.contains("<li>Cover</li>") && body.contains("<li>Sample 1</li>"))
    #expect(!body.contains("credit(s) could not be saved"))
    #expect(!body.contains("uploaded image(s)"))
  }
}
