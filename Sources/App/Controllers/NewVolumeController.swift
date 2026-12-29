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
  /// The signed-in visitor; tests supply their own.
  var resolveUser: @Sendable (Request) async -> SessionUser? = { await $0.currentUser }

  /// How long a resubmit of a pulled-back submission may take before its outcome is unknown.
  var resubmitTimeout: Duration = .seconds(10)

  func boot(routes: RoutesBuilder) throws {
    routes.get("volumes", "new", use: newVolumeForm)
    routes.get("volumes", "new", "title-matches", use: titleMatchesJSON)
    routes.post("volumes", "new", use: submitNewVolume)
    // A pulled-back submission's session is keyed by the volume's real id.
    routes.get("volumes", "new", "from", ":from", use: newVolumeForm)
    routes.post("volumes", "new", "from", ":from", use: submitNewVolume)
    bindNewVolumeRoutes(routes, prefix: ["volumes", "new"])
    bindNewVolumeRoutes(routes, prefix: ["volumes", "new", "from", ":from"])
  }

  /// The pulled-back volume's id when the request is under `/volumes/new/from/:from`, nil for a
  /// new volume. An id that isn't a record id is a 404.
  static func pulledBackID(_ req: Request) throws -> String? {
    guard let from = req.parameters.get("from") else { return nil }
    guard isValidRecordID(from), from != newVolumeRecordID else { throw Abort(.notFound) }
    return from
  }

  /// The routes the new-volume page calls with record `new` (`/volumes/new/edit/session/...`).
  /// Vapor's router does not fall back to `volumes/:volumeID/...` once the constant `volumes/new`
  /// has matched, so those paths would 404; each is registered here with `volumeID` set to `new`
  /// and handed to the same handler the edit page uses.
  private func bindNewVolumeRoutes(_ routes: RoutesBuilder, prefix: [PathComponent]) {
    var volumes = VolumesController()
    volumes.resolveUser = resolveUser
    let session: [(String, @Sendable (Request) async throws -> Response)] = [
      ("fields", volumes.autosaveSessionFields),
      ("associations", volumes.autosaveSessionAssociations),
      ("credits", volumes.autosaveSessionCredits),
      ("properties", volumes.autosaveSessionProperties),
      ("samples", volumes.autosaveSessionSamples),
      ("cover", volumes.setSessionStagedCover),
      ("discard", volumes.discardSession),
    ]
    for (name, handler) in session {
      bindNew(routes, prefix, .POST, ["edit", "session", .constant(name)], handler)
    }
    bindNew(routes, prefix, .GET, ["edit", "session", "discard"], volumes.discardSessionPage)
    bindNew(routes, prefix, .POST, ["edit", "vocabulary", ":type"]) { req in
      try await addVocabularyValue(req: req).encodeResponse(for: req)
    }
    bindNew(routes, prefix, .POST, ["create-entity"], volumes.createEntityInline)
  }

  private func bindNew(
    _ routes: RoutesBuilder, _ prefix: [PathComponent], _ method: HTTPMethod,
    _ tail: [PathComponent],
    _ handler: @escaping @Sendable (Request) async throws -> Response
  ) {
    routes.on(method, prefix + tail) { req async throws -> Response in
      req.parameters.set("volumeID", to: try Self.pulledBackID(req) ?? newVolumeRecordID)
      return try await handler(req)
    }
  }

  @Sendable
  func newVolumeForm(req: Request) async throws -> Response {
    try await withSpan("volume-new-form") { _ in
      let meta = await PageMeta.make(req)
      guard let user = await resolveUser(req) else {
        return req.redirect(to: meta.loginURL)
      }
      guard canEdit(user.roles) else { throw Abort(.forbidden) }

      let from = try Self.pulledBackID(req)
      let (session, available) = await loadNewSession(req: req, userSub: user.sub)
      if let session, session.recordId != (from ?? newVolumeRecordID) {
        return try await renderConflict(req: req, user: user, other: session, meta: meta)
      }
      // Nothing to restore when the pulled-back session is gone (expired, or discarded).
      if from != nil, session == nil {
        return req.redirect(to: "\(req.basePath)/my-submissions?type=volume")
      }
      // A saved draft whose content is gone is said so, not shown as an empty form.
      if from == nil, session == nil, available,
        let lost = await req.lostDraft(recordID: newVolumeRecordID, user: user)
      {
        return try await req.draftLostResponse(lost, user: user, meta: meta)
      }
      // Drafts and uploads need a slot first. A session already has its own, and asking again
      // returns the same one, so a reload never collides with itself.
      if from == nil, available, session == nil,
        case .failed(let failure) = await req.reserveDraft(for: user, recordID: newVolumeRecordID)
      {
        return try await req.draftUnavailableResponse(failure, user: user, meta: meta)
      }

      return try await renderForm(
        req: req, user: user, meta: meta, session: session, available: available,
        values: NewVolumeValues(
          title: session?.stringField("title") ?? "",
          description: session?.stringField("description") ?? "",
          notes: session?.stringField("notes") ?? ""),
        pullBack: from.map {
          PullBack(volumeID: $0, version: req.query[Int.self, at: "resubmit"])
        })
    }
  }

  /// A pulled-back submission the page restores: its volume and the returned version that the
  /// submit resubmits.
  struct PullBack {
    let volumeID: String
    let version: Int?
  }

  /// Renders the form with `values` (the session's on a GET, the submitted ones after a failed
  /// submit) and the caller's session selections.
  private func renderForm(
    req: Request, user: SessionUser, meta: PageMeta, session: EditSession?, available: Bool,
    values: NewVolumeValues, titleError: Bool = false, submitError: String? = nil,
    pullBack: PullBack? = nil
  ) async throws -> Response {
    let pickers = await NewVolumePickers.make(
      req: req, session: session, roles: user.roles, token: user.accessToken)
    let editors = await NewVolumeEditors.make(req: req, session: session, user: user)
    let view = try await req.view.render(
      "volumes/new",
      NewVolumeContext(
        title: values.title, description: values.description, notes: values.notes,
        titleError: titleError, reviewed: !canReview(user.roles), sessionAvailable: available,
        pickers: pickers.pickers, popups: pickers.popups,
        canCreateEntities: pickers.popupsEnabled && available, editors: editors,
        fromPath: pullBack.map { "/from/\($0.volumeID)" } ?? "",
        resubmitVersion: pullBack?.version.map(String.init) ?? "",
        submitError: submitError, userSub: sanitizedAssetUserID(user.sub),
        stagedCoverId: session?.stagedCoverAssetId ?? "",
        stagedSamples: (session?.sampleAssetIds ?? []).map {
          LeafStagedAsset(id: $0, path: "asset/sample-staged/\($0)")
        }, user: LeafUser(user), meta: meta))
    let response = try await view.encodeResponse(for: req)
    // A refused resubmit must not be swapped by the ingress's error pages.
    if pullBack != nil, titleError || submitError != nil { response.status = formErrorStatus }
    return response
  }

  /// Creates the volume from the submitted form and the caller's session. The session is
  /// deleted only after catalog-api accepted the create (`201` or `202`); any failure re-renders
  /// the form with the submitted values and a plain message.
  @Sendable
  func submitNewVolume(req: Request) async throws -> Response {
    try await withSpan("volume-new-submit") { _ in
      let meta = await PageMeta.make(req)
      guard let user = await resolveUser(req) else {
        return req.redirect(to: meta.loginURL)
      }
      guard canEdit(user.roles) else { throw Abort(.forbidden) }

      let from = try Self.pulledBackID(req)
      let (session, available) = await loadNewSession(req: req, userSub: user.sub)
      if let session, session.recordId != (from ?? newVolumeRecordID) {
        return try await renderConflict(req: req, user: user, other: session, meta: meta)
      }
      let input = try req.content.decode(NewVolumeValues.self)
      if let from {
        return try await resubmitPulledBack(
          req: req, user: user, meta: meta, volumeID: from, session: session, available: available,
          input: input)
      }
      guard !input.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        return try await renderForm(
          req: req, user: user, meta: meta, session: session, available: available,
          values: input, titleError: true)
      }

      var body = CreateVolumeBody.make(
        title: input.title, description: input.description, notes: input.notes,
        session: session)
      // Opening the form took a slot even if nothing was ever autosaved. Send it, or the new
      // volume would ask for a second free slot on top of the one already held (asking again
      // returns the same one). If none can be had, catalog-api decides.
      if body.reservationId == nil,
        case .reserved(let id) = await req.reserveDraft(
          for: user, recordID: newVolumeRecordID)
      {
        body.reservationId = id
      }
      let outcome: CreateOutcome
      do {
        outcome = try await req.catalogAPI.createVolume(body: body, token: user.accessToken)
      } catch {
        req.logger.error("submitNewVolume: create request failed: \(error)")
        outcome = .failed(.outcomeUnknown)
      }

      switch outcome {
      case .published(let id, let missingCredits, let unattached):
        await req.editSessions.delete(userID: user.sub, recordType: recordTypeVolume)
        await req.forgetDraftList(for: user)
        await req.catalogAPI.invalidateEntityListCache(path: "/volumes")
        var location = "\(req.basePath)/volumes/\(id)"
        if missingCredits.count + unattached.count > 0 {
          location += "?missingCredits=\(missingCredits.count)&unattached=\(unattached.count)"
          let token = UUID().uuidString
          await req.cacheService.set(
            CreatedNotice.key(token),
            value: CreatedNotice(
              userID: user.sub, credits: missingCredits, assets: unattached),
            ttlSeconds: CreatedNotice.ttlSeconds)
          location += "&notice=\(token)"
        }
        return req.redirect(to: location)
      case .submitted:
        await req.editSessions.delete(userID: user.sub, recordType: recordTypeVolume)
        await req.forgetDraftList(for: user)
        let view = try await req.view.render(
          "volumes/new-submitted", NewVolumeSubmittedContext(user: LeafUser(user), meta: meta))
        return try await view.encodeResponse(for: req)
      case .failed(let failure):
        req.logger.warning("submitNewVolume: create failed: \(failure.rawValue)")
        let table = I18n.table(for: req)
        return try await renderForm(
          req: req, user: user, meta: meta, session: session, available: available,
          values: input, submitError: table[failure.messageKey] ?? failure.rawValue)
      }
    }
  }

  private struct ResubmitInput: Content {
    let resubmitVersion: String?
  }

  /// Saves the form's text fields into the pulled-back session and resubmits the returned
  /// version; catalog-api applies the session's changes to the new version. A failure shows the
  /// form again with the values and a message; the session stays.
  private func resubmitPulledBack(
    req: Request, user: SessionUser, meta: PageMeta, volumeID: String, session: EditSession?,
    available: Bool, input: NewVolumeValues
  ) async throws -> Response {
    var version = (try? req.content.decode(ResubmitInput.self))?.resubmitVersion.flatMap { Int($0) }
    var pullBack = PullBack(volumeID: volumeID, version: version)
    guard var session else {
      // The session ended (another tab, expiry): keep the entries on screen with the reason.
      let reason = WithdrawFailure.stateChanged
      return try await renderForm(
        req: req, user: user, meta: meta, session: nil, available: available, values: input,
        submitError: I18n.table(for: req)[reason.messageKey] ?? reason.messageKey,
        pullBack: pullBack)
    }
    guard !input.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      return try await renderForm(
        req: req, user: user, meta: meta, session: session, available: available, values: input,
        titleError: true, pullBack: pullBack)
    }
    try req.enforce(
      WebLimits.fields(
        title: input.title, description: input.description, notes: input.notes, tags: nil))
    session.fields["title"] = .string(input.title)
    session.fields["description"] = .string(input.description)
    session.fields["notes"] = .string(input.notes)
    session.updatedAt = Date()
    try await req.editSessions.save(session, for: user)

    // A link from the Drafts list carries no version: take the latest one returned to the caller.
    if version == nil {
      let owner = await req.canonicalUserID(for: user)
      version = await withTimeout(resubmitTimeout) {
        await req.catalogAPI.latestReturnedVersion(
          volumeID: volumeID, owner: owner, token: user.accessToken)
      }.flatMap { $0 }
      pullBack = PullBack(volumeID: volumeID, version: version)
    }
    guard let version else {
      let reason = WithdrawFailure.alreadyResubmitted
      return try await renderForm(
        req: req, user: user, meta: meta, session: session, available: available, values: input,
        submitError: I18n.table(for: req)[reason.messageKey] ?? reason.messageKey,
        pullBack: pullBack)
    }

    // A timeout or a transport error leaves the outcome unknown: the request may have landed.
    let outcome =
      await withTimeout(resubmitTimeout) {
        try await req.catalogAPI.submissionAction(
          .resubmit, type: "volume", recordID: volumeID, version: version,
          token: user.accessToken)
      } ?? .failed(.outcomeUnknown)
    switch outcome {
    case .signInRequired:
      return req.redirect(to: meta.loginURL)
    case .done:
      // catalog-api ends the session itself but only logs a failed delete.
      await req.editSessions.delete(userID: user.sub, recordType: recordTypeVolume)
      await req.forgetDraftList(for: user)
      await req.catalogAPI.forgetReviewQueueTotals(reviewer: user.sub)
      return req.redirect(to: "\(req.basePath)/my-submissions?type=volume")
    case .failed(let failure):
      let reason = failure == .stateChanged ? WithdrawFailure.alreadyResubmitted : failure
      let table = I18n.table(for: req)
      return try await renderForm(
        req: req, user: user, meta: meta, session: session, available: available, values: input,
        submitError: table[reason.messageKey] ?? reason.messageKey, pullBack: pullBack)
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
  /// `/from/<volume id>` when the page restores a pulled-back submission (its session is keyed
  /// by the volume's real id), empty for a new volume. Appended to the page's session URLs.
  var fromPath = ""
  /// The returned version a pulled-back submission is resubmitted as; empty for a new volume.
  var resubmitVersion = ""
  /// A plain message when the last submit failed; the entered values stay in the form.
  var submitError: String?
  /// The caller's id as assets-web staged names use it, and the cover and samples already
  /// staged in the session.
  var userSub = ""
  var stagedCoverId = ""
  var stagedSamples: [LeafStagedAsset] = []
  let user: LeafUser
  let meta: PageMeta
}

/// The three text fields the form posts, and the values a failed submit puts back.
struct NewVolumeValues: Content {
  var title = ""
  var description = ""
  var notes = ""

  init(title: String, description: String, notes: String) {
    self.title = title
    self.description = description
    self.notes = notes
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
    description = try container.decodeIfPresent(String.self, forKey: .description) ?? ""
    notes = try container.decodeIfPresent(String.self, forKey: .notes) ?? ""
  }
}

struct NewVolumeSubmittedContext: Content {
  let user: LeafUser
  let meta: PageMeta
}
