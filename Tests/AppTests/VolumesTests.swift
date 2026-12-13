import AdminAPIClient
import CatalogAPIClient
import Foundation
import Redis
import Testing
import VaporTesting

@testable import App

@Suite("Volumes")
struct VolumesTests {
  // The landing page's own "recently catalogued" volume grid was replaced by the
  // catalog-landing-page-summary per-entity-type cards - this markup now lives only on the
  // browse page, so the coverage moved there with it.
  @Test("browse page renders a volume card's cover image with an onerror fallback")
  func browseRendersVolumeCoverWithFallback() async throws {
    let volume = VolumeViewModel(
      id: "64c7cf96a3fc8ee7407f9b76", title: "A Glorious Death", description: "", notes: "",
      tags: [], systemNames: [], publisherNames: [], studioNames: [], licenseNames: [])
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-browse") { req async throws -> View in
        try await req.view.render(
          "volumes/browse",
          BrowseContext(
            query: "", noActiveTag: true, tagCloud: [], volumes: [LeafVolumeCard(volume)],
            noResults: false, canAdd: false,
            pagination: LeafPagination(
              currentPage: 1, totalPages: 1, hasMultiplePages: false, hasPrev: false,
              hasNext: false, prevURL: "", nextURL: "", pages: []),
            user: nil, meta: await PageMeta.make(req)))
      }
      try await app.testing().test(.GET, "test-browse") { res in
        #expect(res.status == .ok)
        #expect(res.body.string.contains("asset/cover/64c7cf96a3fc8ee7407f9b76"))
        #expect(
          res.body.string.contains(
            "onerror=\"this.onerror=null;this.src='http://localhost:8081"
              + "/static/img/catalog/cover-placeholder-browse.png'\""))
      }
    }
  }

  @Test("detail page shows a properties table when the volume has properties")
  func detailPageShowsPropertiesTable() async throws {
    var volume = VolumeViewModel(
      id: "1", title: "Rusthaven", description: "", notes: "",
      tags: [], systemNames: [], publisherNames: [], studioNames: [], licenseNames: [])
    volume.properties = [(name: "Page count", value: "320", kind: "string")]
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-detail") { req async throws -> View in
        try await req.view.render(
          "volumes/detail",
          DetailContext(
            volume: try LeafVolumeDetail(volume, req: req), canEdit: false, canDelete: false,
            isDeleted: false,
            justProposed: false, review: nil,
            conflicts: [], hasConflicts: false, libraryStatus: LeafLibraryStatus(.unavailable),
            user: nil, meta: await PageMeta.make(req)))
      }
      try await app.testing().test(.GET, "test-detail") { res in
        #expect(res.status == .ok)
        #expect(res.body.string.contains("Page count"))
        #expect(res.body.string.contains("320"))
      }
    }
  }

  @Test("detail page hides the properties table when the volume has no properties")
  func detailPageHidesPropertiesTableWithoutProperties() async throws {
    let volume = VolumeViewModel(
      id: "1", title: "Rusthaven", description: "", notes: "",
      tags: [], systemNames: [], publisherNames: [], studioNames: [], licenseNames: [])
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-detail") { req async throws -> View in
        try await req.view.render(
          "volumes/detail",
          DetailContext(
            volume: try LeafVolumeDetail(volume, req: req), canEdit: false, canDelete: false,
            isDeleted: false,
            justProposed: false, review: nil,
            conflicts: [], hasConflicts: false, libraryStatus: LeafLibraryStatus(.unavailable),
            user: nil, meta: await PageMeta.make(req)))
      }
      try await app.testing().test(.GET, "test-detail") { res in
        #expect(res.status == .ok)
        // The Properties tab itself always renders (see volume-detail-tabs); only the table
        // is withheld when there are no properties to show in it.
        #expect(res.body.string.contains("volume-tab-properties"))
        #expect(!res.body.string.contains("<table"))
      }
    }
  }

  @Test("detail page shows a sample thumbnail row and viewer when the volume has samples")
  func detailPageShowsSampleThumbnails() async throws {
    var volume = VolumeViewModel(
      id: "1", title: "Rusthaven", description: "", notes: "",
      tags: [], systemNames: [], publisherNames: [], studioNames: [], licenseNames: [])
    volume.sampleAssetIds = ["1-0", "1-1"]
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-detail") { req async throws -> View in
        try await req.view.render(
          "volumes/detail",
          DetailContext(
            volume: try LeafVolumeDetail(volume, req: req), canEdit: false, canDelete: false,
            isDeleted: false,
            justProposed: false, review: nil,
            conflicts: [], hasConflicts: false, libraryStatus: LeafLibraryStatus(.unavailable),
            user: nil, meta: await PageMeta.make(req)))
      }
      try await app.testing().test(.GET, "test-detail") { res in
        #expect(res.status == .ok)
        #expect(res.body.string.contains("asset/sample/1-0"))
        #expect(res.body.string.contains("asset/sample/1-1"))
        #expect(res.body.string.contains("sample-viewer"))
        // Samples is the first tab in the strip and the default-active one when present.
        let body = res.body.string
        let samplesTabRange = body.range(of: "volume-tab-samples")
        let creditsTabRange = body.range(of: "volume-tab-credits")
        #expect(
          samplesTabRange != nil && creditsTabRange != nil
            && samplesTabRange!.lowerBound < creditsTabRange!.lowerBound)
        let samplesActive = body.range(
          of: #"id="volume-tab-samples"[^>]*tab-btn active"#, options: .regularExpression)
        #expect(samplesActive != nil)
      }
    }
  }

  @Test("detail page hides the sample thumbnail row and viewer when the volume has no samples")
  func detailPageHidesSampleThumbnailsWithoutSamples() async throws {
    let volume = VolumeViewModel(
      id: "1", title: "Rusthaven", description: "", notes: "",
      tags: [], systemNames: [], publisherNames: [], studioNames: [], licenseNames: [])
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-detail") { req async throws -> View in
        try await req.view.render(
          "volumes/detail",
          DetailContext(
            volume: try LeafVolumeDetail(volume, req: req), canEdit: false, canDelete: false,
            isDeleted: false,
            justProposed: false, review: nil,
            conflicts: [], hasConflicts: false, libraryStatus: LeafLibraryStatus(.unavailable),
            user: nil, meta: await PageMeta.make(req)))
      }
      try await app.testing().test(.GET, "test-detail") { res in
        #expect(res.status == .ok)
        #expect(!res.body.string.contains("sample-thumbnails"))
        #expect(!res.body.string.contains("sample-viewer"))
        #expect(!res.body.string.contains("volume-tab-samples"))
        // With no Samples tab, Credits is the first tab and the default-active one.
        #expect(
          res.body.string.range(
            of: #"id="volume-tab-credits"[^>]*tab-btn active"#, options: .regularExpression
          ) != nil)
      }
    }
  }

  @Test("detail page links each credit's person to their person record")
  func detailPageLinksCreditPersons() async throws {
    var volume = VolumeViewModel(
      id: "1", title: "Rusthaven", description: "", notes: "",
      tags: [], systemNames: [], publisherNames: [], studioNames: [], licenseNames: [])
    volume.credits = [(personId: "person-9", role: "writer", person: "Robert J. Schwalb")]
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-detail") { req async throws -> View in
        try await req.view.render(
          "volumes/detail",
          DetailContext(
            volume: try LeafVolumeDetail(volume, req: req), canEdit: false, canDelete: false,
            isDeleted: false,
            justProposed: false, review: nil,
            conflicts: [], hasConflicts: false, libraryStatus: LeafLibraryStatus(.unavailable),
            user: nil, meta: await PageMeta.make(req)))
      }
      try await app.testing().test(.GET, "test-detail") { res in
        #expect(res.status == .ok)
        #expect(res.body.string.contains(#"href="/persons/person-9""#))
        #expect(res.body.string.contains("credit-columns"))
      }
    }
  }

  @Test("detail page shows only the metadata sections a volume has names for")
  func detailPageShowsOnlyPopulatedMetadataSections() async throws {
    var volume = VolumeViewModel(
      id: "1", title: "Rusthaven", description: "", notes: "",
      tags: [], systemNames: ["Shadow of the Demon Lord"],
      publisherNames: ["Schwalb Entertainment"],
      studioNames: [], licenseNames: ["OGL"])
    volume.systemRefs = [EntityRef(id: "sys-1", name: "Shadow of the Demon Lord")]
    volume.publisherRefs = [EntityRef(id: "pub-1", name: "Schwalb Entertainment")]
    volume.licenseRefs = [EntityRef(id: "lic-1", name: "OGL")]
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-detail") { req async throws -> View in
        try await req.view.render(
          "volumes/detail",
          DetailContext(
            volume: try LeafVolumeDetail(volume, req: req), canEdit: false, canDelete: false,
            isDeleted: false,
            justProposed: false, review: nil,
            conflicts: [], hasConflicts: false, libraryStatus: LeafLibraryStatus(.unavailable),
            user: nil, meta: await PageMeta.make(req))
        )
      }
      try await app.testing().test(.GET, "test-detail") { res in
        #expect(res.status == .ok)
        #expect(res.body.string.contains("Shadow of the Demon Lord"))
        #expect(res.body.string.contains("Schwalb Entertainment"))
        #expect(res.body.string.contains("OGL"))
        #expect(!res.body.string.contains(">Studio<"))
        #expect(!res.body.string.contains(#"title="Edit""#))
      }
    }
  }

  // MARK: - game-systems-web volume detail links

  /// Serialized because two of these tests set the process-global `GAME_SYSTEMS_WEB_URL` env
  /// var; no test outside this sub-suite reads it, so serializing here is enough to avoid a
  /// race with the parallel test runner.
  @Suite("game-systems-web volume detail links", .serialized)
  struct GameSystemsWebLinks {
    @Test("gameSystemsWebURL resolves GAME_SYSTEMS_WEB_URL, falls back to a local instance")
    func gameSystemsWebURLResolvesEnvWithLocalFallback() async throws {
      try await withApp { app in
        app.get("gsw-cfg") { req in req.gameSystemsWebURL }
        // Unset: local-instance fallback, so a link still resolves in solo local dev.
        unsetenv("GAME_SYSTEMS_WEB_URL")
        try await app.testing().test(.GET, "gsw-cfg") { res in
          #expect(res.body.string == "http://localhost:8082")
        }
        // Set: the configured per-environment value wins (dev's is
        // https://dev.sweetrpg.com/game-systems).
        setenv("GAME_SYSTEMS_WEB_URL", "https://dev.sweetrpg.com/game-systems", 1)
        defer { unsetenv("GAME_SYSTEMS_WEB_URL") }
        try await app.testing().test(.GET, "gsw-cfg") { res in
          #expect(res.body.string == "https://dev.sweetrpg.com/game-systems")
        }
      }
    }

    @Test("LeafVolumeDetail maps system refs and uses the id as name when no title is stored")
    func leafVolumeDetailMapsSystemRefsWithIdFallback() async throws {
      var volume = VolumeViewModel(
        id: "1", title: "Rusthaven", description: "", notes: "",
        tags: [], systemNames: [], publisherNames: [], studioNames: [], licenseNames: [])
      volume.systemRefs = [
        EntityRef(id: "sys-titled", name: "Shadow of the Demon Lord"),
        EntityRef(id: "sys-untitled", name: ""),
      ]
      try await withApp { app in
        app.get("gsw-vm") { req async throws -> String in
          try LeafVolumeDetail(volume, req: req)
            .systemRefs.map { "\($0.id)=\($0.name)" }.joined(separator: ",")
        }
        try await app.testing().test(.GET, "gsw-vm") { res in
          #expect(res.status == .ok)
          #expect(
            res.body.string == "sys-titled=Shadow of the Demon Lord,sys-untitled=sys-untitled")
        }
      }
    }

    @Test("detail page renders System entries as game-systems-web links, id as fallback text")
    func detailPageRendersSystemLinks() async throws {
      // LeafVolumeDetail.init is synchronous and touches no API client, so building these
      // links from the stored systemRefs cannot trigger a game-systems-api call on the render
      // path.
      setenv("GAME_SYSTEMS_WEB_URL", "https://systems.example/game-systems", 1)
      defer { unsetenv("GAME_SYSTEMS_WEB_URL") }
      var volume = VolumeViewModel(
        id: "1", title: "Rusthaven", description: "", notes: "",
        tags: [], systemNames: ["Shadow of the Demon Lord", "sys-untitled"],
        publisherNames: [], studioNames: [], licenseNames: [])
      volume.systemRefs = [
        EntityRef(id: "sys-titled", name: "Shadow of the Demon Lord"),
        EntityRef(id: "sys-untitled", name: ""),
      ]
      try await withApp { app in
        app.views.use(.leaf)
        app.get("test-detail") { req async throws -> View in
          try await req.view.render(
            "volumes/detail",
            DetailContext(
              volume: try LeafVolumeDetail(volume, req: req), canEdit: false, canDelete: false,
              isDeleted: false, justProposed: false, review: nil,
              conflicts: [], hasConflicts: false, libraryStatus: LeafLibraryStatus(.unavailable),
              user: nil, meta: await PageMeta.make(req)))
        }
        try await app.testing().test(.GET, "test-detail") { res in
          #expect(res.status == .ok)
          // Titled system: link text is the title; href = configured base URL + "/" + id.
          #expect(
            res.body.string.contains(
              #"<a class="tag tag-neutral" href="https://systems.example/game-systems/sys-titled">Shadow of the Demon Lord</a>"#
            ))
          // Untitled system: link text falls back to the id, still a link.
          #expect(
            res.body.string.contains(
              #"<a class="tag tag-neutral" href="https://systems.example/game-systems/sys-untitled">sys-untitled</a>"#
            ))
        }
      }
    }
  }

  // MARK: - catalog-volume-cover-upload

  @Test("edit page shows the cover-upload control for an editor/admin session")
  func editShowsCoverUploadControlWhenCanUploadCover() async throws {
    let volume = VolumeViewModel(
      id: "1", title: "Rusthaven", description: "", notes: "",
      tags: [], systemNames: [], publisherNames: [], studioNames: [], licenseNames: [])
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-edit") { req async throws -> View in
        try await req.view.render(
          "volumes/edit",
          EditContext(
            volume: try LeafVolumeEditForm(
              volume: volume, session: testEditSession(for: volume), userSub: "auth0-tester",
              req: req),
            canUploadCover: true, submitError: nil, user: nil,
            meta: await PageMeta.make(req)))
      }
      try await app.testing().test(.GET, "test-edit") { res in
        #expect(res.status == .ok)
        #expect(res.body.string.contains("cover-upload-input"))
      }
    }
  }

  @Test("edit page hides the cover-upload control for a submitter session")
  func editHidesCoverUploadControlWithoutRole() async throws {
    let volume = VolumeViewModel(
      id: "1", title: "Rusthaven", description: "", notes: "",
      tags: [], systemNames: [], publisherNames: [], studioNames: [], licenseNames: [])
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-edit") { req async throws -> View in
        try await req.view.render(
          "volumes/edit",
          EditContext(
            volume: try LeafVolumeEditForm(
              volume: volume, session: testEditSession(for: volume), userSub: "auth0-tester",
              req: req),
            canUploadCover: false, submitError: nil, user: nil,
            meta: await PageMeta.make(req)))
      }
      try await app.testing().test(.GET, "test-edit") { res in
        #expect(res.status == .ok)
        #expect(!res.body.string.contains("cover-upload-input"))
      }
    }
  }

  // MARK: - volume-change-review-ui

  private func makeVersion(
    version: Int = 1, submittedBy: String? = "auth0|submitter", title: String = "New"
  ) -> VolumeVersionAttributes {
    VolumeVersionAttributes(
      id: "v\(version)", recordId: "1", version: version, title: title, description: "",
      notes: "", format: "", coverAssetId: "", sampleAssetIds: [], state: "submitted",
      baseVersion: 1, submittedBy: submittedBy, submittedAt: Date(timeIntervalSince1970: 0),
      reviewedBy: nil, reviewedAt: nil, reviewNote: nil, resultingVersion: nil)
  }

  @Test("detail page shows the Edit action for a submitter/editor/admin session")
  func detailShowsEditActionWhenCanEdit() async throws {
    let volume = VolumeViewModel(
      id: "1", title: "Rusthaven", description: "", notes: "",
      tags: [], systemNames: [], publisherNames: [], studioNames: [], licenseNames: [])
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-detail") { req async throws -> View in
        try await req.view.render(
          "volumes/detail",
          DetailContext(
            volume: try LeafVolumeDetail(volume, req: req), canEdit: true, canDelete: false,
            isDeleted: false,
            justProposed: false, review: nil,
            conflicts: [], hasConflicts: false, libraryStatus: LeafLibraryStatus(.unavailable),
            user: nil, meta: await PageMeta.make(req)))
      }
      try await app.testing().test(.GET, "test-detail") { res in
        #expect(res.status == .ok)
        #expect(res.body.string.contains(#"title="Edit""#))
        #expect(res.body.string.contains("/volumes/1/edit"))
      }
    }
  }

  @Test("detail page hides the review section from a submitter with no review rights")
  func detailHidesReviewSectionWithoutReviewRights() async throws {
    let volume = VolumeViewModel(
      id: "1", title: "Rusthaven", description: "", notes: "",
      tags: [], systemNames: [], publisherNames: [], studioNames: [], licenseNames: [])
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-detail") { req async throws -> View in
        try await req.view.render(
          "volumes/detail",
          DetailContext(
            // canEdit: true (submitter can propose), but review stays nil - only
            // CatalogController decides to populate it, gated on canReview, not canEdit.
            volume: try LeafVolumeDetail(volume, req: req), canEdit: true, canDelete: false,
            isDeleted: false,
            justProposed: false, review: nil,
            conflicts: [], hasConflicts: false, libraryStatus: LeafLibraryStatus(.unavailable),
            user: nil, meta: await PageMeta.make(req)))
      }
      try await app.testing().test(.GET, "test-detail") { res in
        #expect(res.status == .ok)
        #expect(!res.body.string.contains("Pending Changes"))
      }
    }
  }

  @Test("detail page renders the description as Markdown, not raw text")
  func detailRendersDescriptionAsMarkdown() async throws {
    let volume = VolumeViewModel(
      id: "1", title: "Rusthaven", description: "**Bold** text.\n\nSecond paragraph.", notes: "",
      tags: [], systemNames: [], publisherNames: [], studioNames: [], licenseNames: [])
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-detail") { req async throws -> View in
        try await req.view.render(
          "volumes/detail",
          DetailContext(
            volume: try LeafVolumeDetail(volume, req: req), canEdit: false, canDelete: false,
            isDeleted: false,
            justProposed: false, review: nil,
            conflicts: [], hasConflicts: false, libraryStatus: LeafLibraryStatus(.unavailable),
            user: nil, meta: await PageMeta.make(req)))
      }
      try await app.testing().test(.GET, "test-detail") { res in
        #expect(res.status == .ok)
        #expect(res.body.string.contains("<strong>Bold</strong>"))
        #expect(res.body.string.contains("Second paragraph."))
        #expect(!res.body.string.contains("**Bold**"))
      }
    }
  }

  @Test("detail page shows a pending-change indicator and diff for an editor")
  func detailShowsPendingChangeReviewForEditor() async throws {
    let volume = VolumeViewModel(
      id: "1", title: "Old", description: "", notes: "",
      tags: [], systemNames: [], publisherNames: [], studioNames: [], licenseNames: [])
    let version = makeVersion()
    let review = LeafVersionReview(
      volumeID: "1", currentVolume: volume, pending: [version], selected: version,
      locale: Locale(identifier: "en"))
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-detail") { req async throws -> View in
        try await req.view.render(
          "volumes/detail",
          DetailContext(
            volume: try LeafVolumeDetail(volume, req: req), canEdit: false, canDelete: false,
            isDeleted: false,
            justProposed: false, review: review,
            conflicts: [], hasConflicts: false, libraryStatus: LeafLibraryStatus(.unavailable),
            user: nil, meta: await PageMeta.make(req)))
      }
      try await app.testing().test(.GET, "test-detail") { res in
        #expect(res.status == .ok)
        #expect(res.body.string.contains("Pending Changes (1)"))
        #expect(res.body.string.contains("Old"))
        #expect(res.body.string.contains("New"))
        #expect(res.body.string.contains("Accept All"))
        #expect(res.body.string.contains("Accept Selected"))
        #expect(res.body.string.contains("Reject"))
        // Single pending proposal: no picker <select>, just the plain submitted-by line.
        #expect(!res.body.string.contains("<select"))
      }
    }
  }

  @Test("detail page shows a proposal picker when more than one proposal is pending")
  func detailShowsProposalPickerForMultiplePending() async throws {
    let volume = VolumeViewModel(
      id: "1", title: "Rusthaven", description: "", notes: "",
      tags: [], systemNames: [], publisherNames: [], studioNames: [], licenseNames: [])
    let first = makeVersion(version: 1, submittedBy: "auth0|alice")
    let second = makeVersion(version: 2, submittedBy: "auth0|bob")
    let review = LeafVersionReview(
      volumeID: "1", currentVolume: volume, pending: [first, second], selected: first,
      locale: Locale(identifier: "en"))
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-detail") { req async throws -> View in
        try await req.view.render(
          "volumes/detail",
          DetailContext(
            volume: try LeafVolumeDetail(volume, req: req), canEdit: false, canDelete: false,
            isDeleted: false,
            justProposed: false, review: review,
            conflicts: [], hasConflicts: false, libraryStatus: LeafLibraryStatus(.unavailable),
            user: nil, meta: await PageMeta.make(req)))
      }
      try await app.testing().test(.GET, "test-detail") { res in
        #expect(res.status == .ok)
        #expect(res.body.string.contains("Pending Changes (2)"))
        #expect(res.body.string.contains("<select"))
        #expect(res.body.string.contains("auth0|alice"))
        #expect(res.body.string.contains("auth0|bob"))
      }
    }
  }

  @Test("pending review without a submitter shows no empty by-line", arguments: [1, 2])
  func detailPendingReviewWithoutSubmitter(count: Int) async throws {
    let volume = VolumeViewModel(
      id: "1", title: "Old", description: "", notes: "",
      tags: [], systemNames: [], publisherNames: [], studioNames: [], licenseNames: [])
    let pending = (1...count).map { makeVersion(version: $0, submittedBy: nil) }
    let review = LeafVersionReview(
      volumeID: "1", currentVolume: volume, pending: pending, selected: pending[0],
      locale: Locale(identifier: "en"))
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-detail") { req async throws -> View in
        try await req.view.render(
          "volumes/detail",
          DetailContext(
            volume: try LeafVolumeDetail(volume, req: req), canEdit: false, canDelete: false,
            isDeleted: false,
            justProposed: false, review: review,
            conflicts: [], hasConflicts: false, libraryStatus: LeafLibraryStatus(.unavailable),
            user: nil, meta: await PageMeta.make(req)))
      }
      try await app.testing().test(.GET, "test-detail") { res in
        let body = res.body.string
        #expect(res.status == .ok)
        #expect(!body.contains("Proposed by"))
        #expect(!body.contains("&mdash; "))
        #expect(body.contains("Proposed on ") == (count == 1))
        #expect(!body.contains("#if") && !body.contains("#else") && !body.contains("#endif"))
      }
    }
  }

  @Test("detail page surfaces conflicting fields after a partial accept")
  func detailShowsConflictBanner() async throws {
    let volume = VolumeViewModel(
      id: "1", title: "Rusthaven", description: "", notes: "",
      tags: [], systemNames: [], publisherNames: [], studioNames: [], licenseNames: [])
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-detail") { req async throws -> View in
        try await req.view.render(
          "volumes/detail",
          DetailContext(
            volume: try LeafVolumeDetail(volume, req: req), canEdit: false, canDelete: false,
            isDeleted: false,
            justProposed: false, review: nil,
            conflicts: ["title"], hasConflicts: true,
            libraryStatus: LeafLibraryStatus(.unavailable), user: nil,
            meta: await PageMeta.make(req)))
      }
      try await app.testing().test(.GET, "test-detail") { res in
        #expect(res.status == .ok)
        #expect(res.body.string.contains("applied because the live record changed"))
        #expect(res.body.string.contains("title"))
      }
    }
  }

  @Test("detail page hides the conflict banner when there are no conflicts")
  func detailHidesConflictBannerWhenEmpty() async throws {
    let volume = VolumeViewModel(
      id: "1", title: "Rusthaven", description: "", notes: "",
      tags: [], systemNames: [], publisherNames: [], studioNames: [], licenseNames: [])
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-detail") { req async throws -> View in
        try await req.view.render(
          "volumes/detail",
          DetailContext(
            volume: try LeafVolumeDetail(volume, req: req), canEdit: false, canDelete: false,
            isDeleted: false,
            justProposed: false, review: nil,
            conflicts: [], hasConflicts: false, libraryStatus: LeafLibraryStatus(.unavailable),
            user: nil, meta: await PageMeta.make(req)))
      }
      try await app.testing().test(.GET, "test-detail") { res in
        #expect(res.status == .ok)
        #expect(!res.body.string.contains("applied because the live record changed"))
      }
    }
  }

  @Test("edit form pre-fills the volume's current title/description/notes")
  func editFormPrefillsFields() async throws {
    let volume = VolumeViewModel(
      id: "1", title: "Rusthaven", description: "A dark fantasy setting.", notes: "Draft notes",
      tags: [], systemNames: [], publisherNames: [], studioNames: [], licenseNames: [])
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-edit") { req async throws -> View in
        try await req.view.render(
          "volumes/edit",
          EditContext(
            volume: try LeafVolumeEditForm(
              volume: volume, session: testEditSession(for: volume), userSub: "auth0-tester",
              req: req),
            canUploadCover: false, submitError: nil, user: nil,
            meta: await PageMeta.make(req)))
      }
      try await app.testing().test(.GET, "test-edit") { res in
        #expect(res.status == .ok)
        #expect(res.body.string.contains(#"value="Rusthaven""#))
        #expect(res.body.string.contains("A dark fantasy setting."))
        #expect(res.body.string.contains("Draft notes"))
        #expect(res.body.string.contains(#"action="/volumes/1/edit""#))
      }
    }
  }

  @Test("edit form renders inline edit affordances for title and description")
  func editFormRendersInlineEditControls() async throws {
    let volume = VolumeViewModel(
      id: "1", title: "Rusthaven", description: "A dark fantasy setting.", notes: "",
      tags: [], systemNames: [], publisherNames: [], studioNames: [], licenseNames: [])
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-edit") { req async throws -> View in
        try await req.view.render(
          "volumes/edit",
          EditContext(
            volume: try LeafVolumeEditForm(
              volume: volume, session: testEditSession(for: volume), userSub: "auth0-tester",
              req: req),
            canUploadCover: false, submitError: nil, user: nil,
            meta: await PageMeta.make(req)))
      }
      try await app.testing().test(.GET, "test-edit") { res in
        #expect(res.status == .ok)
        #expect(res.body.string.contains("icons/edit.svg"))
        #expect(res.body.string.contains("icons/accept.svg"))
        #expect(res.body.string.contains("icons/cancel.svg"))
        #expect(res.body.string.contains(#"data-field="title" data-field-type="line""#))
        #expect(res.body.string.contains(#"data-field="description" data-field-type="block""#))
        #expect(res.body.string.contains(#"data-field="notes" data-field-type="block""#))
      }
    }
  }

  // Regression: localizationsDir must resolve under Resources/ (where the Dockerfile actually
  // copies the JSON files, and where they live in this checkout) - LingoVapor resolves it
  // relative to the working directory, not app.directory.resourcesDirectory, so a bare
  // "Localizations" silently 500s every browse card that calls volumeCountLabel in production
  // while still building and passing every other test. No full `configure(_:)` here (that's
  // reserved for statusPing - see the comment above adminClientDisabledByDefault): just enough
  // app setup for req.application.lingoVapor to work.
  @Test("volumeCountLabel resolves the real Localizations directory")
  func volumeCountLabelResolvesRealLocalizationsDirectory() async throws {
    try await withApp { app in
      app.lingoVapor.configuration = .init(
        defaultLocale: "en", localizationsDir: "Resources/Localizations")
      app.get("test-volume-count") { req async throws -> String in
        try await volumeCountLabel(3, req: req)
      }
      try await app.testing().test(.GET, "test-volume-count") { res in
        #expect(res.status == .ok)
        #expect(res.body.string.contains("3"))
      }
    }
  }

  // Regression: CatalogController.browse kept rendering the pre-move top-level "browse" template
  // path after browse.leaf moved under volumes/ - the synthetic-route tests below never hit the
  // controller, so this shipped a 500 ("No template found for browse"). Unlike those tests this
  // exercises the real /browse route, which calls catalog-api (via URLSession - no request-level
  // stubbing point), so it needs an actual bound server standing in for catalog-api; same
  // fixed-port pattern as AppTests.withFakeAdminAPI.
  @discardableResult
  private func withFakeCatalogAPI<T>(
    port: Int,
    volumesJSON: String,
    _ test: () async throws -> T
  ) async throws -> T {
    let fake = try await Application.make(Environment(name: "testing", arguments: ["vapor"]))
    fake.http.server.configuration.hostname = "127.0.0.1"
    fake.http.server.configuration.port = port
    let emptyDoc = #"{"data":[]}"#
    fake.get("volumes") { _ in
      Response(
        status: .ok, headers: ["content-type": "application/json"],
        body: .init(string: volumesJSON))
    }
    fake.get("volumes", "tags") { _ in
      Response(
        status: .ok, headers: ["content-type": "application/json"],
        body: .init(string: #"["fantasy"]"#))
    }
    for path in ["systems", "publishers", "studios", "licenses"] {
      fake.on(.GET, PathComponent(stringLiteral: path)) { _ in
        Response(
          status: .ok, headers: ["content-type": "application/json"],
          body: .init(string: emptyDoc))
      }
    }
    do {
      try await fake.startup()
    } catch {
      try? await fake.asyncShutdown()
      throw error
    }

    let result: T
    do {
      result = try await test()
    } catch {
      try? await fake.asyncShutdown()
      throw error
    }
    try await fake.asyncShutdown()
    return result
  }

  @Test("browse route renders through CatalogController after the volume template move")
  func browseRouteRendersThroughController() async throws {
    let port = 18771
    try await withFakeCatalogAPI(
      port: port,
      volumesJSON: """
        {"data":[{"id":"vol-1","type":"volumes","attributes":{"title":"Rusthaven","description":"A frontier town.","tags":[{"name":"fantasy"}]}}]}
        """
    ) {
      try await withApp { app in
        app.views.use(.leaf)
        app.backendConfig = BackendConfig(
          catalogAPIURL: "http://127.0.0.1:\(port)", gameSystemsAPIURL: "unused",
          profilesAPIURL: "unused", gameRoomAPIURL: "unused", adminAPIURL: nil,
          volumeTagsLimit: 20)
        try app.register(collection: CatalogController())
        try await app.testing().test(.GET, "browse") { res in
          #expect(res.status == .ok)
          #expect(res.body.string.contains("Rusthaven"))
        }
      }
    }
  }

  // MARK: - wire-up-catalog-my-library

  private func makeSessionUser() -> SessionUser {
    SessionUser(
      sub: "auth0|tester", name: "Tester", email: nil, roles: [], accessToken: "tok",
      expiry: Date().addingTimeInterval(3600))
  }

  @Test("detail page shows the remove action when the volume is in the signed-in visitor's library")
  func detailShowsRemoveActionWhenPresentInLibrary() async throws {
    let volume = VolumeViewModel(
      id: "1", title: "Rusthaven", description: "", notes: "",
      tags: [], systemNames: [], publisherNames: [], studioNames: [], licenseNames: [])
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-detail") { req async throws -> View in
        try await req.view.render(
          "volumes/detail",
          DetailContext(
            volume: try LeafVolumeDetail(volume, req: req), canEdit: false, canDelete: false,
            isDeleted: false, justProposed: false, review: nil,
            conflicts: [], hasConflicts: false,
            libraryStatus: LeafLibraryStatus(.present), user: LeafUser(makeSessionUser()),
            meta: await PageMeta.make(req)))
      }
      try await app.testing().test(.GET, "test-detail") { res in
        #expect(res.status == .ok)
        #expect(res.body.string.contains(#"id="library-action-btn" data-mode="remove""#))
        #expect(!res.body.string.contains("Sign in and your library will appear here"))
      }
    }
  }

  @Test(
    "detail page shows the add action when the volume is absent from the signed-in visitor's library"
  )
  func detailShowsAddActionWhenAbsentFromLibrary() async throws {
    let volume = VolumeViewModel(
      id: "1", title: "Rusthaven", description: "", notes: "",
      tags: [], systemNames: [], publisherNames: [], studioNames: [], licenseNames: [])
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-detail") { req async throws -> View in
        try await req.view.render(
          "volumes/detail",
          DetailContext(
            volume: try LeafVolumeDetail(volume, req: req), canEdit: false, canDelete: false,
            isDeleted: false, justProposed: false, review: nil,
            conflicts: [], hasConflicts: false,
            libraryStatus: LeafLibraryStatus(.absent), user: LeafUser(makeSessionUser()),
            meta: await PageMeta.make(req)))
      }
      try await app.testing().test(.GET, "test-detail") { res in
        #expect(res.status == .ok)
        #expect(res.body.string.contains(#"id="library-action-btn" data-mode="add""#))
      }
    }
  }

  @Test("detail page shows an unavailable message with no action when the membership fetch failed")
  func detailShowsUnavailableLibraryStateOnFetchFailure() async throws {
    let volume = VolumeViewModel(
      id: "1", title: "Rusthaven", description: "", notes: "",
      tags: [], systemNames: [], publisherNames: [], studioNames: [], licenseNames: [])
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-detail") { req async throws -> View in
        try await req.view.render(
          "volumes/detail",
          DetailContext(
            volume: try LeafVolumeDetail(volume, req: req), canEdit: false, canDelete: false,
            isDeleted: false, justProposed: false, review: nil,
            conflicts: [], hasConflicts: false,
            libraryStatus: LeafLibraryStatus(.unavailable), user: LeafUser(makeSessionUser()),
            meta: await PageMeta.make(req)))
      }
      try await app.testing().test(.GET, "test-detail") { res in
        #expect(res.status == .ok)
        #expect(!res.body.string.contains(#"id="library-action-btn""#))
        #expect(res.body.string.contains("tell whether this is in your library"))
      }
    }
  }

  @Test("detail page keeps the anonymous sign-in placeholder regardless of library status")
  func detailKeepsAnonymousPlaceholder() async throws {
    let volume = VolumeViewModel(
      id: "1", title: "Rusthaven", description: "", notes: "",
      tags: [], systemNames: [], publisherNames: [], studioNames: [], licenseNames: [])
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-detail") { req async throws -> View in
        try await req.view.render(
          "volumes/detail",
          DetailContext(
            volume: try LeafVolumeDetail(volume, req: req), canEdit: false, canDelete: false,
            isDeleted: false, justProposed: false, review: nil,
            conflicts: [], hasConflicts: false,
            libraryStatus: LeafLibraryStatus(.present), user: nil,
            meta: await PageMeta.make(req)))
      }
      try await app.testing().test(.GET, "test-detail") { res in
        #expect(res.status == .ok)
        #expect(res.body.string.contains("Sign in and your library will appear here"))
        #expect(!res.body.string.contains(#"id="library-action-btn""#))
      }
    }
  }

  @Test("POST /volumes/:id/library requires a signed-in session")
  func addToLibraryRequiresSession() async throws {
    try await withApp { app in
      try app.register(collection: VolumesController())
      try await app.testing().test(.POST, "volumes/1/library") { res in
        #expect(res.status == .unauthorized)
      }
    }
  }

  @Test("DELETE /volumes/:id/library requires a signed-in session")
  func removeFromLibraryRequiresSession() async throws {
    try await withApp { app in
      try app.register(collection: VolumesController())
      try await app.testing().test(.DELETE, "volumes/1/library") { res in
        #expect(res.status == .unauthorized)
      }
    }
  }
}

@Suite("DeletionAttributes")
struct DeletionAttributesTests {
  private func isDeleted(_ json: String) throws -> Bool {
    try JSONDecoder().decode(CatalogAPIClientService.DeletionAttributes.self, from: Data(json.utf8))
      .isDeleted
  }

  @Test("a record with no deleted_at is live")
  func absent() throws { #expect(try !isDeleted(#"{"title": "x"}"#)) }

  @Test("a null or empty deleted_at is live")
  func nullOrEmpty() throws {
    #expect(try !isDeleted(#"{"deleted_at": null}"#))
    #expect(try !isDeleted(#"{"deleted_at": ""}"#))
  }

  @Test("whole-second and fractional-second timestamps both read as deleted")
  func timestamps() throws {
    #expect(try isDeleted(#"{"deleted_at": "2026-11-23T18:00:00Z"}"#))
    #expect(try isDeleted(#"{"deleted_at": "2026-11-23T18:00:00.123456789Z"}"#))
  }
}
