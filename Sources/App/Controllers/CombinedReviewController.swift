import Tracing
import Vapor

/// The combined review of every submitted edit to one published record (add-web-volume-submission,
/// task 3.4g), for all five record types: one page shows every choice, one form decides them all.
/// Editor and admin only.
struct CombinedReviewController: RouteCollection {
  /// The signed-in visitor; tests supply their own.
  var resolveUser: @Sendable (Request) async -> SessionUser? = { await $0.currentUser }

  func boot(routes: RoutesBuilder) throws {
    let path = routes.grouped("review-queue", ":type", ":recordID", "combined")
    path.get(use: show)
    path.post(use: decide)
  }

  private struct Target {
    let type: String
    let recordID: String
    let user: SessionUser
  }

  private enum Resolved {
    case found(Target)
    case redirect(Response)
  }

  /// The route's type and ID, and a reviewer, or the response that sends the visitor elsewhere.
  private func resolve(_ req: Request, meta: PageMeta) async throws -> Resolved {
    guard let user = await resolveUser(req) else {
      return .redirect(req.redirect(to: meta.loginURL))
    }
    guard canReview(user.roles) else { throw Abort(.forbidden) }
    guard let type = req.parameters.get("type"), reviewQueueTypes.contains(type),
      let recordID = req.parameters.get("recordID"), isValidRecordID(recordID)
    else { throw Abort(.notFound) }
    return .found(Target(type: type, recordID: recordID, user: user))
  }

  @Sendable
  func show(req: Request) async throws -> Response {
    try await withSpan("combined-review") { _ in
      let meta = await PageMeta.make(req)
      switch try await resolve(req, meta: meta) {
      case .redirect(let redirect): return redirect
      case .found(let target):
        let view = try await req.catalogAPI.fetchCombinedReview(
          type: target.type, recordID: target.recordID, token: target.user.accessToken)
        return try await render(req, target: target, view: view, meta: meta, state: .init())
      }
    }
  }

  @Sendable
  func decide(req: Request) async throws -> Response {
    try await withSpan("combined-review-decide") { _ in
      let meta = await PageMeta.make(req)
      let target: Target
      switch try await resolve(req, meta: meta) {
      case .redirect(let redirect): return redirect
      case .found(let found): target = found
      }
      let token = target.user.accessToken
      let view = try await req.catalogAPI.fetchCombinedReview(
        type: target.type, recordID: target.recordID, token: token)
      let form = CombinedForm((try? req.content.decode([String: String].self)) ?? [:])
      let body: CombinedDecisionBody
      switch parseCombinedDecision(view, form: form) {
      case .body(let parsed): body = parsed
      case .stale:
        return try await render(
          req, target: target, view: view, meta: meta,
          state: CombinedPageState(form: form, error: .stale, markNew: true))
      case .failed(let failure):
        return try await render(
          req, target: target, view: view, meta: meta,
          state: CombinedPageState(form: form, error: failure))
      case .modeRequired(let versions):
        return try await render(
          req, target: target, view: view, meta: meta,
          state: CombinedPageState(form: form, error: .modeRequired, modeRequired: Set(versions)))
      }
      let outcome: CombinedOutcome
      do {
        outcome = try await req.catalogAPI.decideCombinedReview(
          type: target.type, recordID: target.recordID, body: body, token: token)
      } catch {
        req.logger.warning("combined-review-decide: no answer: \(error)")
        outcome = .failed(.outcomeUnknown)
      }
      switch outcome {
      case .done(let creditsIncomplete):
        await req.catalogAPI.forgetReviewQueueTotals(reviewer: target.user.sub)
        // An unfinished decision is resumed from the page itself, which says so.
        let next =
          creditsIncomplete
          ? "\(req.basePath)/review-queue/\(target.type)/\(target.recordID)/combined"
          : "\(req.basePath)/review-queue?type=\(target.type)"
        return req.redirect(to: next)
      case .signInRequired:
        return req.redirect(to: meta.loginURL)
      case .failed(let refused):
        let failure = refused == .invalidChoice && body.modes.isEmpty ? .modeMissing : refused
        // A stale decision shows the record as it is now, with the choices that still apply.
        let fresh =
          failure == .stale
          ? (try? await req.catalogAPI.fetchCombinedReview(
            type: target.type, recordID: target.recordID, token: token)) ?? view
          : view
        return try await render(
          req, target: target, view: fresh, meta: meta,
          state: CombinedPageState(form: form, error: failure, markNew: failure == .stale))
      }
    }
  }

  private func render(
    _ req: Request, target: Target, view: CombinedReviewView, meta: PageMeta,
    state: CombinedPageState
  ) async throws -> Response {
    let base = "\(req.basePath)/review-queue/\(target.type)/\(target.recordID)/combined"
    let context = combinedReviewContext(
      view, type: target.type, backURL: "\(req.basePath)/review-queue?type=\(target.type)",
      actionURL: base, table: I18n.table(for: req), user: LeafUser(target.user), meta: meta,
      state: state)
    let response = try await req.view.render("review-queue/combined", context)
      .encodeResponse(for: req)
    response.status = state.error?.httpStatus ?? .ok
    return response
  }
}
