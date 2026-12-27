import CatalogAPIClient
import Foundation
import Tracing
import Vapor

/// Browse, detail, and edit pages for publishers, studios, persons, and licenses - the four
/// catalog entity types that, unlike volumes, previously had no pages of their own. One
/// controller for all four types (rather than four near-identical controllers) since their
/// page logic (fetch list, fetch one + its volumes, patch, review) is close to identical - see
/// design.md's "one parameterized controller" decision. Leaf templates stay one file per type
/// (`Resources/Views/<type>/...`), since the four types' attribute sets differ enough that a
/// shared template would need as much per-type conditional logic as separate ones.
struct VolumesController: RouteCollection {
  /// The signed-in visitor for the edit submit; tests supply their own.
  var resolveUser: @Sendable (Request) async -> SessionUser? = { await $0.currentUser }
  /// How long a resubmit may take before its outcome is reported as unknown.
  var resubmitTimeout: Duration = .seconds(10)
  /// Draws the edit page again after a failed submit; tests stand in for the full page.
  var editFailureRenderer: (@Sendable (Request, String) async throws -> Response)?

  func boot(routes: RoutesBuilder) throws {
    routes.get("volumes", ":volumeID", use: detail)
    routes.get("volumes", ":volumeID", "edit", use: editForm)
    routes.post("volumes", ":volumeID", "edit", use: submitEdit)
    routes.post("volumes", ":volumeID", "edit", "session", "fields", use: autosaveSessionFields)
    routes.post(
      "volumes", ":volumeID", "edit", "session", "associations", use: autosaveSessionAssociations)
    routes.post("volumes", ":volumeID", "edit", "session", "cover", use: setSessionStagedCover)
    routes.post("volumes", ":volumeID", "edit", "session", "credits", use: autosaveSessionCredits)
    routes.post(
      "volumes", ":volumeID", "edit", "session", "properties", use: autosaveSessionProperties)
    routes.post("volumes", ":volumeID", "edit", "session", "samples", use: autosaveSessionSamples)
    routes.post("volumes", ":volumeID", "edit", "session", "discard", use: discardSession)
    routes.get("volumes", ":volumeID", "edit", "session", "discard", use: discardSessionPage)
    routes.post("volumes", ":volumeID", "edit", "vocabulary", ":type", use: addVocabularyValue)
    routes.post("volumes", ":volumeID", "create-entity", use: createEntityInline)
    routes.post(
      "volumes", ":volumeID", "versions", ":version", "accept", use: acceptVersionReview)
    routes.post(
      "volumes", ":volumeID", "versions", ":version", "reject", use: rejectVersionReview)
    routes.get("volumes", ":volumeID", "versions", use: versionHistory)
    routes.get("volumes", ":volumeID", "versions", ":version", use: versionDetail)
    routes.post(
      "volumes", ":volumeID", "versions", ":version", "restore", use: restoreVersion)
    routes.post("volumes", ":volumeID", "delete", use: deleteVolume)
    routes.post("volumes", ":volumeID", "undelete", use: restoreDeletedVolume)
    routes.post("volumes", ":volumeID", "library", use: addToLibrary)
    routes.delete("volumes", ":volumeID", "library", use: removeFromLibrary)
  }

  private struct BrowseQuery: Content {
    let q: String?
  }

  @Sendable
  func detail(req: Request) async throws -> View {

    try await withSpan("volume-detail") { _ in
      req.application.logger.info("volume-detail: \(String(describing: req.parameters))")

      guard let volumeID = req.parameters.get("volumeID") else {
        req.logger.warning("volume-detail: volumeID missing")
        throw Abort(.badRequest, reason: "volumeID is missing")
      }
      req.logger.debug("volume-detail: enter", metadata: ["volumeID": "\(volumeID)"])
      guard var volume = try await req.catalogAPI.fetchVolume(id: volumeID) else {
        req.logger.warning("volume-detail: volume not found", metadata: ["volumeID": "\(volumeID)"])
        throw Abort(.notFound)
      }
      async let creditsResult = req.catalogAPI.fetchCredits(volumeID: volumeID)
      async let reviewsResult = req.catalogAPI.fetchReviews(volumeID: volumeID)
      async let sessionUserResult = req.currentUser
      async let pageMetaResult = PageMeta.make(req)

      volume = await req.catalogAPI.resolveDeletedReferences(volume)
      volume.credits = try await creditsResult
      volume.reviews = try await reviewsResult

      let sessionUser = await sessionUserResult
      // Depends on sessionUser (to know whether to call game-room-api at all, and with what
      // token), so it can't start until sessionUserResult resolves - unlike credits/reviews,
      // which have no such dependency. Fails open to `.unavailable` on any error, same pattern
      // as the pending-proposal-review fetch below.
      let libraryMembership = await resolveLibraryMembership(
        req: req, volumeID: volumeID, sessionUser: sessionUser)
      let (summary, summaryUnavailable) = await resolveLibrarySummary(
        req: req, volumeID: volumeID, sessionUser: sessionUser)
      let roles = sessionUser?.roles ?? []
      let isDeleted = volume.isDeleted

      var proposalReview: LeafVersionReview?
      if canReview(roles), let token = sessionUser?.accessToken {
        // Fails open rather than propagating: catalog-api's version endpoints are a separate
        // deployment from this app's own release, so a version skew or outage there (e.g. the
        // endpoint not yet shipped) must degrade to "no pending changes shown", not 500 the
        // entire detail page for every editor/admin viewer - matches AdminClient's and this
        // app's session-read fail-open contract elsewhere.
        do {
          let allVersions = try await req.catalogAPI.fetchVolumeVersions(
            volumeID: volumeID, token: token)
          let pending = allVersions.filter { $0.state == "submitted" }
          if !pending.isEmpty {
            let selectedVersion = req.query[Int.self, at: "proposal"]
            let selected = pending.first { $0.version == selectedVersion } ?? pending[0]
            proposalReview = LeafVersionReview(
              volumeID: volumeID, currentVolume: volume, pending: pending, selected: selected,
              locale: I18n.numberLocale(for: req))
          }
        } catch {
          req.logger.warning(
            "failed to fetch pending versions for volume \(volumeID): \(error)")
        }
      }

      let notice = await createdNoticeLines(req, user: sessionUser)

      let conflicts = (req.query[String.self, at: "conflicts"] ?? "")
        .split(separator: ",").map(String.init)

      return try await req.view.render(
        "volumes/detail",
        DetailContext(
          volume: try LeafVolumeDetail(volume, req: req),
          canEdit: canEdit(roles),
          canDelete: canDelete(roles),
          isDeleted: isDeleted,
          justProposed: req.query[String.self, at: "proposed"] == "1",
          missingCredits: canEdit(roles)
            ? noticeCount(req.query[Int.self, at: "missingCredits"]) : 0,
          unattachedAssets: canEdit(roles) ? noticeCount(req.query[Int.self, at: "unattached"]) : 0,
          missingCreditLines: notice.credits, unattachedAssetLines: notice.assets,
          hasMissingCreditLines: !notice.credits.isEmpty,
          hasUnattachedAssetLines: !notice.assets.isEmpty,
          review: proposalReview,
          conflicts: conflicts,
          hasConflicts: !conflicts.isEmpty,
          libraryStatus: LeafLibraryStatus(
            libraryMembership, summary: summary, summaryUnavailable: summaryUnavailable),
          user: sessionUser.map(LeafUser.init),
          meta: await pageMetaResult
        ))
    }
  }

