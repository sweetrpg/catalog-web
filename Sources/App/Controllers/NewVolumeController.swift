import Foundation
import Tracing
import Vapor

/// The record ID the edit session uses for a volume that has not been created yet.
let newVolumeRecordID = "new"

/// The new-volume page (add-web-volume-submission, 3.1). Every write role reaches it; only a
/// signed-in `editor`/`admin` publishes at once, so a `submitter` is told the volume is reviewed.
/// Entered values autosave into the volume edit session with record ID `new`.
struct NewVolumeController: RouteCollection {
  func boot(routes: RoutesBuilder) throws {
    routes.get("volumes", "new", use: newVolumeForm)
  }

  @Sendable
  func newVolumeForm(req: Request) async throws -> Response {
    try await withSpan("volume-new-form") { _ in
      let meta = await PageMeta.make(req)
      guard let user = await req.currentUser else {
        return req.redirect(to: meta.loginURL)
      }
      guard canEdit(user.roles) else { throw Abort(.forbidden) }

      let (session, available) = await loadOrStartNewSession(req: req, userSub: user.sub)
      if let session, session.recordId != newVolumeRecordID {
        return try await renderConflict(req: req, user: user, other: session, meta: meta)
      }

      let view = try await req.view.render(
        "volumes/new",
        NewVolumeContext(
          title: session?.stringField("title") ?? "",
          description: session?.stringField("description") ?? "",
          notes: session?.stringField("notes") ?? "",
          titleError: false,
          reviewed: !canReview(user.roles),
          sessionAvailable: available,
          user: LeafUser(user),
          meta: meta))
      return try await view.encodeResponse(for: req)
    }
  }

  /// Returns the caller's session (resumed or new) and whether the store is usable. A session
  /// for another record is returned as-is so the caller can offer continue-or-discard; nothing
  /// is discarded here. An unreachable store yields `(nil, false)`: the form still renders.
  private func loadOrStartNewSession(req: Request, userSub: String) async -> (EditSession?, Bool) {
    guard req.application.editSessionRedisConfigured else { return (nil, false) }
    if let existing = await req.editSessions.get(userID: userSub, recordType: recordTypeVolume) {
      return (existing, true)
    }
    let now = Date()
    let fresh = EditSession(
      recordId: newVolumeRecordID, fields: [:], stagedCoverAssetId: nil, sampleAssetIds: nil,
      createdAt: now, updatedAt: now)
    do {
      try await req.editSessions.set(userID: userSub, recordType: recordTypeVolume, session: fresh)
      return (fresh, true)
    } catch {
      req.logger.warning("newVolumeForm: session store unavailable: \(error)")
      return (nil, false)
    }
  }

  private func renderConflict(
    req: Request, user: SessionUser, other: EditSession, meta: PageMeta
  ) async throws -> Response {
    let otherTitle = (try? await req.catalogAPI.fetchVolume(id: other.recordId))?.title
    let table = I18n.table(for: req)
    let view = try await req.view.render(
      "edit-session-conflict",
      EditSessionConflictContext(
        volumeID: newVolumeRecordID,
        volumeTitle: table["volume_new.conflict_title"] ?? "a new volume",
        otherVolumeID: other.recordId,
        otherVolumeTitle: otherTitle ?? table["volume_new.conflict_other"] ?? "another volume",
        otherStagedCoverPath: other.stagedCoverAssetId.map { "asset/cover-staged/\($0)" } ?? "",
        user: LeafUser(user), meta: meta))
    return try await view.encodeResponse(for: req)
  }
}

struct NewVolumeContext: Content {
  let title: String
  let description: String
  let notes: String
  let titleError: Bool
  /// `true` for a `submitter`: the volume waits for review instead of publishing.
  let reviewed: Bool
  /// `false` when the session store is unreachable: the form renders, autosave is off.
  let sessionAvailable: Bool
  let user: LeafUser
  let meta: PageMeta
}
