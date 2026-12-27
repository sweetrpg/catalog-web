import Foundation
import Tracing
import Vapor

/// "My submissions" (add-web-volume-submission, task 3.4): the caller's slots in use against their
/// limits, their open and decided submissions of one type, and their volume drafts. Each section
/// loads on its own, so one failed call leaves the rest of the page usable; the page is never
/// answered with an error status the ingress would replace.
struct MySubmissionsController: RouteCollection {
  private static let pageSize = 50

  /// The signed-in visitor; tests supply their own.
  var resolveUser: @Sendable (Request) async -> SessionUser? = { await $0.currentUser }
  /// How long the page waits on its open-submissions list; tests on a busy runner lengthen it.
  var sectionTimeout: Duration = .seconds(3)
  /// How long a withdraw may take before its outcome is reported as unknown.
  var withdrawTimeout: Duration = .seconds(10)
  /// How long the post-pull-back liveness read may take before the user stays on the list.
  var livenessTimeout: Duration = .seconds(3)

  func boot(routes: RoutesBuilder) throws {
    routes.get("my-submissions", use: show)
    routes.post("my-submissions", "drafts", ":draftID", "discard", use: discardDraft)
    routes.post("my-submissions", "drafts", ":draftID", "keep", use: keepDraft)
    routes.get("my-submissions", ":type", ":recordID", ":version", "outcome", use: outcome)
    routes.post("my-submissions", ":type", ":recordID", ":version", "withdraw") {
      try await act(.withdraw, req: $0)
    }
    routes.post("my-submissions", ":type", ":recordID", ":version", "pull-back") {
      try await act(.pullBack, req: $0)
    }
    routes.get("my-submissions", ":type", ":recordID", ":version", "revise") {
      try await revise($0, submitting: false)
    }
    routes.post("my-submissions", ":type", ":recordID", ":version", "revise") {
      try await revise($0, submitting: true)
    }
    routes.post("my-submissions", ":type", ":recordID", ":version", "resubmit") {
      try await act(.resubmit, req: $0)
    }
  }

  @Sendable
  func show(req: Request) async throws -> Response {
    try await withSpan("my-submissions") { _ in
      let meta = await PageMeta.make(req)
      guard let user = await resolveUser(req) else { return req.redirect(to: meta.loginURL) }
      guard canEdit(user.roles) else { throw Abort(.forbidden) }

      let requested = req.query[String.self, at: "type"] ?? "volume"
      let type = reviewQueueTypes.contains(requested) ? requested : "volume"
      return try await render(req, type: type, user: user, meta: meta, error: nil)
    }
  }

  /// Discards one of the caller's drafts, or dismisses an expired one: the slot is released and,
  /// if it is the slot of the caller's current edit session, that session goes too. A draft that
  /// could not be released stays listed with the reason.
  @Sendable
  func discardDraft(req: Request) async throws -> Response {
    try await withSpan("my-submissions-discard-draft") { _ in
      let meta = await PageMeta.make(req)
      guard let user = await resolveUser(req) else { return req.redirect(to: meta.loginURL) }
      guard canEdit(user.roles) else { throw Abort(.forbidden) }
      guard let draftID = req.parameters.get("draftID"), isValidRecordID(draftID) else {
        throw Abort(.notFound)
      }
      let back = Self.returnTarget(req)
      // Only the caller's own drafts: an id that is not in their list is not theirs to discard.
      guard let drafts = try? await req.catalogAPI.fetchMyVolumeDrafts(token: user.accessToken)
      else {
        return try await render(
          req, type: "volume", user: user, meta: meta, error: .draftNotDiscarded)
      }
      guard drafts.contains(where: { $0.id == draftID }) else { return req.redirect(to: back) }
      let session = await req.editSessions.get(userID: user.sub, recordType: recordTypeVolume)
      guard await req.catalogAPI.discardVolumeDraft(id: draftID, token: user.accessToken) else {
        return try await render(
          req, type: "volume", user: user, meta: meta, error: .draftNotDiscarded)
      }
      if session?.reservationId == draftID {
        await req.editSessions.delete(userID: user.sub, recordType: recordTypeVolume)
      }
      await req.forgetDraftList(for: user)
      return req.redirect(to: back)
    }
  }

  /// Where a draft button returns to: the page it was clicked on if that is a path on this site,
  /// otherwise My submissions.
  private static func returnTarget(_ req: Request) -> String {
    let fallback = "\(req.basePath)/my-submissions?type=volume"
    guard let requested = try? req.content.get(String.self, at: "returnTo") else { return fallback }
    return sameSitePath(requested, fallback: fallback)
  }