  /// The names behind a create's partial-failure counts, read once from the stored notice the
  /// redirect pointed at. Empty (so the counts show) when the visitor can't edit, the token is
  /// not one we issued, it expired, it was made by someone else, or a person can't be named.
  func createdNoticeLines(_ req: Request, user: SessionUser?) async -> (
    credits: [String], assets: [String]
  ) {
    guard let user, canEdit(user.roles),
      let token = CreatedNotice.validToken(req.query[String.self, at: "notice"])
    else {
      return ([], [])
    }
    let cache = req.cacheService
    guard let notice: CreatedNotice = await cache.get(CreatedNotice.key(token)) else {
      return ([], [])
    }
    // Read once, and only by the creator: the token is in the URL, so it may have leaked.
    guard notice.userID == user.sub else { return ([], []) }
    await cache.delete([CreatedNotice.key(token)])
    let table = I18n.table(for: req)
    var names: [String: String] = [:]
    if !notice.credits.isEmpty {
      for person in (try? await req.catalogAPI.fetchPersonOptions()) ?? [] {
        names[person.id] = person.name
      }
    }
    return (
      missingCreditLines(
        notice.credits, names: names,
        unknownPerson: table["volume.created_unknown_person"] ?? "A person"),
      unattachedAssetLines(
        notice.assets, cover: table["volume.created_cover"] ?? "Cover",
        samplePrefix: table["volume.created_sample"] ?? "Sample")
    )
  }

  /// Checks whether `volumeID` is in `sessionUser`'s game-room-api library - `nil` (anonymous
  /// visitor) short-circuits to `.unavailable` without any game-room-api call, since the
  /// detail page's sign-in placeholder path doesn't use this value at all. Fails open to
  /// `.unavailable` on any error, same pattern as `detail(req:)`'s pending-proposal-review
  /// fetch - a game-room-api outage or version skew must not break the rest of the page.
  private func resolveLibraryMembership(
    req: Request, volumeID: String, sessionUser: SessionUser?
  ) async -> LibraryMembership {
    guard let user = sessionUser else { return .unavailable }
    do {
      let present = try await req.gameRoomAPI.isInLibrary(
        userID: await req.canonicalUserID(for: user), volumeID: volumeID,
        token: user.accessToken)
      return present ? .present : .absent
    } catch {
      req.logger.warning(
        "failed to fetch library membership for volume \(volumeID): \(error)")
      return .unavailable
    }
  }

  /// Fetches the Game Room summary (wishlist, tables, loan) for the library tab. Anonymous
  /// visitors skip the call; any failure returns `unavailable == true` rather than an empty
  /// summary, so the tab never claims "nothing here" when the answer is unknown.
  private func resolveLibrarySummary(
    req: Request, volumeID: String, sessionUser: SessionUser?
  ) async -> (summary: GameRoomAPIClient.VolumeSummary?, unavailable: Bool) {
    guard let user = sessionUser else { return (nil, false) }
    do {
      let summary = try await req.gameRoomAPI.fetchVolumeSummary(
        userID: await req.canonicalUserID(for: user), volumeID: volumeID, token: user.accessToken)
      return (summary, false)
    } catch {
      req.logger.warning("failed to fetch library summary for volume \(volumeID): \(error)")
      return (nil, true)
    }
  }

  /// Adds the current volume to the signed-in visitor's game-room-api library - a thin proxy
  /// (never exposes game-room-api directly to the browser, matching every other authenticated
  /// write in this app) forwarding to `GameRoomAPIClient.addLibraryEntry`.
  @Sendable
  func addToLibrary(req: Request) async throws -> Response {
    try await withSpan("volume-add-to-library") { _ in
      guard let volumeID = req.parameters.get("volumeID") else {
        throw Abort(.badRequest)
      }
      guard let user = await resolveUser(req) else {
        req.logger.warning("addToLibrary: no session", metadata: ["volumeID": "\(volumeID)"])
        throw Abort(.unauthorized)
      }
      do {
        try await req.gameRoomAPI.addLibraryEntry(
          userID: await req.canonicalUserID(for: user), volumeID: volumeID,
          token: user.accessToken)
      } catch {
        req.logger.warning(
          "addToLibrary: game-room-api failed for volume \(volumeID): \(error)")
        throw Abort(.badGateway, reason: "Unable to update your library right now.")
      }
      req.logger.info(
        "addToLibrary: added", metadata: ["volumeID": "\(volumeID)", "userID": "\(user.sub)"])
      return Response(status: .noContent)
    }
  }

  /// Removes the current volume from the signed-in visitor's game-room-api library - see
  /// `addToLibrary`.
  @Sendable
  func removeFromLibrary(req: Request) async throws -> Response {
    try await withSpan("volume-remove-from-library") { _ in
      guard let volumeID = req.parameters.get("volumeID") else {
        throw Abort(.badRequest)
      }
      guard let user = await resolveUser(req) else {
        req.logger.warning("removeFromLibrary: no session", metadata: ["volumeID": "\(volumeID)"])
        throw Abort(.unauthorized)
      }
      do {
        try await req.gameRoomAPI.removeLibraryEntry(
          userID: await req.canonicalUserID(for: user), volumeID: volumeID,
          token: user.accessToken)
      } catch {
        req.logger.warning(
          "removeFromLibrary: game-room-api failed for volume \(volumeID): \(error)")
        throw Abort(.badGateway, reason: "Unable to update your library right now.")
      }
      req.logger.info(
        "removeFromLibrary: removed",
        metadata: ["volumeID": "\(volumeID)", "userID": "\(user.sub)"])
      return Response(status: .noContent)
    }
  }

  /// Lists a volume's version history, newest first - anyone who can view the volume itself can
  /// view its history (no role gate on the list/detail views; only restoring a past version is
  /// role-gated, per `canRollback`).
  @Sendable
  func versionHistory(req: Request) async throws -> View {
    try await withSpan("volume-version-history") { _ in
      guard let volumeID = req.parameters.get("volumeID") else {
        req.logger.warning("volume-version-history: volumeID missing")
        throw Abort(.badRequest)
      }
      req.logger.debug("volume-version-history: enter", metadata: ["volumeID": "\(volumeID)"])
      guard let volume = try await req.catalogAPI.fetchVolume(id: volumeID) else {
        req.logger.warning(
          "volume-version-history: volume not found", metadata: ["volumeID": "\(volumeID)"])
        throw Abort(.notFound)
      }
      let sessionUser = await resolveUser(req)
      let roles = sessionUser?.roles ?? []
      // GET /volumes/:id/versions has no role/auth requirement server-side (unlike accept/
      // reject/retract, which do) - gating this fetch on having a session access token meant an
      // anonymous or session-expired visitor saw an empty table indistinguishable from a volume
      // that genuinely has no history. Doesn't 500 the whole page on a fetch failure (a
      // version-skewed or unavailable catalog-api deployment shouldn't take down the rest of the
      // page) - but unlike a silent fail-open, `fetchFailed` reaches the template so a failure
      // renders as a visible error, not an indistinguishable-from-empty table.
      var versions: [VolumeVersionAttributes] = []
      var fetchFailed = false
      do {
        versions = try await req.catalogAPI.fetchVolumeVersions(
          volumeID: volumeID, token: sessionUser?.accessToken ?? "")
      } catch {
        req.logger.warning("failed to fetch versions for volume \(volumeID): \(error)")
        fetchFailed = true
      }

      return try await req.view.render(
        "version-history",
        VersionHistoryContext(
          volumeID: volumeID,
          volumeTitle: volume.title,
          versions: versions.map(LeafVersionSummary.init),
          fetchFailed: fetchFailed,
          canRollback: canRollback(roles),
          user: sessionUser.map(LeafUser.init),
          meta: await PageMeta.make(req)
        ))
    }
  }

