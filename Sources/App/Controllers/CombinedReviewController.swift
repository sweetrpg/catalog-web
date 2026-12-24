import Tracing
import Vapor

/// The combined review of every submitted edit to one published record (add-web-volume-submission,
/// task 3.4g), for all five record types. This page only shows the choices; editor and admin only.
struct CombinedReviewController: RouteCollection {
  /// The signed-in visitor; tests supply their own.
  var resolveUser: @Sendable (Request) async -> SessionUser? = { await $0.currentUser }

  func boot(routes: RoutesBuilder) throws {
    routes.get("review-queue", ":type", ":recordID", "combined", use: show)
  }

  @Sendable
  func show(req: Request) async throws -> Response {
    try await withSpan("combined-review") { _ in
      guard let type = req.parameters.get("type"), reviewQueueTypes.contains(type),
        let recordID = req.parameters.get("recordID"), isValidRecordID(recordID)
      else { throw Abort(.notFound) }
      let meta = await PageMeta.make(req)
      guard let user = await resolveUser(req) else {
        return req.redirect(to: meta.loginURL)
      }
      guard canReview(user.roles) else { throw Abort(.forbidden) }
      let view = try await req.catalogAPI.fetchCombinedReview(
        type: type, recordID: recordID, token: user.accessToken)
      let context = combinedReviewContext(
        view, type: type, backURL: "\(req.basePath)/review-queue?type=\(type)",
        table: I18n.table(for: req), user: LeafUser(user), meta: meta)
      return try await req.view.render("review-queue/combined", context).encodeResponse(for: req)
    }
  }
}
