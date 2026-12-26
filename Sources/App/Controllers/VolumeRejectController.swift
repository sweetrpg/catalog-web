import CatalogAPIClient
import Foundation
import Tracing
import Vapor

/// Rejecting a submitted volume (add-web-volume-submission, task 3.4f): a mode (return for changes
/// or remove), an optional note, and a choice for each of its new entries, in one action. No mode
/// is preselected; every entry starts on "keep in review". Editor and admin only.
struct VolumeRejectController: RouteCollection {
  var resolveUser: @Sendable (Request) async -> SessionUser? = { await $0.currentUser }

  func boot(routes: RoutesBuilder) throws {
    let path = routes.grouped(
      "review-queue", "volumes", ":volumeID", "versions", ":version", "reject")
    path.get(use: show)
    path.post(use: reject)
  }

  @Sendable
  func show(req: Request) async throws -> Response {
    try await withSpan("volume-reject") { _ in
      let meta = await PageMeta.make(req)
      switch try await VolumeReviewController.resolve(req, meta: meta, user: resolveUser) {
      case .redirect(let redirect): return redirect
      case .found(let target):
        return try await render(req, target: target, meta: meta, error: nil, form: [:])
      }
    }
  }

  @Sendable
  func reject(req: Request) async throws -> Response {
    try await withSpan("volume-reject-submit") { _ in
      let meta = await PageMeta.make(req)
      let target: VolumeReviewController.Target
      switch try await VolumeReviewController.resolve(req, meta: meta, user: resolveUser) {
      case .redirect(let redirect): return redirect
      case .found(let found): target = found
      }
      let token = target.user.accessToken
      guard
        let item = try await req.catalogAPI.fetchPendingVolumeItem(
          volumeID: target.volumeID, token: token)
      else { throw Abort(.notFound) }
      let form = (try? req.content.decode([String: String].self)) ?? [:]
      let body: RejectVolumeBody
      switch parseRejection(entries: item.references ?? [], form: form) {
      case .rejection(let mode, let note, let decisions):
        body = RejectVolumeBody(mode: mode, note: note, decisions: decisions)
      case .stale:
        // The entries changed, so earlier choices no longer map to what is on screen.
        return try await render(req, target: target, meta: meta, error: .staleReview, form: [:])
      case .incomplete:
        return try await render(
          req, target: target, meta: meta, error: .decisionsRequired, form: form)
      }
      let outcome: ReviewOutcome
      do {
        outcome = try await req.catalogAPI.rejectVolume(
          volumeID: target.volumeID, version: target.version, body: body, token: token)
      } catch {
        req.logger.warning("volume-reject-submit: no answer: \(error)")
        outcome = .failed(.outcomeUnknown)
      }
      switch outcome {
      case .done:
        await req.catalogAPI.forgetReviewQueueTotals(reviewer: target.user.sub)
        return req.redirect(to: "\(req.basePath)/review-queue?type=volume")
      case .failed(let failure):
        return try await render(req, target: target, meta: meta, error: failure, form: form)
      }
    }
  }

  private func render(
    _ req: Request, target: VolumeReviewController.Target, meta: PageMeta,
    error: ReviewFailure?, form: [String: String]
  ) async throws -> Response {
    let token = target.user.accessToken
    let attributes: VolumeVersionAttributes
    do {
      attributes = try await req.catalogAPI.fetchVolumeVersion(
        volumeID: target.volumeID, version: target.version, token: token)
    } catch let failure as CatalogAPIError where failure.statusCode == 404 {
      throw Abort(.notFound)
    }
    let item = try await req.catalogAPI.fetchPendingVolumeItem(
      volumeID: target.volumeID, token: token)
    let table = I18n.table(for: req)
    let used = await entryUsers(
      item?.references ?? [], excluding: target.volumeID, req: req, token: token)
    let entries = (item?.references ?? []).map { ref in
      let key = entryFieldKey(ref)
      let choices = rejectEntryChoices(forState: ref.state)
      return LeafReviewEntry(
        key: key, type: ref.type,
        typeLabel: table["volume_review.type_\(ref.type)"] ?? ref.type, id: ref.id,
        state: ref.state, hasChoices: !choices.isEmpty,
        choices: choices.map {
          // Every entry starts on keep, the only choice that changes nothing.
          let chosen = form["decision_\(key)"] ?? "keep"
          return LeafEntryChoice(
            value: $0, label: table["volume_reject.choice_\($0)"] ?? $0, isSelected: chosen == $0)
        },
        comment: form["comment_\(key)"] ?? "", usedBy: used[key]?.uses ?? [],
        hasUsedBy: !(used[key]?.uses.isEmpty ?? true), usedByMore: used[key]?.more ?? 0,
        usedByMoreText: used[key]?.moreText(table) ?? "")
    }
    let base = "\(req.basePath)/review-queue/volumes/\(target.volumeID)/versions/\(target.version)"
    let context = VolumeRejectContext(
      volumeID: target.volumeID, version: LeafVersionDetail(attributes),
      modes: rejectModes.map {
        LeafRejectMode(
          value: $0, label: table["volume_reject.mode_\($0)"] ?? $0, isSelected: form["mode"] == $0)
      },
      note: form["note"] ?? "", entries: entries, hasEntries: !entries.isEmpty,
      actionURL: "\(base)/reject", backURL: base,
      errorMessage: error.flatMap { table[$0.messageKey] } ?? "", hasError: error != nil,
      user: LeafUser(target.user), meta: meta)
    let view = try await req.view.render("review-queue/volume-reject", context)
    let response = try await view.encodeResponse(for: req)
    response.status = error?.httpStatus ?? .ok
    return response
  }
}