  /// Shows one version's full field snapshot.
  @Sendable
  func versionDetail(req: Request) async throws -> View {
    try await withSpan("volume-version-detail") { _ in
      guard let volumeID = req.parameters.get("volumeID"),
        let versionParam = req.parameters.get("version"), let version = Int(versionParam)
      else {
        req.logger.warning(
          "volume-version-detail: bad parameters",
          metadata: [
            "volumeID": "\(req.parameters.get("volumeID") ?? "")",
            "version": "\(req.parameters.get("version") ?? "")",
          ])
        throw Abort(.badRequest)
      }
      req.logger.debug(
        "volume-version-detail: enter",
        metadata: ["volumeID": "\(volumeID)", "version": "\(version)"])
      let sessionUser = await resolveUser(req)
      guard let token = sessionUser?.accessToken else {
        req.logger.warning(
          "volume-version-detail: no session token", metadata: ["volumeID": "\(volumeID)"])
        throw Abort(.notFound)
      }
      let versionAttributes: VolumeVersionAttributes
      do {
        versionAttributes = try await req.catalogAPI.fetchVolumeVersion(
          volumeID: volumeID, version: version, token: token)
      } catch let error as CatalogAPIError where error.statusCode == 404 {
        req.logger.warning(
          "volume-version-detail: version not found",
          metadata: ["volumeID": "\(volumeID)", "version": "\(version)"])
        throw Abort(.notFound)
      }

      // The history page needs a published volume; a pending one has none, so the back link
      // goes to where the visitor came from instead of a page that would answer 404.
      // Only a 404 means never published; an outage keeps the history link.
      let published = await req.catalogAPI.volumeIsPublished(id: volumeID)
      let backKind = versionBackKind(
        published: published, isReviewer: canReview(sessionUser?.roles ?? []))

      return try await req.view.render(
        "version-detail",
        VersionDetailContext(
          volumeID: volumeID,
          version: LeafVersionDetail(versionAttributes),
          canRollback: canRollback(sessionUser?.roles ?? []),
          backKind: backKind,
          user: sessionUser.map(LeafUser.init),
          meta: await PageMeta.make(req)
        ))
    }
  }

  /// Restores an arbitrary past version as current - admin only, enforced both here and by
  /// catalog-api itself.
  @Sendable
  func restoreVersion(req: Request) async throws -> Response {
    try await withSpan("volume-restore-version") { _ in
      guard let volumeID = req.parameters.get("volumeID"),
        let versionParam = req.parameters.get("version"), let version = Int(versionParam)
      else {
        req.logger.warning(
          "volume-restore-version: bad parameters",
          metadata: ["volumeID": "\(req.parameters.get("volumeID") ?? "")"])
        throw Abort(.badRequest)
      }
      req.logger.debug(
        "volume-restore-version: enter",
        metadata: ["volumeID": "\(volumeID)", "version": "\(version)"])
      guard let user = await resolveUser(req), canRollback(user.roles) else {
        req.logger.warning(
          "volume-restore-version: forbidden", metadata: ["volumeID": "\(volumeID)"])
        throw Abort(.forbidden)
      }

      _ = try await req.catalogAPI.setCurrentVolumeVersion(
        volumeID: volumeID, version: version, token: user.accessToken)
      req.logger.info(
        "volume-restore-version: restored",
        metadata: [
          "volumeID": "\(volumeID)",
          "version": "\(version)",
          "userID": "\(user.sub)",
        ])

      return req.redirect(to: "\(req.basePath)/volumes/\(volumeID)")
    }
  }

  /// Soft-deletes a volume - admin only, enforced both here and by catalog-api itself. A
  /// client-side confirm (`detail.leaf`) gates the request firing, since delete is destructive-
  /// looking even though reversible (design.md's decision).
  @Sendable
  func deleteVolume(req: Request) async throws -> Response {
    try await withSpan("volume-delete") { _ in
      guard let volumeID = req.parameters.get("volumeID") else {
        req.logger.warning("volume-delete: volumeID missing")
        throw Abort(.badRequest)
      }
      req.logger.debug("volume-delete: enter", metadata: ["volumeID": "\(volumeID)"])
      guard let user = await resolveUser(req), canDelete(user.roles) else {
        req.logger.warning("volume-delete: forbidden", metadata: ["volumeID": "\(volumeID)"])
        throw Abort(.forbidden)
      }
      try await req.catalogAPI.deleteEntity(
        path: "/volumes/\(volumeID)", token: user.accessToken)
      req.logger.info(
        "volume-delete: deleted", metadata: ["volumeID": "\(volumeID)", "userID": "\(user.sub)"])
      await req.catalogAPI.invalidateListCache(path: "/volumes")
      return req.redirect(to: "\(req.basePath)/volumes/\(volumeID)")
    }
  }

  /// Restores a soft-deleted volume - admin only.
  @Sendable
  func restoreDeletedVolume(req: Request) async throws -> Response {
    try await withSpan("volume-restore-deleted") { _ in
      guard let volumeID = req.parameters.get("volumeID") else {
        req.logger.warning("volume-restore-deleted: volumeID missing")
        throw Abort(.badRequest)
      }
      req.logger.debug("volume-restore-deleted: enter", metadata: ["volumeID": "\(volumeID)"])
      guard let user = await resolveUser(req), canDelete(user.roles) else {
        req.logger.warning(
          "volume-restore-deleted: forbidden", metadata: ["volumeID": "\(volumeID)"])
        throw Abort(.forbidden)
      }
      try await req.catalogAPI.restoreEntity(
        path: "/volumes/\(volumeID)", token: user.accessToken)
      req.logger.info(
        "volume-restore-deleted: restored",
        metadata: ["volumeID": "\(volumeID)", "userID": "\(user.sub)"])
      await req.catalogAPI.invalidateListCache(path: "/volumes")
      return req.redirect(to: "\(req.basePath)/volumes/\(volumeID)")
    }
  }

  /// Loads (or starts) the caller's durable edit session for `volumeID`. Three outcomes:
  /// - no session existed - one is created here, seeded from the volume's live values
  /// - a session already exists for this same volume - resumed as-is (a page reload mid-edit
  ///   must not lose in-progress field values, per task 6.2/6.6)
  /// - a session exists for a *different* volume - returns `nil`, and the caller (`editForm`)
  ///   renders the continue-or-discard prompt instead of the edit page. A session for a
  ///   *different record type* never reaches this branch, since `recordTypeVolume` is fixed.
  private func loadOrStartSession(req: Request, user: SessionUser, volume: VolumeViewModel)
    async throws -> EditSession?
  {
    try await withSpan("volume-load-or-start-session") { _ in
      let userSub = user.sub
      req.logger.debug(
        "loadOrStartSession: enter", metadata: ["userID": "\(userSub)", "volumeID": "\(volume.id)"])

      if let existing = await req.editSessions.get(userID: userSub, recordType: recordTypeVolume) {
        if existing.recordId == volume.id {
          req.logger.info(
            "loadOrStartSession: resuming existing session",
            metadata: ["userID": "\(userSub)", "volumeID": "\(volume.id)"])
          return existing
        }
        req.logger.info(
          "loadOrStartSession: session exists for a different volume",
          metadata: [
            "userID": "\(userSub)",
            "volumeID": "\(volume.id)",
            "sessionRecordId": "\(existing.recordId)",
          ])
        return nil
      }

      req.logger.info(
        "loadOrStartSession: starting new session",
        metadata: ["userID": "\(userSub)", "volumeID": "\(volume.id)"])

      let now = Date()
      var fresh = EditSession(
        recordId: volume.id,
        fields: [
          "title": .string(volume.title), "description": .string(volume.description),
          "notes": .string(volume.notes),
        ],
        stagedCoverAssetId: nil, sampleAssetIds: nil, createdAt: now, updatedAt: now)
      // A saved draft whose content is gone is not silently replaced by a fresh form.
      if let lost = await req.lostDraft(recordID: volume.id, user: user) {
        throw DraftLostStop(draft: lost)
      }
      try await startWithSlot(req: req, user: user, session: &fresh)

      req.logger.info(
        "loadOrStartSession: new session started",
        metadata: ["userID": "\(userSub)", "volumeID": "\(volume.id)"])

      return fresh
    }
  }

