import AdminAPIClient
import Vapor

/// Bundles the per-request values every page's template needs regardless of what the page is
/// actually about - the path prefix for internal links (see AppPaths.swift), the build
/// version/date shown in the footer, and any active banner messages. One field on every page
/// Context instead of duplicating all of this across each of them.
struct PageMeta: Content {
  let basePath: String
  let rootURL: String
  let sharedURL: String
  let assetsURL: String
  let feedbackApiURL: String
  /// Base URL for `game-systems-web` (see AppPaths.swift's `gameSystemsWebURL`). Templates
  /// build System-section links as `#(meta.gameSystemsWebURL)/#(ref.id)`; it already carries
  /// the `/game-systems` path prefix, so nothing else is prepended.
  let gameSystemsWebURL: String
  let buildVersion: String
  let buildDate: String
  let buildHash: String
  let footer: FooterMeta
  let banners: [LeafBanner]
  /// `auth-web`'s login/logout links, each with `return_to` set to this request's own full path
  /// (including `basePath`) so a successful login, or a completed logout, lands the visitor back
  /// where they started. `auth-web` sits at `/auth` on the same host root, not under this app's
  /// own `basePath` - see design.md's "auth-web is the sole owner of the Authorization Code
  /// exchange" decision.
  let loginURL: String
  let logoutURL: String
  /// Fixed paths on the shared `dev.sweetrpg.com` host, matching `/catalog`'s own convention -
  /// see design.md's "Profile links to a fixed, currently-unbuilt path" decision in the
  /// suite-avatar-menu OpenSpec change. `adminURL` gates behind `LeafUser.isAdmin` in the
  /// template.
  let adminURL: String
  let userSettingsURL: String
  /// Records awaiting review, for an editor or admin's header badge; zero (hidden) for everyone
  /// else and whenever catalog-api can't say.
  var reviewPending: Int
  /// A submitter's draft that is about to expire, or has expired; `draftCheckFailed` says the
  /// drafts could not be checked, so the page never implies there is nothing to warn about.
  var draftNotice: LeafDraftNotice?
  var hasDraftNotice = false
  var draftCheckFailed = false
  /// Localized strings for the request's resolved locale (see I18n.swift), regrouped as
  /// `page -> name` so Leaf's dot-path resolution can reach them: `#(meta.l10n.page.name)`.
  let l10n: [String: [String: String]]

  /// Fetches banner messages as part of building page metadata, so every existing call site
  /// (`meta: PageMeta(req)` -> `meta: await PageMeta.make(req)`) gets banner display "for
  /// free" without each controller needing its own admin-api call. Async because fetching
  /// banners is (unlike every other field here) a network call - see AdminClient.
  static func make(_ req: Request) async -> PageMeta {
    let pageScope = "page:\(req.basePath)\(req.url.path)"
    let banners = await req.adminClient.fetchBanners(
      scopes: ["platform", "service:catalog", pageScope]
    ).map(LeafBanner.init)
    var reviewPending = 0
    var draft: (notice: LeafDraftNotice?, checkFailed: Bool) = (nil, false)
    var submitterWording = false
    if let user = await req.currentUser {
      if !canReview(user.roles) {
        submitterWording = await req.catalogAPI.submissionGating() == "on"
      }
      if canReview(user.roles),
        let totals = await req.catalogAPI.cachedReviewQueueTotals(
          reviewer: user.sub, token: user.accessToken)
      {
        reviewPending = reviewQueueTotal(totals)
      }
      draft = await req.draftNotice(for: user)
    }
    let returnTo = "\(req.basePath)\(req.url.path)"
    let encodedReturnTo =
      returnTo.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "/"
    return PageMeta(
      basePath: req.basePath,
      rootURL: req.rootURL,
      sharedURL: req.sharedURL,
      assetsURL: req.assetsURL,
      feedbackApiURL: req.feedbackApiURL,
      gameSystemsWebURL: req.gameSystemsWebURL,
      buildVersion: req.buildInfo.version,
      buildDate: req.buildInfo.date,
      buildHash: String(req.buildInfo.sha.prefix(8)),
      footer: FooterMeta(rootURL: req.rootURL, version: req.buildInfo.version),
      banners: banners,
      loginURL: "/auth/login?return_to=\(encodedReturnTo)",
      logoutURL: "/auth/logout?return_to=\(encodedReturnTo)",
      adminURL: "/admin",
      userSettingsURL: "/users/profile",
      reviewPending: reviewPending, draftNotice: draft.notice,
      hasDraftNotice: draft.notice != nil, draftCheckFailed: draft.checkFailed,
      l10n: I18n.nested(
        submitterWording
          ? I18n.withSubmitterWording(I18n.table(for: req)) : I18n.table(for: req))
    )
  }
}
