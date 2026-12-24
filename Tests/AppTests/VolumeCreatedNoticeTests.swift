import Foundation
import NIOConcurrencyHelpers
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

  @Test("an oversized or hostile header list is capped and cleaned")
  func capsAndCleaning() {
    let many = (0..<80).map { "p\($0):Author" }
    #expect(
      missingCreditLines(many, names: [:], unknownPerson: "A person").count
        == CreatedNotice.maxEntries)
    let long = "p1:" + String(repeating: "a", count: 300)
    #expect(missingCreditLines([long], names: [:], unknownPerson: "A person").isEmpty)
    let typeText = String(repeating: "b", count: 150)
    let clipped = missingCreditLines(
      ["p1:\(typeText)"], names: ["p1": "Ada"], unknownPerson: "A person")
    #expect(clipped == ["Ada, " + String(repeating: "b", count: CreatedNotice.maxTypeLength)])
    #expect(
      missingCreditLines(["p1:Au%0Ath%07or"], names: ["p1": "Ada"], unknownPerson: "A")
        == ["Ada, Author"])
  }

  // MARK: reading the stored notice

  private let creator = SessionUser(
    sub: "abc", name: "Editor", email: nil, roles: ["editor"], accessToken: "t",
    expiry: Date().addingTimeInterval(3600))
  private let token = "0B3F5C1E-6A52-4A45-9D2B-1F1A4F0C9D11"

  /// Seeds once, then reads in order within the same app, so an earlier read can be shown not to
  /// have used up the notice for a later one.
  private func read(
    seed: CreatedNotice?, as readers: [SessionUser?], token requested: String? = nil
  ) async throws -> [String] {
    var results: [String] = []
    try await withApp { app in
      app.memoryCache = NIOLockedValueBox([:])
      app.backendConfig = BackendConfig(
        catalogAPIURL: "http://127.0.0.1:1", gameSystemsAPIURL: "unused",
        profilesAPIURL: "unused", gameRoomAPIURL: "unused", adminAPIURL: nil, volumeTagsLimit: 20)
      let index = NIOLockedValueBox(0)
      app.get("seed") { req async -> String in
        if let seed {
          await req.cacheService.set(CreatedNotice.key(token), value: seed, ttlSeconds: 60)
        }
        return "ok"
      }
      app.get("read") { req async -> String in
        let next = index.withLockedValue { value -> Int in
          defer { value += 1 }
          return value
        }
        let lines = await VolumesController().createdNoticeLines(req, user: readers[next])
        return (lines.credits + lines.assets).joined(separator: "|")
      }
      try await app.testing().test(.GET, "seed") { _ in }
      for _ in readers {
        try await app.testing().test(.GET, "read?notice=\(requested ?? token)") {
          results.append($0.body.string)
        }
      }
    }
    return results
  }

  private var stored: CreatedNotice {
    CreatedNotice(userID: "abc", credits: [], assets: ["cover:c1", "sample:s1"])
  }

  @Test("the creator reads the notice once, then falls back to counts")
  func readOnce() async throws {
    let results = try await read(seed: stored, as: [creator, creator])
    #expect(results == ["Cover|Sample 1", ""])
  }

  @Test("credits read as names, with the unknown-person fallback when a person can't be named")
  func readsCredits() async throws {
    let withCredits = CreatedNotice(
      userID: "abc", credits: ["p1:Cover%20Artist"], assets: ["cover:c1"])
    let results = try await read(seed: withCredits, as: [creator])
    #expect(results == ["A person, Cover Artist|Cover"])
  }

  @Test("a token with no stored notice, or one that is not a UUID, reads nothing")
  func unknownToken() async throws {
    #expect(try await read(seed: nil, as: [creator]) == [""])
    #expect(try await read(seed: stored, as: [creator], token: "not-a-uuid") == [""])
    #expect(
      try await read(
        seed: stored, as: [creator], token: "1B3F5C1E-6A52-4A45-9D2B-1F1A4F0C9D11") == [""])
  }

  @Test("a wrong reader sees nothing and leaves the notice for the creator")
  func wrongReader() async throws {
    let viewer = SessionUser(
      sub: "abc", name: "S", email: nil, roles: ["viewer"], accessToken: "t",
      expiry: Date().addingTimeInterval(3600))
    let other = SessionUser(
      sub: "zzz", name: "O", email: nil, roles: ["editor"], accessToken: "t",
      expiry: Date().addingTimeInterval(3600))
    let results = try await read(seed: stored, as: [other, viewer, nil, creator])
    #expect(results == ["", "", "", "Cover|Sample 1"])
  }
}