  @Sendable
  func editForm(req: Request) async throws -> View {
    try await withSpan("volume-edit-form") { _ in
      req.logger.info(
        "editForm: enter", metadata: ["volumeID": "\(req.parameters.get("volumeID") ?? "")"])

      guard let volumeID = req.parameters.get("volumeID") else {
        req.logger.warning("editForm: volumeID missing")
        throw Abort(.badRequest)
      }
      guard let user = await resolveUser(req), canEdit(user.roles) else {
        req.logger.warning("editForm: forbidden", metadata: ["volumeID": "\(volumeID)"])
        throw Abort(.forbidden)
      }
      guard var volume = try await req.catalogAPI.fetchVolume(id: volumeID) else {
        // A pulled-back never-published volume has a session but no page; the Drafts list links
        // here, so send the owner to the page that restores it.
        let held = await req.editSessions.get(userID: user.sub, recordType: recordTypeVolume)
        if held?.recordId == volumeID {
          throw Abort.redirect(to: "\(req.basePath)/volumes/new/from/\(volumeID)")
        }
        req.logger.warning("editForm: volume not found", metadata: ["volumeID": "\(volumeID)"])
        throw Abort(.notFound)
      }
      volume = await req.catalogAPI.resolveDeletedReferences(volume)

      let started: EditSession?
      do {
        started = try await loadOrStartSession(req: req, user: user, volume: volume)
      } catch let stop as DraftLostStop {
        return try await req.draftLostView(stop.draft, user: user, meta: await PageMeta.make(req))
      } catch let refused as DraftStartFailure {
        req.logger.warning(
          "editForm: no draft slot", metadata: ["reason": "\(refused.failure.rawValue)"])
        if refused.failure == .signInRequired {
          throw Abort.redirect(to: await PageMeta.make(req).loginURL)
        }
        return try await req.draftUnavailableView(
          refused.failure, user: user, meta: await PageMeta.make(req))
      }
      guard let session = started else {
        let existing = await req.editSessions.get(userID: user.sub, recordType: recordTypeVolume)
        let otherVolume: VolumeViewModel?
        if let otherID = existing?.recordId, otherID != newVolumeRecordID {
          otherVolume = try await req.catalogAPI.fetchVolume(id: otherID)
        } else {
          otherVolume = nil
        }
        let unsavedTitle = I18n.table(for: req)["volume_new.conflict_title"]

        req.logger.info(
          "editForm: session conflict",
          metadata: [
            "userID": "\(user.sub)",
            "volumeID": "\(volumeID)",
            "sessionRecordId": "\(existing?.recordId ?? "")",
          ])

        return try await req.view.render(
          "edit-session-conflict",
          EditSessionConflictContext(
            volumeID: volumeID,
            volumeTitle: volume.title,
            otherVolumeID: existing?.recordId ?? "",
            otherVolumeTitle: otherVolume?.title
              ?? (existing?.recordId == newVolumeRecordID ? unsavedTitle : nil)
                ?? "another volume",
            otherStagedCoverPath: existing?.stagedCoverAssetId.map { "asset/cover-staged/\($0)" }
              ?? "",
            user: LeafUser(user),
            meta: await PageMeta.make(req)
          ))
      }

      async let systemOptions = req.catalogAPI.fetchSystemOptions()
      async let publisherOptions = ownPendingOptions("publisher", req, user) {
        try await req.catalogAPI.fetchPublisherOptions()
      }
      async let studioOptions = ownPendingOptions("studio", req, user) {
        try await req.catalogAPI.fetchStudioOptions()
      }
      async let licenseOptions = ownPendingOptions("license", req, user) {
        await fetchLicenseOptionsOrEmpty(req)
      }
      async let personOptions = ownPendingOptions("person", req, user) {
        try await req.catalogAPI.fetchPersonOptions()
      }
      async let contributionTypeOptions = req.catalogAPI.fetchVocabulary(
        type: "contribution-type", token: user.accessToken)
      async let propertyNameOptions = req.catalogAPI.fetchVocabulary(
        type: "property-name", token: user.accessToken)
      async let existingCredits = req.catalogAPI.fetchCredits(volumeID: volumeID)
      let tagOptions =
        (try? await req.catalogAPI.fetchVocabulary(
          type: "tag", token: user.accessToken)) ?? []

      var volumeWithCredits = volume
      volumeWithCredits.credits = try await existingCredits

      req.logger.debug(
        "editForm: rendering", metadata: ["volumeID": "\(volumeID)", "userID": "\(user.sub)"])

      return try await req.view.render(
        "volumes/edit",
        EditContext(
          volume: try LeafVolumeEditForm(
            volume: volumeWithCredits, session: session, userSub: sanitizedAssetUserID(user.sub),
            req: req,
            systemOptions: await systemOptions,
            publisherOptions: try await publisherOptions,
            studioOptions: try await studioOptions, licenseOptions: await licenseOptions,
            personOptions: try await personOptions,
            contributionTypeOptions: try await contributionTypeOptions,
            canAddContributionType: canCreateVocabularyValue(user.roles),
            propertyNameOptions: try await propertyNameOptions,
            canAddPropertyName: canCreateVocabularyValue(user.roles),
            tagOptions: tagOptions,
            canAddTag: canCreateVocabularyValue(user.roles),
            canCreateEntities: canCreateEntities(user.roles)),
          canUploadCover: canUploadCover(user.roles),
          submitError: nil,
          resubmitVersion: req.query[Int.self, at: "resubmit"],
          user: LeafUser(user),
          meta: await PageMeta.make(req)
        ))
    }
  }

  private struct EditInput: Content {
    let title: String
    let description: String
    let notes: String
    /// Comma-separated tag names from the tags field's hidden input - the same wire shape the
    /// licenses form uses. Absent (not empty) means "no change".
    let tags: String?
    /// Set when the page was opened from "Edit and resubmit" on a returned version.
    /// Read leniently: a tampered value falls back to the normal submit.
    let resubmitVersion: String?
  }

  private func renderEditFailure(
    req: Request, user: SessionUser, volumeID: String, session: EditSession,
    resubmitVersion: Int?, message: String
  ) async throws -> Response {
    if let editFailureRenderer { return try await editFailureRenderer(req, message) }
    // Surfaced inline (task 6.5) rather than a generic error page - most commonly the
    // unapproved-submission cap, but any 4xx from finalize-session lands here the same way.
    guard var volume = try await req.catalogAPI.fetchVolume(id: volumeID) else {
      req.logger.warning(
        "submitEdit: volume not found while re-rendering after failed finalize",
        metadata: ["volumeID": "\(volumeID)"])
      throw Abort(.notFound)
    }
    volume = await req.catalogAPI.resolveDeletedReferences(volume)
    async let systemOptions = req.catalogAPI.fetchSystemOptions()
    async let publisherOptions = ownPendingOptions("publisher", req, user) {
      try await req.catalogAPI.fetchPublisherOptions()
    }
    async let studioOptions = ownPendingOptions("studio", req, user) {
      try await req.catalogAPI.fetchStudioOptions()
    }
    async let licenseOptions = ownPendingOptions("license", req, user) {
      await fetchLicenseOptionsOrEmpty(req)
    }
    async let personOptions = ownPendingOptions("person", req, user) {
      try await req.catalogAPI.fetchPersonOptions()
    }
    async let contributionTypeOptions = req.catalogAPI.fetchVocabulary(
      type: "contribution-type", token: user.accessToken)
    async let propertyNameOptions = req.catalogAPI.fetchVocabulary(
      type: "property-name", token: user.accessToken)
    async let existingCredits = req.catalogAPI.fetchCredits(volumeID: volumeID)
    let tagOptions =
      (try? await req.catalogAPI.fetchVocabulary(
        type: "tag", token: user.accessToken)) ?? []

    var volumeWithCredits = volume
    volumeWithCredits.credits = try await existingCredits

    return try await req.view.render(
      "volumes/edit",
      EditContext(
        volume: try LeafVolumeEditForm(
          volume: volumeWithCredits, session: session,
          userSub: sanitizedAssetUserID(user.sub),
          req: req,
          systemOptions: await systemOptions,
          publisherOptions: try await publisherOptions,
          studioOptions: try await studioOptions, licenseOptions: await licenseOptions,
          personOptions: try await personOptions,
          contributionTypeOptions: try await contributionTypeOptions,
          canAddContributionType: canCreateVocabularyValue(user.roles),
          propertyNameOptions: try await propertyNameOptions,
          canAddPropertyName: canCreateVocabularyValue(user.roles),
          tagOptions: tagOptions,
          canAddTag: canCreateVocabularyValue(user.roles),
          canCreateEntities: canCreateEntities(user.roles)),
        canUploadCover: canUploadCover(user.roles),
        submitError: message,
        resubmitVersion: resubmitVersion,
        user: LeafUser(user),
        meta: await PageMeta.make(req)
      )
    ).encodeResponse(status: formErrorStatus, for: req)
  }

