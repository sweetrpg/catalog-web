import Vapor

extension Request {
  /// How long a reservation call may take before the draft counts as unavailable.
  private static var reserveTimeout: Duration { .seconds(5) }

  /// The caller's draft slot for `recordID` (a volume ID, or `new`). An editor or admin needs
  /// none; catalog-api answers the same for a submitter when submission gating is off. Asking
  /// again for the same record returns the same reservation, so a reload never collides with
  /// itself.
  func reserveDraft(for user: SessionUser, recordID: String, revisesVersion: Int? = nil) async
    -> DraftReserve
  {
    if canReview(user.roles) { return .notRequired }
    let client = catalogAPI
    let result = await withTimeout(Self.reserveTimeout) {
      try await client.reserveVolumeDraft(
        recordID: recordID, revisesVersion: revisesVersion, token: user.accessToken)
    }
    if result == nil { logger.warning("reserveDraft: no answer") }
    if case .reserved = result { await forgetDraftList(for: user) }
    return result ?? .failed(.unavailable)
  }

  /// The page a draft failure ends on (the caller handles `.signInRequired` as a redirect).
  func draftUnavailableView(
    _ failure: DraftFailure, user: SessionUser, meta: PageMeta
  ) async throws -> View {
    let table = I18n.table(for: self)
    let context = DraftUnavailableContext(
      message: table[failure.messageKey] ?? failure.rawValue,
      myURL: "\(basePath)/my-submissions?type=volume",
      backURL: "\(basePath)/volumes", user: LeafUser(user), meta: meta)
    return try await view.render("volumes/draft-unavailable", context)
  }

  /// The same page as a response, answered 422 so the ingress keeps it.
  func draftUnavailableResponse(
    _ failure: DraftFailure, user: SessionUser, meta: PageMeta
  ) async throws -> Response {
    if failure == .signInRequired { return redirect(to: meta.loginURL) }
    let response = try await draftUnavailableView(failure, user: user, meta: meta)
      .encodeResponse(for: self)
    response.status = formErrorStatus
    return response
  }
}

/// Thrown where a session cannot start because no draft slot could be had.
struct DraftStartFailure: Error {
  let failure: DraftFailure
}
