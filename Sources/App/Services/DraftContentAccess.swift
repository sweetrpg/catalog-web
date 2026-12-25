import Vapor

/// Whether a draft's saved content still exists (add-web-volume-submission, task 3.4e). The
/// reservation lives in catalog-api and the content in the edit-session store, so the content can
/// vanish while the reservation stays.
enum DraftContent: Equatable {
  /// Nothing to lose yet, or the content is there.
  case kept
  /// A saved draft whose content is gone.
  case lost
  /// The edit-session store did not answer, so nothing can be said about the content.
  case unknown
}

extension Request {
  /// The state of `draft`'s content for `user`, the draft's owner. Only a live draft that was
  /// saved at least once can be lost: a reservation with no save has no content, and an empty
  /// form is the right start. The session is looked up by the draft's own record ("new" or the
  /// volume) and must hold this reservation. An unreachable store reads as `unknown`, never as
  /// lost, because the store failing says nothing about the draft.
  func draftContent(_ draft: VolumeDraft, user: SessionUser) async -> DraftContent {
    guard !draft.expired, draft.lastSavedAt != nil else { return .kept }
    // No session store at all (not configured here): the content cannot be read, so it cannot
    // be called lost. Asking an unconfigured store to PING would fail the request.
    guard application.memoryEditSessions != nil || application.editSessionRedisConfigured else {
      return .unknown
    }
    // A store found down is remembered briefly so each page does not wait on it again, not even
    // on the read.
    let downKey = "catalog:edit-session-down"
    let down: Bool? = await cacheService.get(downKey)
    if down != nil { return .unknown }
    if let session = await editSessions.get(userID: user.sub, recordType: recordTypeVolume),
      session.recordId == draft.recordId, session.reservationId == draft.id
    {
      return .kept
    }
    if await editSessions.isReachable() { return .lost }
    await cacheService.set(downKey, value: true, ttlSeconds: 30)
    return .unknown
  }

  /// The caller's lost drafts among `drafts`, and whether any draft's state could not be told.
  func lostDrafts(_ drafts: [VolumeDraft], user: SessionUser) async -> (
    ids: Set<String>, unknown: Bool
  ) {
    var ids = Set<String>()
    var unknown = false
    for draft in drafts {
      switch await draftContent(draft, user: user) {
      case .kept: break
      case .lost: ids.insert(draft.id)
      case .unknown: unknown = true
      }
    }
    return (ids, unknown)
  }

  /// The caller's saved draft of `recordID` ("new" or a volume) whose content is gone, if any.
  /// Only a submitter holds a draft; an editor, an unreadable list, or an unreachable store is
  /// `nil`, so the form opens as before.
  func lostDraft(recordID: String, user: SessionUser) async -> VolumeDraft? {
    guard !canReview(user.roles), let drafts = await volumeDrafts(for: user) else { return nil }
    guard let draft = drafts.first(where: { $0.recordId == recordID }) else { return nil }
    return await draftContent(draft, user: user) == .lost ? draft : nil
  }

  /// The page that tells the caller their draft was lost, in place of the form.
  func draftLostView(_ draft: VolumeDraft, user: SessionUser, meta: PageMeta) async throws
    -> View
  {
    let entry =
      draft.recordId == newVolumeRecordID
      ? "\(basePath)/volumes/new" : "\(basePath)/volumes/\(draft.recordId)/edit"
    let context = DraftLostContext(
      discardURL: "\(basePath)/my-submissions/drafts/\(draft.id)/discard", returnTo: entry,
      myURL: "\(basePath)/my-submissions?type=volume", user: LeafUser(user), meta: meta)
    return try await view.render("volumes/draft-lost", context)
  }

  func draftLostResponse(_ draft: VolumeDraft, user: SessionUser, meta: PageMeta) async throws
    -> Response
  {
    try await draftLostView(draft, user: user, meta: meta).encodeResponse(for: self)
  }
}

/// Thrown where a session would start over a saved draft whose content is gone.
struct DraftLostStop: Error {
  let draft: VolumeDraft
}