  /// Saves the form's current field values into the session (covers any edit not yet synced by
  /// the per-commit autosave calls - e.g. the browser's default blur-before-submit ordering is
  /// not something this app should rely on being awaited in time), then finalizes it. The
  /// session survives a failed finalize (cap reached, or any other error) so the user's
  /// in-progress edit isn't lost - only a successful finalize deletes it (finalize-session does
  /// that server-side on catalog-api's end).
  @Sendable
  func submitEdit(req: Request) async throws -> Response {
    try await withSpan("volume-submit-edit") { _ in
      guard let volumeID = req.parameters.get("volumeID") else {
        req.logger.warning("submitEdit: volumeID missing")
        throw Abort(.badRequest, reason: "No volume ID provided")
      }
      req.logger.debug("submitEdit: enter", metadata: ["volumeID": "\(volumeID)"])
      guard let user = await resolveUser(req), canEdit(user.roles) else {
        req.logger.warning("submitEdit: forbidden", metadata: ["volumeID": "\(volumeID)"])
        throw Abort(.forbidden)
      }
      let input = try req.content.decode(EditInput.self)
      let resubmitVersion = input.resubmitVersion.flatMap { Int($0) }

      guard
        var session = await req.editSessions.get(userID: user.sub, recordType: recordTypeVolume),
        session.recordId == volumeID
      else {
        req.logger.warning(
          "submitEdit: no in-flight session",
          metadata: ["volumeID": "\(volumeID)", "userID": "\(user.sub)"])
        throw Abort(.badRequest, reason: "No in-flight edit session for this volume")
      }
      let tagNames = input.tags.map { tags in
        tags.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
          .filter { !$0.isEmpty }
      }
      // The same limits as the autosaves: an over-long value is refused whole, with nothing
      // written. A volume that already holds one (it predates the limits) is only refused if
      // this form still sends it, and the message names the field to shorten.
      try req.enforce(
        WebLimits.fields(
          title: input.title, description: input.description, notes: input.notes, tags: tagNames))
      session.fields["title"] = .string(input.title)
      session.fields["description"] = .string(input.description)
      session.fields["notes"] = .string(input.notes)
      if let tagNames { session.fields["tags"] = .stringArray(tagNames) }
      session.updatedAt = Date()
      try await req.editSessions.save(session, for: user)

      let basePath = "\(req.basePath)/volumes/\(volumeID)"
      req.logger.debug(
        "submitEdit: finalizing", metadata: ["volumeID": "\(volumeID)", "userID": "\(user.sub)"])
      if let version = resubmitVersion {
        let outcome =
          await withTimeout(resubmitTimeout) {
            try await req.catalogAPI.submissionAction(
              .resubmit, type: "volume", recordID: volumeID, version: version,
              token: user.accessToken)
          } ?? .failed(.outcomeUnknown)
        switch outcome {
        case .signInRequired:
          return req.redirect(to: await PageMeta.make(req).loginURL)
        case .done:
          // catalog-api ends the session itself but only logs a failed delete, so a copy that
          // survives would be applied to the next resubmit of this volume.
          await req.editSessions.delete(userID: user.sub, recordType: recordTypeVolume)
          await req.forgetDraftList(for: user)
          await req.catalogAPI.forgetReviewQueueTotals(reviewer: user.sub)
          return req.redirect(to: "\(req.basePath)/my-submissions?type=volume")
        case .failed(let failure):
          let reason = failure == .stateChanged ? WithdrawFailure.alreadyResubmitted : failure
          return try await renderEditFailure(
            req: req, user: user, volumeID: volumeID, session: session,
            resubmitVersion: version,
            message: I18n.table(for: req)[reason.messageKey] ?? reason.messageKey)
        }
      }

      do {
        let result = try await req.catalogAPI.finalizeSession(
          id: volumeID, token: user.accessToken)
        switch result {
        case .applied:
          // Only .applied changes the live record - a .proposed submitter edit hasn't touched
          // it yet, so the cached volumes list is still accurate.
          req.logger.info(
            "submitEdit: finalize applied",
            metadata: ["volumeID": "\(volumeID)", "userID": "\(user.sub)"])
          await req.catalogAPI.invalidateEntityListCache(path: "/volumes")
          // Credits are contribution documents catalog-api applies right away on the editor
          // path; its own /contributions cache bust (catalog-api#298) only helps once this
          // app's cached copy is dropped too, or the Credits section re-renders stale.
          await req.catalogAPI.invalidateContributionsCache()
          return req.redirect(to: basePath)
        case .proposed:
          req.logger.info(
            "submitEdit: finalize proposed for review",
            metadata: ["volumeID": "\(volumeID)", "userID": "\(user.sub)"])
          return req.redirect(to: "\(basePath)?proposed=1")
        }
      } catch let error as CatalogAPIError {
        // The catch below re-renders the edit form rather than throwing, so neither
        // SentryMiddleware nor Vapor's error handling ever sees this failure - report and log it
        // here, or a finalize that 4xx/5xx'd (cap reached, cover promote rejected upstream)
        // vanishes without a trace server-side. The user-facing page stays unchanged.
        req.logger.error(
          "submitEdit: finalize-session failed for volume \(volumeID): \(error)")
        req.application.sentryReporter?.report(error, on: req.client)

        // Human-friendly banner copy - the raw API message is for the logs/Sentry above, not
        // for the person editing. The submission cap is the one failure that tells them
        // something they can act on, so its own message passes through.
        let friendlyError: String
        switch error.error {
        case "submission_cap_reached":
          friendlyError = error.message ?? "You have too many pending submissions."
        default:
          friendlyError =
            "We couldn't save your changes just now, and your work is still here - try again in a few minutes. If it keeps failing, please contact support and mention this page."
        }

        return try await renderEditFailure(
          req: req, user: user, volumeID: volumeID, session: session,
          resubmitVersion: resubmitVersion, message: friendlyError)
      }
    }
  }

  /// Per-field autosave (task 6.3) - merges whichever of title/description/notes are present
  /// into the session's `fields`, called by the edit page's inline commit handlers. A missing
  /// session (expired, or the user navigated away and back before this fired) 404s rather than
  /// silently recreating one, since re-seeding from live values here could clobber a
  /// browser-side edit already in flight. The exception is record `new`, which has no live
  /// values to clobber: its first autosave starts the session (see `autosaveTarget`).
  private struct AutosaveFieldsInput: Content {
    let title: String?
    let description: String?
    let notes: String?
    /// Full-replace tag-name list from the tags picker - same semantics the associations
    /// autosave uses for its id lists.
    let tags: [String]?
  }