  /// Keeps one of the caller's live drafts for another full period: an explicit request, so it
  /// restarts the slot and the edit session's own expiry, which opening a page never does. A
  /// draft that is not the caller's, or that already expired, is left alone.
  @Sendable
  func keepDraft(req: Request) async throws -> Response {
    try await withSpan("my-submissions-keep-draft") { _ in
      let meta = await PageMeta.make(req)
      guard let user = await resolveUser(req) else { return req.redirect(to: meta.loginURL) }
      guard canEdit(user.roles) else { throw Abort(.forbidden) }
      guard let draftID = req.parameters.get("draftID"), isValidRecordID(draftID) else {
        throw Abort(.notFound)
      }
      let back = Self.returnTarget(req)
      guard let drafts = try? await req.catalogAPI.fetchMyVolumeDrafts(token: user.accessToken)
      else {
        return try await render(req, type: "volume", user: user, meta: meta, error: .draftNotKept)
      }
      guard let draft = drafts.first(where: { $0.id == draftID }), !draft.expired else {
        return req.redirect(to: back)
      }
      guard await req.catalogAPI.keepVolumeDraft(id: draftID, token: user.accessToken) else {
        return try await render(req, type: "volume", user: user, meta: meta, error: .draftNotKept)
      }
      if let session = await req.editSessions.get(userID: user.sub, recordType: recordTypeVolume),
        session.reservationId == draftID
      {
        // Writing it again restarts the Redis expiry to match the renewed slot.
        try? await req.editSessions.set(
          userID: user.sub, recordType: recordTypeVolume, session: session)
      }
      await req.forgetDraftList(for: user)
      return req.redirect(to: back)
    }
  }

  /// What a review did with one of the caller's submissions. Read on demand, one call, so the list
  /// never fetches an outcome per row. A version with no recorded result, or one that is not the
  /// caller's, reads the same; a failed read is a notice on the page, not an error status.
  @Sendable
  func outcome(req: Request) async throws -> Response {
    try await withSpan("my-submission-outcome") { _ in
      let meta = await PageMeta.make(req)
      guard let user = await resolveUser(req) else { return req.redirect(to: meta.loginURL) }
      guard canEdit(user.roles) else { throw Abort(.forbidden) }
      guard let type = req.parameters.get("type"), reviewQueueTypes.contains(type),
        let recordID = req.parameters.get("recordID"), isValidRecordID(recordID),
        let version = req.parameters.get("version", as: Int.self), version > 0
      else { throw Abort(.notFound) }
      let loaded: CatalogAPIClientService.OutcomeLoad
      do {
        loaded = try await req.catalogAPI.loadSubmissionOutcome(
          type: type, recordID: recordID, version: version, token: user.accessToken)
      } catch {
        req.logger.warning("my-submission-outcome: no answer: \(error)")
        loaded = .failed
      }
      let table = I18n.table(for: req)
      var found: SubmissionOutcome?
      switch loaded {
      case .signInRequired: return req.redirect(to: meta.loginURL)
      case .outcome(let outcome): found = outcome
      case .notFound, .failed: found = nil
      }
      var failed = false
      if case .failed = loaded { failed = true }
      let context = submissionOutcomeContext(
        found, type: type, recordID: recordID, version: version, failed: failed, table: table,
        backURL: "\(req.basePath)/my-submissions?type=\(type)", basePath: req.basePath,
        user: LeafUser(user), meta: meta)
      return try await req.view.render("my-submission-outcome", context).encodeResponse(for: req)
    }
  }

  /// Withdraws, pulls back, or resubmits one of the caller's submissions. A failure shows the page again with
  /// the reason, answered 422 so the ingress keeps the page.
  func act(_ action: SubmissionAction, req: Request) async throws -> Response {
    try await withSpan("my-submissions-\(action.rawValue)") { _ in
      let meta = await PageMeta.make(req)
      guard let user = await resolveUser(req) else { return req.redirect(to: meta.loginURL) }
      guard canEdit(user.roles) else { throw Abort(.forbidden) }
      guard let type = req.parameters.get("type"), reviewQueueTypes.contains(type),
        let recordID = req.parameters.get("recordID"), isValidRecordID(recordID),
        let version = req.parameters.get("version", as: Int.self)
      else { throw Abort(.notFound) }
      // A volume's changes go through its edit session, never an unchanged resubmit.
      if action == .resubmit, !resubmittableTypes.contains(type) { throw Abort(.notFound) }

      // A timeout or a transport error leaves the outcome unknown: the request may have landed.
      var outcome =
        await withTimeout(withdrawTimeout) {
          try await req.catalogAPI.submissionAction(
            action, type: type, recordID: recordID, version: version, token: user.accessToken)
        } ?? .failed(.outcomeUnknown)
      if action == .resubmit, outcome == .failed(.stateChanged) {
        outcome = .failed(.alreadyResubmitted)
      }
      switch outcome {
      case .signInRequired:
        return req.redirect(to: meta.loginURL)
      case .done:
        // The queue just changed, so the header badge's cached counts are stale.
        await req.catalogAPI.forgetReviewQueueTotals(reviewer: user.sub)
        // catalog-api made an edit session for the pulled-back volume. A live volume is edited on
        // its own page; one that was never published has no page, so the new-volume page restores
        // the session. A deleted volume, an unclear answer, or a stalled read leaves the user here.
        if action == .pullBack, type == "volume" {
          let state = await withTimeout(livenessTimeout) {
            await req.catalogAPI.volumeLiveness(id: recordID)
          }
          switch state {
          case .live:
            return req.redirect(to: "\(req.basePath)/volumes/\(recordID)/edit")
          case .absent:
            return req.redirect(
              to: "\(req.basePath)/volumes/new/from/\(recordID)?resubmit=\(version)")
          case .deleted, .unknown, nil:
            break
          }
        }
        return req.redirect(to: "\(req.basePath)/my-submissions?type=\(type)")
      case .failed(let failure):
        return try await render(req, type: type, user: user, meta: meta, error: failure)
      }
    }
  }

