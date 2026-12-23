import Foundation
import Tracing
import Vapor

/// Accepts and rejections of volumes that stopped partway (add-web-volume-submission, task 3.4):
/// resume repeats the stored plan, cancel drops one that has not passed its commit point. Editor
/// and admin only.
struct UnfinishedReviewsController: RouteCollection {
  /// Plans read to find one; the list is short, and catalog-api has no lookup by volume.
  private static let pageSize = 100

  func boot(routes: RoutesBuilder) throws {
    let path = routes.grouped("review-queue", "unfinished")
    path.get(use: list)
    path.post(":volumeID", ":version", "resume", use: resume)
    path.post(":volumeID", ":version", "cancel", use: cancel)
  }

  private enum Access {
    case reviewer(SessionUser)
    case redirect(Response)
  }

  private func access(_ req: Request, meta: PageMeta) async throws -> Access {
    guard let user = await req.currentUser else {
      return .redirect(req.redirect(to: meta.loginURL))
    }
    guard canReview(user.roles) else { throw Abort(.forbidden) }
    return .reviewer(user)
  }

  @Sendable
  func list(req: Request) async throws -> Response {
    try await withSpan("unfinished-reviews") { _ in
      let meta = await PageMeta.make(req)
      switch try await access(req, meta: meta) {
      case .redirect(let redirect): return redirect
      case .reviewer(let user): return try await render(req, user: user, meta: meta, error: nil)
      }
    }
  }

  @Sendable
  func resume(req: Request) async throws -> Response {
    try await act(req, span: "unfinished-resume") { client, plan, token in
      try await client.resumePlan(plan, token: token)
    }
  }

  @Sendable
  func cancel(req: Request) async throws -> Response {
    try await act(req, span: "unfinished-cancel") { client, plan, token in
      try await client.cancelPlan(plan, token: token)
    }
  }

  /// Finds the plan named in the path and applies `action` to it. A plan that is no longer listed
  /// is reported as gone, not repeated from stale page data.
  private func act(
    _ req: Request, span: String,
    _ action:
      @escaping @Sendable (CatalogAPIClientService, UnfinishedPlan, String) async throws ->
      UnfinishedOutcome
  ) async throws -> Response {
    try await withSpan(span) { _ in
      let meta = await PageMeta.make(req)
      let user: SessionUser
      switch try await access(req, meta: meta) {
      case .redirect(let redirect): return redirect
      case .reviewer(let found): user = found
      }
      guard let volumeID = req.parameters.get("volumeID"),
        let version = req.parameters.get("version", as: Int.self)
      else { throw Abort(.badRequest) }
      let page = try await req.catalogAPI.fetchUnfinishedPlans(
        start: 0, limit: Self.pageSize, token: user.accessToken)
      guard let plan = page.items.first(where: { $0.recordId == volumeID && $0.version == version })
      else { return try await render(req, user: user, meta: meta, error: .notFound) }
      let outcome: UnfinishedOutcome
      do {
        outcome = try await action(req.catalogAPI, plan, user.accessToken)
      } catch {
        req.logger.warning("\(span): no answer: \(error)")
        outcome = .failed(.outcomeUnknown)
      }
      switch outcome {
      case .done:
        await req.catalogAPI.forgetReviewQueueTotals(reviewer: user.sub)
        return req.redirect(to: "\(req.basePath)/review-queue/unfinished")
      case .failed(let failure):
        return try await render(req, user: user, meta: meta, error: failure)
      }
    }
  }

  private func render(
    _ req: Request, user: SessionUser, meta: PageMeta, error: UnfinishedFailure?
  ) async throws -> Response {
    let table = I18n.table(for: req)
    async let totals = req.catalogAPI.fetchReviewQueueTotals(
      reviewer: user.sub, token: user.accessToken, limit: .seconds(3))
    var page: UnfinishedPage?
    do {
      page = try await req.catalogAPI.fetchUnfinishedPlans(
        start: 0, limit: Self.pageSize, token: user.accessToken)
    } catch {
      req.logger.warning("unfinished-reviews: list failed: \(error)")
    }
    let base = "\(req.basePath)/review-queue"
    let counts = await totals
    let plans = (page?.items ?? []).map { plan in
      let path = "\(plan.recordId)/\(plan.version)"
      return LeafUnfinishedPlan(
        title: plan.recordId, volumeID: plan.recordId, version: plan.version,
        actionLabel: table["unfinished.action_\(plan.action)"] ?? plan.action,
        startedBy: submitterLabel(plan.startedBy), entryCount: plan.decisions.count,
        canCancel: plan.canCancel, resumeURL: "\(base)/unfinished/\(path)/resume",
        cancelURL: "\(base)/unfinished/\(path)/cancel",
        reviewURL: "\(base)/volumes/\(plan.recordId)/versions/\(plan.version)")
    }
    let context = UnfinishedContext(
      tabs: reviewQueueTabs(
        basePath: req.basePath, table: table, counts: counts, unfinished: page?.total,
        active: "unfinished"),
      plans: plans, hasPlans: !plans.isEmpty, loadFailed: page == nil,
      errorMessage: error.flatMap { table[$0.messageKey] } ?? "", hasError: error != nil,
      retryURL: "\(base)/unfinished", backURL: "\(base)?type=volume", user: LeafUser(user),
      meta: meta)
    let view = try await req.view.render("review-queue/unfinished", context)
    let response = try await view.encodeResponse(for: req)
    response.status = error?.httpStatus ?? .ok
    return response
  }
}
