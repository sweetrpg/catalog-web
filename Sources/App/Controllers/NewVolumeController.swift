import Foundation
import Tracing
import Vapor

/// The record ID the edit session uses for a volume that has not been created yet.
let newVolumeRecordID = "new"

/// The session an autosave for `volumeID` writes into. The new-volume page never writes a
/// session on load, so the first autosave for record `new` starts it; any other record needs
/// its session to exist already, and a session for a different record is never reused.
///
/// Two first autosaves in quick succession both read "no session" and both write; the later
/// write replaces the earlier one's field. The autosave script sends one field per `change`
/// event and the form fires them as the user leaves each control, so the window is small and
/// the lost value is re-sent on the next change or on submit. A fix needs an atomic
/// create-if-absent in the store (`SET NX`), which is not worth a store change for this.
func autosaveTarget(stored: EditSession?, volumeID: String, now: Date) -> EditSession? {
  if let stored { return stored.recordId == volumeID ? stored : nil }
  guard volumeID == newVolumeRecordID else { return nil }
  return EditSession(
    recordId: newVolumeRecordID, fields: [:], stagedCoverAssetId: nil, sampleAssetIds: nil,
    createdAt: now, updatedAt: now)
}

/// Whether drafts can be saved: the store is configured and `probe` reaches it. `probe` is not
/// called when the store is not configured.
func sessionStoreAvailable(configured: Bool, probe: () async -> Bool) async -> Bool {
  guard configured else { return false }
  return await probe()
}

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

      let (session, available) = await loadNewSession(req: req, userSub: user.sub)
      if let session, session.recordId != newVolumeRecordID {
        return try await renderConflict(req: req, user: user, other: session, meta: meta)
      }

      let pickers = await NewVolumePickers.make(req: req, session: session, roles: user.roles)
      let editors = await NewVolumeEditors.make(req: req, session: session, user: user)
      let view = try await req.view.render(
        "volumes/new",
        NewVolumeContext(
          title: session?.stringField("title") ?? "",
          description: session?.stringField("description") ?? "",
          notes: session?.stringField("notes") ?? "",
          titleError: false,
          reviewed: !canReview(user.roles),
          sessionAvailable: available,
          pickers: pickers.pickers,
          popups: pickers.popups,
          canCreateEntities: pickers.popupsEnabled && available,
          editors: editors,
          user: LeafUser(user),
          meta: meta))
      return try await view.encodeResponse(for: req)
    }
  }

  /// Returns the caller's existing session, if any, and whether the store is usable (configured
  /// and answering a PING; `get` alone can't tell, since it fails open). Never writes: opening
  /// the page must not leave an empty `new` session that blocks editing any volume. The first
  /// autosave creates it (`autosaveSessionFields`). A session for another record is returned
  /// as-is so the caller can offer continue-or-discard.
  private func loadNewSession(req: Request, userSub: String) async -> (EditSession?, Bool) {
    let available = await sessionStoreAvailable(
      configured: req.application.editSessionRedisConfigured
    ) { await req.editSessions.isReachable() }
    guard available else { return (nil, false) }
    let existing = await req.editSessions.get(userID: userSub, recordType: recordTypeVolume)
    return (existing, true)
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
  /// The system, publisher, studio and license pickers, and the create popups behind them.
  var pickers: [LeafEntityPicker] = []
  var popups: [LeafEntityCreatePopupConfig] = []
  var canCreateEntities = false
  /// The tags picker, credits dialog and properties editor.
  var editors = NewVolumeEditors()
  let user: LeafUser
  let meta: PageMeta
}
