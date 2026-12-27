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
      let ready: Ready
      switch try await check(req, target: target, meta: meta) {
      case .response(let response): return response
      case .ready(let found): ready = found
      }
      if ready.form.raw["intent"] == "preview" {
        return try await preview(
          req, target: target, view: ready.view, meta: meta, form: ready.form, body: ready.body,
          fingerprint: decisionFingerprint(ready.body))
      }
      return try await apply(req, target: target, meta: meta, ready: ready)
    }
  }

  /// A posted decision read against the record it was made on.
  private struct Ready {
    let view: CombinedReviewView
    let form: CombinedForm
    let body: CombinedDecisionBody
  }

  private enum Checked {
    case ready(Ready)
    /// The submit ends here: a redirect, or the form re-rendered with its error.
    case response(Response)
  }

  /// Reads the record the form was built from and checks the form against it. Without the record
  /// nothing can be checked or posted, so each way the read can fail has its own ending.
  private func check(_ req: Request, target: Target, meta: PageMeta) async throws -> Checked {
    let loaded: CatalogAPIClientService.CombinedLoad
    do {
      loaded = try await req.catalogAPI.loadCombinedReview(
        type: target.type, recordID: target.recordID, token: target.user.accessToken)
    } catch {
      req.logger.warning("combined-review-decide: could not read the record: \(error)")
      loaded = .failed
    }
    let view: CombinedReviewView
    switch loaded {
    case .view(let found): view = found
    case .signInRequired: return .response(req.redirect(to: meta.loginURL))
    case .notFound:
      // The record has no edits waiting: a first submit already settled it (a double click) or
      // someone else did.
      return .response(goneRedirect(req, target))
    case .failed:
      return .response(try await renderUnavailable(req, target: target, meta: meta))
    }
    let form = CombinedForm(await formFields(req))
    func rendered(_ state: CombinedPageState) async throws -> Checked {
      .response(try await render(req, target: target, view: view, meta: meta, state: state))
    }
    switch parseCombinedDecision(view, form: form) {
    case .body(let body): return .ready(Ready(view: view, form: form, body: body))
    case .stale:
      return try await rendered(CombinedPageState(form: form, error: .stale, markNew: true))
    case .failed(let failure):
      return try await rendered(CombinedPageState(form: form, error: failure))
    }
  }

  private func goneRedirect(_ req: Request, _ target: Target) -> Response {
    req.redirect(to: "\(req.basePath)/review-queue?type=\(target.type)&notice=combined_gone")
  }

  /// Sends the decision, only if a preview of exactly these choices was just shown.
  private func apply(_ req: Request, target: Target, meta: PageMeta, ready: Ready) async throws
    -> Response
  {
    guard ready.form.raw["preview_fp"] == decisionFingerprint(ready.body) else {
      return try await render(
        req, target: target, view: ready.view, meta: meta,
        state: CombinedPageState(form: ready.form, error: .previewRequired))
    }
    let outcome: CombinedOutcome
    do {
      outcome = try await req.catalogAPI.decideCombinedReview(
        type: target.type, recordID: target.recordID, body: ready.body,
        token: target.user.accessToken)
    } catch {
      req.logger.warning("combined-review-decide: no answer: \(error)")
      outcome = .failed(.outcomeUnknown)
    }
    switch outcome {
    case .done(let creditsIncomplete):
      await req.catalogAPI.forgetReviewQueueTotals(reviewer: target.user.sub)
      // An unfinished decision is resumed from the page itself, which says so.
      return req.redirect(
        to: creditsIncomplete
          ? "\(req.basePath)/review-queue/\(target.type)/\(target.recordID)/combined"
          : "\(req.basePath)/review-queue?type=\(target.type)")
    case .signInRequired:
      return req.redirect(to: meta.loginURL)
    case .failed(.notFound):
      // Another submit settled the record between the read and this post.
      return goneRedirect(req, target)
    case .failed(let refused):
      return try await refusal(
        refused, req: req, target: target, view: ready.view, meta: meta, form: ready.form,
        body: ready.body)
    }
  }

  /// Shows what a decision would do, stored nowhere. Failures end as they do for Apply.
  private func preview(
    _ req: Request, target: Target, view: CombinedReviewView, meta: PageMeta, form: CombinedForm,
    body: CombinedDecisionBody, fingerprint: String
  ) async throws -> Response {
    let shown: CombinedPreviewOutcome
    do {
      shown = try await req.catalogAPI.previewCombinedReview(
        type: target.type, recordID: target.recordID, body: body, token: target.user.accessToken)
    } catch {
      req.logger.warning("combined-review-preview: no answer: \(error)")
      shown = .failed(.unavailable)
    }
    switch shown {
    case .preview(let preview):
      return try await render(
        req, target: target, view: view, meta: meta,
        state: CombinedPageState(
          form: form, modeRequired: Set(preview.versionsNeedingMode), preview: preview,
          fingerprint: fingerprint))
    case .signInRequired:
      return req.redirect(to: meta.loginURL)
    case .failed(.notFound):
      return req.redirect(
        to: "\(req.basePath)/review-queue?type=\(target.type)&notice=combined_gone")
    case .failed(let refused):
      return try await refusal(
        refused, req: req, target: target, view: view, meta: meta, form: form, body: body)
    }
  }

  /// Re-renders the form for a refusal from catalog-api, to a preview or a decision alike.
  private func refusal(
    _ refused: CombinedFailure, req: Request, target: Target, view: CombinedReviewView,
    meta: PageMeta, form: CombinedForm, body: CombinedDecisionBody
  ) async throws -> Response {
    let failure = refused == .invalidChoice && body.modes.isEmpty ? .modeMissing : refused
    // A stale decision shows the record as it is now, with the choices that still apply. If
    // the record cannot be read again, the page that was posted from is shown with the error.
    let fresh =
      failure == .stale
      ? (try? await req.catalogAPI.fetchCombinedReview(
        type: target.type, recordID: target.recordID, token: target.user.accessToken)) ?? view
      : view
    return try await render(
      req, target: target, view: fresh, meta: meta,
      state: CombinedPageState(form: form, error: failure, markNew: failure == .stale))
  }

  /// The form fields, the last value winning when a name repeats.
  private func formFields(_ req: Request) async -> [String: String] {
    if let fields = try? req.content.decode([String: [String]].self) {
      return fields.compactMapValues(\.last)
    }
    return (try? req.content.decode([String: String].self)) ?? [:]
  }

  /// The record could not be read, so the decision was not checked or sent.
  private func renderUnavailable(_ req: Request, target: Target, meta: PageMeta) async throws
    -> Response
  {
    let context = CombinedUnavailableContext(
      backURL: "\(req.basePath)/review-queue/\(target.type)/\(target.recordID)/combined",
      user: LeafUser(target.user), meta: meta)
    let response = try await req.view.render("review-queue/combined-unavailable", context)
      .encodeResponse(for: req)
    response.status = formErrorStatus
    return response
  }

  private func render(
    _ req: Request, target: Target, view: CombinedReviewView, meta: PageMeta,
    state: CombinedPageState
  ) async throws -> Response {
    let base = "\(req.basePath)/review-queue/\(target.type)/\(target.recordID)/combined"
    // Other pending volumes using an entry, so the reviewer sees who a decision touches.
    let used = await entryUsers(
      view.entries.map { PendingReference(type: $0.type, id: $0.id, state: $0.state) },
      excluding: target.recordID, req: req, token: target.user.accessToken)
    let context = combinedReviewContext(
      view, type: target.type, backURL: "\(req.basePath)/review-queue?type=\(target.type)",
      actionURL: base, table: I18n.table(for: req), user: LeafUser(target.user), meta: meta,
      state: state, used: used)
    let response = try await req.view.render("review-queue/combined", context)
      .encodeResponse(for: req)
    response.status = state.error?.httpStatus ?? .ok
    return response
  }
}