  @Sendable
  func autosaveSessionFields(req: Request) async throws -> Response {
    try await withSpan("volume-autosave-session-fields") { _ in
      guard let volumeID = req.parameters.get("volumeID") else {
        req.logger.warning("autosaveSessionFields: volumeID missing")
        throw Abort(.badRequest)
      }
      req.logger.debug(
        "autosaveSessionFields: enter", metadata: ["volumeID": "\(volumeID)"])
      guard let user = await resolveUser(req), canEdit(user.roles) else {
        req.logger.warning(
          "autosaveSessionFields: forbidden", metadata: ["volumeID": "\(volumeID)"])
        throw Abort(.forbidden)
      }
      let stored = await req.editSessions.get(userID: user.sub, recordType: recordTypeVolume)
      guard var session = autosaveTarget(stored: stored, volumeID: volumeID, now: Date()) else {
        req.logger.warning(
          "autosaveSessionFields: no matching session",
          metadata: ["volumeID": "\(volumeID)", "userID": "\(user.sub)"])
        throw Abort(.notFound)
      }
      try await attachDraftToFirstSave(req: req, user: user, stored: stored, session: &session)

      let input = try req.content.decode(AutosaveFieldsInput.self)
      try req.enforce(
        WebLimits.fields(
          title: input.title, description: input.description, notes: input.notes, tags: input.tags))
      if let title = input.title { session.fields["title"] = .string(title) }
      if let description = input.description {
        session.fields["description"] = .string(description)
      }
      if let notes = input.notes { session.fields["notes"] = .string(notes) }
      if let tags = input.tags {
        session.fields["tags"] = .stringArray(tags.filter { !$0.isEmpty })
      }
      session.updatedAt = Date()
      try await req.editSessions.save(session, for: user)

      return Response(status: .noContent)
    }
  }

  /// Publisher/studio linking (task 7.2) - each add/remove click sends the *full* resulting id
  /// list, same full-replace semantics `PATCH /volumes/:id` itself uses for these fields, so
  /// this never needs to diff against what's already in the session.
  private struct AutosaveAssociationsInput: Content {
    let systemIds: [String]?
    let publisherIds: [String]?
    let studioIds: [String]?
    let licenseIds: [String]?
  }

  @Sendable
  func autosaveSessionAssociations(req: Request) async throws -> Response {
    try await withSpan("volume-autosave-session-associations") { _ in
      guard let volumeID = req.parameters.get("volumeID") else {
        req.logger.warning("autosaveSessionAssociations: volumeID missing")
        throw Abort(.badRequest)
      }
      req.logger.debug(
        "autosaveSessionAssociations: enter", metadata: ["volumeID": "\(volumeID)"])
      guard let user = await resolveUser(req), canEdit(user.roles) else {
        req.logger.warning(
          "autosaveSessionAssociations: forbidden", metadata: ["volumeID": "\(volumeID)"])
        throw Abort(.forbidden)
      }
      let stored = await req.editSessions.get(userID: user.sub, recordType: recordTypeVolume)
      guard var session = autosaveTarget(stored: stored, volumeID: volumeID, now: Date()) else {
        req.logger.warning(
          "autosaveSessionAssociations: no matching session",
          metadata: ["volumeID": "\(volumeID)", "userID": "\(user.sub)"])
        throw Abort(.notFound)
      }
      try await attachDraftToFirstSave(req: req, user: user, stored: stored, session: &session)

      let input = try req.content.decode(AutosaveAssociationsInput.self)
      try req.enforce(
        WebLimits.associations([
          input.systemIds, input.publisherIds, input.studioIds, input.licenseIds,
        ]))
      if let systemIds = input.systemIds { session.fields["systemIds"] = .stringArray(systemIds) }
      if let publisherIds = input.publisherIds {
        session.fields["publisherIds"] = .stringArray(publisherIds)
      }
      if let studioIds = input.studioIds { session.fields["studioIds"] = .stringArray(studioIds) }
      if let licenseIds = input.licenseIds {
        session.fields["licenseIds"] = .stringArray(licenseIds)
      }
      session.updatedAt = Date()
      try await req.editSessions.save(session, for: user)

      return Response(status: .noContent)
    }
  }

  /// Contributor credits linking (task 8.2) - same full-replace semantics as
  /// `autosaveSessionAssociations`: each add/remove in the contributor dialog sends the
  /// *complete* resulting credit list, stored as an object array keyed `personId`/
  /// `contributionType` (matching what `LeafVolumeEditForm.init` reads back via
  /// `objectArrayField("credits")`).
  private struct AutosaveCreditsInput: Content {
    struct Credit: Content {
      let personId: String
      let contributionType: String
    }
    let credits: [Credit]
  }

  @Sendable
  func autosaveSessionCredits(req: Request) async throws -> Response {
    try await withSpan("volume-autosave-session-credits") { _ in
      guard let volumeID = req.parameters.get("volumeID") else {
        req.logger.warning("autosaveSessionCredits: volumeID missing")
        throw Abort(.badRequest)
      }
      req.logger.debug(
        "autosaveSessionCredits: enter", metadata: ["volumeID": "\(volumeID)"])
      guard let user = await resolveUser(req), canEdit(user.roles) else {
        req.logger.warning(
          "autosaveSessionCredits: forbidden", metadata: ["volumeID": "\(volumeID)"])
        throw Abort(.forbidden)
      }
      let stored = await req.editSessions.get(userID: user.sub, recordType: recordTypeVolume)
      guard var session = autosaveTarget(stored: stored, volumeID: volumeID, now: Date()) else {
        req.logger.warning(
          "autosaveSessionCredits: no matching session",
          metadata: ["volumeID": "\(volumeID)", "userID": "\(user.sub)"])
        throw Abort(.notFound)
      }
      try await attachDraftToFirstSave(req: req, user: user, stored: stored, session: &session)

      let input = try req.content.decode(AutosaveCreditsInput.self)
      try req.enforce(WebLimits.credits(count: input.credits.count))
      session.fields["credits"] = .objectArray(
        input.credits.map { ["personId": $0.personId, "contributionType": $0.contributionType] })
      session.updatedAt = Date()
      try await req.editSessions.save(session, for: user)

      return Response(status: .noContent)
    }
  }

  /// Free-form property linking (task 9.2) - same full-replace semantics as
  /// `autosaveSessionCredits`, stored as an object array keyed `name`/`value`/`kind` (matching what
  /// `LeafVolumeEditForm.init` reads back via `objectArrayField("properties")`).
  struct AutosaveProperty: Content {
    let name: String
    let value: String
    let kind: String?

    /// Finalize replaces the whole list, so an entry without `kind` erases the stored one.
    var sessionEntry: [String: String] {
      ["name": name, "value": value, "kind": kind ?? "string"]
    }
  }

  private struct AutosavePropertiesInput: Content {
    let properties: [AutosaveProperty]
  }

  @Sendable
  func autosaveSessionProperties(req: Request) async throws -> Response {
    try await withSpan("volume-autosave-session-properties") { _ in
      guard let volumeID = req.parameters.get("volumeID") else {
        req.logger.warning("autosaveSessionProperties: volumeID missing")
        throw Abort(.badRequest)
      }
      req.logger.debug(
        "autosaveSessionProperties: enter", metadata: ["volumeID": "\(volumeID)"])
      guard let user = await resolveUser(req), canEdit(user.roles) else {
        req.logger.warning(
          "autosaveSessionProperties: forbidden", metadata: ["volumeID": "\(volumeID)"])
        throw Abort(.forbidden)
      }
      let stored = await req.editSessions.get(userID: user.sub, recordType: recordTypeVolume)
      guard var session = autosaveTarget(stored: stored, volumeID: volumeID, now: Date()) else {
        req.logger.warning(
          "autosaveSessionProperties: no matching session",
          metadata: ["volumeID": "\(volumeID)", "userID": "\(user.sub)"])
        throw Abort(.notFound)
      }
      try await attachDraftToFirstSave(req: req, user: user, stored: stored, session: &session)

      let input = try req.content.decode(AutosavePropertiesInput.self)
      try req.enforce(WebLimits.properties(input.properties.map { ($0.name, $0.value) }))
      session.fields["properties"] = .objectArray(
        input.properties.map(\.sessionEntry))
      session.updatedAt = Date()
      try await req.editSessions.save(session, for: user)

      return Response(status: .noContent)
    }
  }

