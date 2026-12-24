import Vapor

extension Request {
  private static var draftListTTL: Int { 60 }
  private static var draftFailureTTL: Int { 30 }

  private func draftListKey(_ user: SessionUser) -> String { "catalog:drafts:\(user.sub)" }
  private func draftFailureKey(_ user: SessionUser) -> String {
    "catalog:drafts-failed:\(user.sub)"
  }

  /// Drops the caller's cached draft list (and a remembered failure): called whenever a draft is
  /// reserved, renewed on request, discarded, or submitted, so the notice never lags those.
  func forgetDraftList(for user: SessionUser) async {
    await cacheService.delete([draftListKey(user), draftFailureKey(user)])
  }

  /// The caller's volume drafts, or `nil` when they could not be loaded. The list is cached per
  /// user for a minute, a slow or failing catalog-api costs one second at most, and a failure is
  /// remembered for half a minute so the next pages do not each wait again.
  func volumeDrafts(for user: SessionUser) async -> [VolumeDraft]? {
    if let cached: [VolumeDraft] = await cacheService.get(draftListKey(user)) { return cached }
    let failed: Bool? = await cacheService.get(draftFailureKey(user))
    if failed != nil { return nil }
    let client = catalogAPI
    let fetched = await withTimeout(application.draftListTimeout) {
      try await client.fetchMyVolumeDrafts(token: user.accessToken)
    }
    guard let fetched else {
      logger.warning("draft notice: draft list unavailable")
      await cacheService.set(draftFailureKey(user), value: true, ttlSeconds: Self.draftFailureTTL)
      return nil
    }
    await cacheService.set(draftListKey(user), value: fetched, ttlSeconds: Self.draftListTTL)
    return fetched
  }

  /// The expiry notice for this visitor, and whether the drafts could not be checked. Only a
  /// signed-in submitter has drafts; everyone else costs no call at all. The list is cached per
  /// user for a minute, a slow or failing catalog-api costs one second at most, and a failure is
  /// remembered for half a minute so the next pages do not each wait again.
  func draftNotice(for user: SessionUser, now: Date = Date()) async -> (
    notice: LeafDraftNotice?, checkFailed: Bool
  ) {
    guard canEdit(user.roles), !canReview(user.roles) else { return (nil, false) }
    guard let drafts = await volumeDrafts(for: user) else { return (nil, true) }
    let content = await lostDrafts(drafts, user: user)
    // A store that does not answer says nothing about the content: the notice then reads as
    // could-not-check, never as lost.
    if content.unknown { return (nil, true) }
    let notice = buildDraftNotice(
      drafts: drafts, now: now, table: I18n.table(for: self), basePath: basePath,
      returnTo: draftReturnTarget, keepDays: backendConfig.draftTTLDays, lost: content.ids)
    return (notice, false)
  }

  /// Where the notice's buttons send the visitor back to, query string included. A page rendered
  /// from a POST (a 422 re-render) has no GET route at its own URL, so those return to the
  /// page the form was on (the Referer's path) or, without one, to My submissions.
  var draftReturnTarget: String {
    if method == .GET || method == .HEAD { return "\(basePath)\(url.string)" }
    let fallback = "\(basePath)/my-submissions?type=volume"
    guard let referer = headers.first(name: .referer), let parts = URLComponents(string: referer)
    else { return fallback }
    let path = parts.percentEncodedPath + (parts.percentEncodedQuery.map { "?\($0)" } ?? "")
    return sameSitePath(path, fallback: fallback)
  }
}

extension Application {
  private struct DraftListTimeoutKey: StorageKey {
    typealias Value = Duration
  }

  /// How long a page waits for the draft list before it reads as "could not be checked". Tests
  /// on a busy runner lengthen it so a slow first connection is not mistaken for an outage.
  var draftListTimeout: Duration {
    get { storage[DraftListTimeoutKey.self] ?? .seconds(1) }
    set { storage[DraftListTimeoutKey.self] = newValue }
  }
}