  private func render(
    _ req: Request, type: String, user: SessionUser, meta: PageMeta, error: WithdrawFailure?
  ) async throws -> Response {
    let token = user.accessToken
    let client = req.catalogAPI
    async let caps = try? await client.fetchMySubmissionCaps(token: token)
    // Bounded like the other sections: a slow answer shows as a failed section.
    async let open = withTimeout(sectionTimeout) {
      try await client.fetchPendingQueue(
        type: type, start: 0, limit: Self.pageSize, token: token, ownOnly: true)
    }
    async let decided = try? await client.fetchMyDecided(
      type: type, start: 0, limit: Self.pageSize, token: token)
    async let drafts = try? await client.fetchMyVolumeDrafts(token: token)

    let table = I18n.table(for: req)
    let draftList = await drafts
    let content = await req.lostDrafts(draftList ?? [], user: user)
    let context = Self.context(
      type: type, table: table, basePath: req.basePath, caps: await caps, open: await open,
      decided: await decided, drafts: draftList, user: user, meta: meta, error: error,
      lostDrafts: content.ids, draftContentUnknown: content.unknown)
    let view = try await req.view.render("my-submissions", context)
    let response = try await view.encodeResponse(for: req)
    response.status = error?.httpStatus ?? .ok
    return response
  }

  static func context(
    type: String, table: [String: String], basePath: String, caps: [CapUsage]?,
    open: PendingQueuePage?, decided: DecidedPage?, drafts: [VolumeDraft]?, user: SessionUser,
    meta: PageMeta, error: WithdrawFailure? = nil, lostDrafts: Set<String> = [],
    draftContentUnknown: Bool = false
  ) -> MySubmissionsContext {
    func label(_ key: String) -> String { table[key] ?? key }
    let capRows = (caps ?? []).map {
      LeafCap(
        typeLabel: label("review_queue.type_\($0.type)"), inUse: $0.inUse, limit: $0.limit,
        isFull: $0.inUse >= $0.limit)
    }
    let openRows = (open?.items ?? []).map {
      leafOwnSubmission(
        recordId: $0.record.recordId, version: $0.record.version, title: $0.record.displayName,
        state: "submitted", submittedAt: $0.record.submittedAt, note: nil, type: type,
        basePath: basePath, stateLabel: label("my_submissions.state_submitted"),
        usedByTotal: $0.usedByTotal ?? 0, unused: type != "volume" && $0.usedByTotal == 0)
    }
    let decidedRows = (decided?.items ?? []).map {
      leafOwnSubmission(
        recordId: $0.recordId, version: $0.version, title: $0.displayName, state: $0.state,
        submittedAt: $0.submittedAt, note: $0.reviewNote, type: type, basePath: basePath,
        stateLabel: table["my_submissions.state_\($0.state)"] ?? $0.state)
    }
    let draftRows = (drafts ?? []).map {
      LeafDraft(
        url: $0.recordId == "new"
          ? "\(basePath)/volumes/new" : "\(basePath)/volumes/\($0.recordId)/edit",
        title: $0.recordId == "new"
          ? label("my_submissions.draft_new") : label("my_submissions.draft_edit"),
        expiresOn: dateOnly($0.expiresAt), expired: $0.expired, lost: lostDrafts.contains($0.id),
        discardURL: "\(basePath)/my-submissions/drafts/\($0.id)/discard",
        dialogID: "discard-draft-\($0.id)")
    }
    return MySubmissionsContext(
      type: type, typeLabel: label("review_queue.type_\(type)"),
      tabs: reviewQueueTypes.map {
        LeafQueueTab(
          type: $0, label: label("review_queue.type_\($0)"), count: 0, hasCount: false,
          isActive: $0 == type, url: "\(basePath)/my-submissions?type=\($0)")
      },
      caps: capRows, hasCaps: !capRows.isEmpty, capsFailed: caps == nil,
      open: LeafSubmissionSection(
        items: openRows, hasItems: !openRows.isEmpty, loadFailed: open == nil),
      decided: LeafSubmissionSection(
        items: decidedRows, hasItems: !decidedRows.isEmpty, loadFailed: decided == nil),
      drafts: draftRows, hasDrafts: !draftRows.isEmpty, draftsFailed: drafts == nil,
      draftsUnavailable: draftContentUnknown,
      newVolumeURL: "\(basePath)/volumes/new",
      errorMessage: error.flatMap { table[$0.messageKey] } ?? "", hasError: error != nil,
      user: LeafUser(user), meta: meta)
  }
}