  /// Sample-image staging (task 11.2) - the browser uploads each new file directly to
  /// assets-web (`sample-staged/<userSub>-<n>`, same reasoning as cover staging: assets-web's
  /// auth only accepts browser-originated requests), then calls this with the *full* resulting
  /// staged-id list, same full-replace semantics as the other pickers. Written to `sampleAssetIds`
  /// directly (not `fields`) - it's part of `EditSession`'s own top-level schema, matching
  /// `stagedCoverAssetId`, not a `patchVolumeRequest`-shaped field.
  private struct AutosaveSamplesInput: Content {
    let sampleAssetIds: [String]
  }

  @Sendable
  func autosaveSessionSamples(req: Request) async throws -> Response {
    try await withSpan("volume-autosave-session-samples") { _ in
      guard let volumeID = req.parameters.get("volumeID") else {
        req.logger.warning("autosaveSessionSamples: volumeID missing")
        throw Abort(.badRequest)
      }
      req.logger.debug(
        "autosaveSessionSamples: enter", metadata: ["volumeID": "\(volumeID)"])
      guard let user = await resolveUser(req), canEdit(user.roles) else {
        req.logger.warning(
          "autosaveSessionSamples: forbidden", metadata: ["volumeID": "\(volumeID)"])
        throw Abort(.forbidden)
      }
      let stored = await req.editSessions.get(userID: user.sub, recordType: recordTypeVolume)
      guard var session = autosaveTarget(stored: stored, volumeID: volumeID, now: Date()) else {
        req.logger.warning(
          "autosaveSessionSamples: no matching session",
          metadata: ["volumeID": "\(volumeID)", "userID": "\(user.sub)"])
        throw Abort(.notFound)
      }
      try await attachDraftToFirstSave(req: req, user: user, stored: stored, session: &session)

      let input = try req.content.decode(AutosaveSamplesInput.self)
      let owner = sanitizedAssetUserID(user.sub)
      guard input.sampleAssetIds.count <= maxStagedSamples,
        input.sampleAssetIds.allSatisfy({ isOwnedStagedID($0, owner: owner, allowBare: false) })
      else {
        req.logger.warning(
          "autosaveSessionSamples: rejected sample ids",
          metadata: ["volumeID": "\(volumeID)", "userID": "\(user.sub)"])
        throw Abort(.badRequest)
      }
      session.sampleAssetIds = input.sampleAssetIds
      session.updatedAt = Date()
      try await req.editSessions.save(session, for: user)
      req.logger.info(
        "autosaveSessionSamples: samples updated",
        metadata: [
          "volumeID": "\(volumeID)",
          "userID": "\(user.sub)",
          "count": "\(input.sampleAssetIds.count)",
        ])

      return Response(status: .noContent)
    }
  }

  /// Records that a cover was staged to `cover-staged/<sub>` on assets-web (the upload itself
  /// happens browser-direct, per task 6.4 - see `edit.leaf`'s script) - this just updates the
  /// session pointer so finalize/discard know a staged file exists.
  private struct SetStagedCoverInput: Content {
    let assetId: String
  }

  @Sendable
  func setSessionStagedCover(req: Request) async throws -> Response {
    try await withSpan("volume-set-session-staged-cover") { _ in
      guard let volumeID = req.parameters.get("volumeID") else {
        req.logger.warning("setSessionStagedCover: volumeID missing")
        throw Abort(.badRequest)
      }
      req.logger.debug(
        "setSessionStagedCover: enter", metadata: ["volumeID": "\(volumeID)"])
      // A new volume's cover is part of the create, so every write role may stage one; changing
      // an existing volume's cover stays editor/admin only.
      guard let user = await resolveUser(req),
        volumeID == newVolumeRecordID ? canEdit(user.roles) : canUploadCover(user.roles)
      else {
        req.logger.warning(
          "setSessionStagedCover: forbidden", metadata: ["volumeID": "\(volumeID)"])
        throw Abort(.forbidden)
      }
      let stored = await req.editSessions.get(userID: user.sub, recordType: recordTypeVolume)
      guard var session = autosaveTarget(stored: stored, volumeID: volumeID, now: Date()) else {
        req.logger.warning(
          "setSessionStagedCover: no matching session",
          metadata: ["volumeID": "\(volumeID)", "userID": "\(user.sub)"])
        throw Abort(.notFound)
      }
      try await attachDraftToFirstSave(req: req, user: user, stored: stored, session: &session)

      let input = try req.content.decode(SetStagedCoverInput.self)
      guard
        input.assetId.isEmpty
          || isOwnedStagedID(
            input.assetId, owner: sanitizedAssetUserID(user.sub), allowBare: true)
      else {
        req.logger.warning(
          "setSessionStagedCover: rejected cover id",
          metadata: ["volumeID": "\(volumeID)", "userID": "\(user.sub)"])
        throw Abort(.badRequest)
      }
      session.stagedCoverAssetId = input.assetId.isEmpty ? nil : input.assetId
      session.updatedAt = Date()
      try await req.editSessions.save(session, for: user)
      req.logger.info(
        "setSessionStagedCover: staged cover recorded",
        metadata: [
          "volumeID": "\(volumeID)",
          "userID": "\(user.sub)",
          "action": "\(input.assetId.isEmpty ? "cleared" : "set")",
        ])

      return Response(status: .noContent)
    }
  }

  /// A `GET` to the discard URL (a typed or bookmarked address, a reload after the redirect) changes
  /// nothing: it goes back to the form the draft belongs to. Discarding is a `POST`.
  @Sendable
  func discardSessionPage(req: Request) async throws -> Response {
    guard let volumeID = req.parameters.get("volumeID") else { throw Abort(.badRequest) }
    let target =
      volumeID == newVolumeRecordID
      ? "\(req.basePath)/volumes/new" : "\(req.basePath)/volumes/\(volumeID)/edit"
    // The id is the decoded path segment, so it can carry anything; only a same-site path may
    // reach the Location header.
    return req.redirect(to: sameSitePath(target, fallback: "\(req.basePath)/browse"))
  }

  /// Discards the caller's in-flight volume edit session, wherever it points - used both by
  /// "Discard changes" on the edit page itself (redirects back to this volume's detail page)
  /// and by the continue-or-discard prompt's "discard and edit this instead" (redirects back to
  /// *this* volume's edit page, which will then start a fresh session there). Reclaiming a
  /// staged cover is done browser-side before this form submits (see `edit.leaf`/
  /// `edit-session-conflict.leaf`) - assets-web's own auth only accepts browser-originated
  /// requests, not this app's server-to-server calls (see assets-web's AGENTS.md).
  private struct DiscardInput: Content {
    let redirect: String
  }

  @Sendable
  func discardSession(req: Request) async throws -> Response {
    try await withSpan("volume-discard-session") { _ in
      guard let volumeID = req.parameters.get("volumeID") else {
        req.logger.warning("discardSession: volumeID missing")
        throw Abort(.badRequest)
      }
      guard let user = await resolveUser(req), canEdit(user.roles) else {
        req.logger.warning(
          "discardSession: forbidden",
          metadata: ["volumeID": "\(volumeID)"])
        throw Abort(.forbidden)
      }

      let input = try req.content.decode(DiscardInput.self)

      let target = sameSitePath(input.redirect, fallback: "\(req.basePath)/volumes/\(volumeID)")
      let discarded = await req.editSessions.get(userID: user.sub, recordType: recordTypeVolume)
      await req.editSessions.delete(userID: user.sub, recordType: recordTypeVolume)
      // The session goes first, then its slot. If the release fails the draft stays listed on
      // My submissions, where it can be discarded again.
      if let draftID = discarded?.reservationId {
        await req.catalogAPI.releaseVolumeDraft(id: draftID, token: user.accessToken)
        await req.forgetDraftList(for: user)
      }
      req.logger.info(
        "discardSession: session discarded",
        metadata: ["userID": "\(user.sub)", "redirect": "\(target)"])

      return req.redirect(to: target)
    }
  }

