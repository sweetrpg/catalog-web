import Foundation
import Tracing
import Vapor

/// The new-volume page (add-web-volume-submission, 3.1). Every write role reaches it; only a
/// signed-in `editor`/`admin` publishes at once, so a `submitter` is told the volume is reviewed.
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

      let view = try await req.view.render(
        "volumes/new",
        NewVolumeContext(
          titleError: false,
          reviewed: !canReview(user.roles),
          user: LeafUser(user),
          meta: meta))
      return try await view.encodeResponse(for: req)
    }
  }
}

struct NewVolumeContext: Content {
  let titleError: Bool
  /// `true` for a `submitter`: the volume waits for review instead of publishing.
  let reviewed: Bool
  let user: LeafUser
  let meta: PageMeta
}
