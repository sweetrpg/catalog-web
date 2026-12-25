import Vapor

/// The draft slot a submitter's edit session holds (add-web-volume-submission, task 3.4d).
extension VolumesController {
  /// Takes the slot for a session about to be written for the first time and writes it. The slot
  /// comes first: without one no session is written and no upload is offered, which is a
  /// `DraftStartFailure`. A returned submission being revised (`?resubmit=N`) asks for that
  /// submission's own slot, so a submitter at their limit can still revise it. If the write
  /// fails the slot is given back.
  func startWithSlot(req: Request, user: SessionUser, session: inout EditSession) async throws {
    let revises = req.query[Int.self, at: "resubmit"].flatMap { $0 > 0 ? $0 : nil }
    switch await req.reserveDraft(for: user, recordID: session.recordId, revisesVersion: revises) {
    case .notRequired: break
    case .reserved(let id):
      session.reservationId = id
      session.slotJustTaken = true
    case .failed(let failure): throw DraftStartFailure(failure: failure)
    }
    try await req.editSessions.set(
      userID: user.sub, recordType: recordTypeVolume, session: session, token: user.accessToken)
    session.slotJustTaken = false
  }

  /// The first save of a new volume starts its session, so it carries the draft slot the form
  /// reserved when it opened (asking again returns the same one). A later save, or a session
  /// that already has one, is left alone. No slot means no session: the save is refused as a
  /// form error, never as a status the ingress would replace.
  func attachDraftToFirstSave(
    req: Request, user: SessionUser, stored: EditSession?, session: inout EditSession
  ) async throws {
    guard stored == nil, session.recordId == newVolumeRecordID else { return }
    switch await req.reserveDraft(for: user, recordID: newVolumeRecordID) {
    case .notRequired: return
    case .reserved(let id):
      session.reservationId = id
      session.slotJustTaken = true
      session.firstSave = true
    case .failed(let failure):
      req.logger.warning("autosave: no draft slot", metadata: ["reason": "\(failure.rawValue)"])
      throw Abort(
        formErrorStatus, reason: I18n.table(for: req)[failure.messageKey] ?? failure.rawValue)
    }
  }
}