  /// `mode` distinguishes "accept every changed field" (the Accept All button, no `fields` sent)
  /// from "accept only the checked fields" (the Accept Selected button) - without it, a subset
  /// submission where the reviewer unchecked every box would arrive as an absent `fields` key,
  /// indistinguishable from "accept all" and silently applying fields the reviewer meant to
  /// reject. With `mode`, that case instead sends an explicit empty array, which catalog-api
  /// treats as "reject everything" - the safe direction for an ambiguous submission.
  private struct AcceptInput: Content {
    let mode: String
    let fields: [String]?
  }

  @Sendable
  func acceptVersionReview(req: Request) async throws -> Response {
    try await withSpan("volume-accept-version-review") { _ in
      guard let volumeID = req.parameters.get("volumeID"),
        let versionParam = req.parameters.get("version"), let version = Int(versionParam)
      else {
        req.logger.warning(
          "acceptVersionReview: bad parameters",
          metadata: ["volumeID": "\(req.parameters.get("volumeID") ?? "")"])
        throw Abort(.badRequest)
      }
      req.logger.debug(
        "acceptVersionReview: enter",
        metadata: ["volumeID": "\(volumeID)", "version": "\(version)"])
      guard let user = await resolveUser(req), canReview(user.roles) else {
        req.logger.warning(
          "acceptVersionReview: forbidden",
          metadata: ["volumeID": "\(volumeID)", "version": "\(version)"])
        throw Abort(.forbidden)
      }
      let input = try req.content.decode(AcceptInput.self)
      let fields: [String]? = input.mode == "all" ? nil : (input.fields ?? [])

      let result = try await req.catalogAPI.acceptVolumeVersion(
        volumeID: volumeID, version: version, token: user.accessToken, fields: fields)
      await req.catalogAPI.invalidateEntityListCache(path: "/volumes")
      req.logger.info(
        "acceptVersionReview: accepted",
        metadata: [
          "volumeID": "\(volumeID)",
          "version": "\(version)",
          "userID": "\(user.sub)",
          "mode": "\(input.mode)",
          "conflictCount": "\(result.conflicts?.count ?? 0)",
        ])

      var redirectPath = "\(req.basePath)/volumes/\(volumeID)"
      if let conflicts = result.conflicts, !conflicts.isEmpty {
        redirectPath += "?conflicts=\(conflicts.joined(separator: ","))"
      }

      return req.redirect(to: redirectPath)
    }
  }

  private struct RejectInput: Content {
    let note: String?
  }

  @Sendable
  func rejectVersionReview(req: Request) async throws -> Response {
    try await withSpan("volume-reject-version-review") { _ in
      guard let volumeID = req.parameters.get("volumeID"),
        let versionParam = req.parameters.get("version"), let version = Int(versionParam)
      else {
        req.logger.warning(
          "rejectVersionReview: bad parameters",
          metadata: ["volumeID": "\(req.parameters.get("volumeID") ?? "")"])
        throw Abort(.badRequest)
      }
      req.logger.debug(
        "rejectVersionReview: enter",
        metadata: ["volumeID": "\(volumeID)", "version": "\(version)"])
      guard let user = await resolveUser(req), canReview(user.roles) else {
        req.logger.warning(
          "rejectVersionReview: forbidden",
          metadata: ["volumeID": "\(volumeID)", "version": "\(version)"])
        throw Abort(.forbidden)
      }
      let input = try req.content.decode(RejectInput.self)

      _ = try await req.catalogAPI.rejectVolumeVersion(
        volumeID: volumeID, version: version, token: user.accessToken, note: input.note)
      req.logger.info(
        "rejectVersionReview: rejected",
        metadata: ["volumeID": "\(volumeID)", "version": "\(version)", "userID": "\(user.sub)"])

      return req.redirect(to: "\(req.basePath)/volumes/\(volumeID)")
    }
  }

  /// Case-insensitive substring match against `nameOf` a browse page's search query - the same
  /// in-memory filtering the existing volume browse page uses (these collections are small
  /// enough that no dedicated search endpoint is needed).
  private func filterByName<T>(_ items: [T], query: String?, nameOf: (T) -> String) -> [T] {
    guard let q = query, !q.isEmpty else { return items }
    let needle = q.lowercased()
    return items.filter { nameOf($0).lowercased().contains(needle) }
  }

  private static let inlineCreatableEntityTypes:
    [String: (path: String, fields: [EntityFieldSpec])] = [
      "publisher": (path: "/publishers", fields: publisherFields),
      "studio": (path: "/studios", fields: studioFields),
      "person": (path: "/persons", fields: personFields),
      "license": (path: "/licenses", fields: licenseFields),
    ]

  private struct CreateEntityInlineInput: Content {
    let entityType: String
    let fields: [String: String]
  }

  private struct CreateEntityInlineOutput: Content {
    let id: String
    let name: String
  }

  private struct CreateEntityInlineError: Content {
    let message: String
  }

  /// A picker's published options plus the caller's own pending records of `type`.
  private func ownPendingOptions(
    _ type: String, _ req: Request, _ user: SessionUser,
    published: () async throws -> [(id: String, name: String)]
  ) async rethrows -> [(id: String, name: String)] {
    try await NewVolumePickers.withOwnPending(
      type: type, req: req, token: user.accessToken, published: published)
  }

  /// The license picker's options; an outage leaves the picker empty rather than failing the page.
  private func fetchLicenseOptionsOrEmpty(_ req: Request) async -> [(id: String, name: String)] {
    do {
      return try await req.catalogAPI.fetchLicenseOptions()
    } catch {
      req.logger.warning("edit form: license options unavailable", metadata: ["error": "\(error)"])
      return []
    }
  }

  /// Creates a publisher/studio/person/license from the volume edit page's pickers (a license's
  /// popup name is sent as its `title`). Every write role may
  /// (add-web-volume-submission design.md section 6); a submitter's record is held for review and
  /// catalog-api answers `202 {id}`, which `createEntity(acceptPending:)` reads. Reuses
  /// `createEntity`/`invalidateEntityListCache`, the same calls the standalone create pages make.
  @Sendable
  func createEntityInline(req: Request) async throws -> Response {
    try await withSpan("volume-create-entity-inline") { _ in
      guard req.parameters.get("volumeID") != nil else {
        throw Abort(.badRequest, reason: "volumeID is missing")
      }
      guard let user = await resolveUser(req), canCreateEntities(user.roles) else {
        throw Abort(.forbidden)
      }

      let input = try req.content.decode(CreateEntityInlineInput.self)
      guard let entity = Self.inlineCreatableEntityTypes[input.entityType] else {
        throw Abort(.badRequest, reason: "Unknown entityType")
      }
      let known = Set(entity.fields.map(\.key))
      var filtered = input.fields.filter { known.contains($0.key) }
      // The popup's name box is a license's title.
      if input.entityType == "license", let title = input.fields["name"] {
        filtered["title"] = title
      }
      let nameKey = input.entityType == "license" ? "title" : "name"
      guard let name = filtered[nameKey], !name.isEmpty else {
        throw Abort(.badRequest, reason: "name is required")
      }

      do {
        let id = try await req.catalogAPI.createEntity(
          path: entity.path, token: user.accessToken, fields: filtered, acceptPending: true)
        await req.catalogAPI.invalidateEntityListCache(path: entity.path)
        req.logger.info(
          "createEntityInline: created",
          metadata: ["entityType": "\(input.entityType)", "id": "\(id)"])
        return try await CreateEntityInlineOutput(id: id, name: name)
          .encodeResponse(status: .created, for: req)
      } catch let error as Abort {
        // catalog-api's own error message isn't preserved past `createEntity`'s generic
        // Abort(status, reason:) - a 409 (duplicate name) is the one case the popup's spec
        // requires distinguishing from a generic failure (task 8.4).
        let message =
          error.status == .conflict
          ? "That name is already in use."
          : "Unable to create that record. Try again."
        return try await CreateEntityInlineError(message: message)
          .encodeResponse(status: formErrorStatus, for: req)
      }
    }
  }
}
