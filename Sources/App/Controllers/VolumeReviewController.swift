import CatalogAPIClient
import Foundation
import Tracing
import Vapor

/// The single-volume review screen (add-web-volume-submission, task 3.4a): a submitted volume
/// with its new entries and one decision per entry, accepted in one action. Editor and admin only.
struct VolumeReviewController: RouteCollection {
  var resolveUser: @Sendable (Request) async -> SessionUser? = { await $0.currentUser }

  func boot(routes: RoutesBuilder) throws {
    let path = routes.grouped("review-queue", "volumes", ":volumeID", "versions", ":version")
    path.get(use: show)
    path.post("accept", use: accept)
  }

  struct Target {
    let volumeID: String
    let version: Int
    let user: SessionUser
  }

  enum Resolved {
    case found(Target)
    case redirect(Response)
  }

  /// The route's IDs and a reviewer, or the response that sends the visitor elsewhere.
  static func resolve(
    _ req: Request, meta: PageMeta, user resolveUser: @Sendable (Request) async -> SessionUser?
  ) async throws -> Resolved {
    guard let volumeID = req.parameters.get("volumeID"),
      let version = req.parameters.get("version", as: Int.self)
    else { throw Abort(.badRequest) }
    guard let user = await resolveUser(req) else {
      return .redirect(req.redirect(to: meta.loginURL))
    }
    guard canReview(user.roles) else { throw Abort(.forbidden) }
    return .found(Target(volumeID: volumeID, version: version, user: user))
  }

  @Sendable
  func show(req: Request) async throws -> Response {
    try await withSpan("volume-review") { _ in
      let meta = await PageMeta.make(req)
      switch try await Self.resolve(req, meta: meta, user: resolveUser) {
      case .redirect(let redirect): return redirect
      case .found(let target):
        return try await render(req, target: target, meta: meta, error: nil)
      }
    }
  }

  @Sendable
  func accept(req: Request) async throws -> Response {
    try await withSpan("volume-review-accept") { _ in
      let meta = await PageMeta.make(req)
      let target: Target
      switch try await Self.resolve(req, meta: meta, user: resolveUser) {
      case .redirect(let redirect): return redirect
      case .found(let found): target = found
      }
      let token = target.user.accessToken
      guard
        let item = try await req.catalogAPI.fetchPendingVolumeItem(
          volumeID: target.volumeID, token: token)
      else { throw Abort(.notFound) }
      let form = (try? req.content.decode([String: String].self)) ?? [:]
      let decisions: [EntryDecision]
      switch parseEntryDecisions(entries: item.references ?? [], form: form) {
      case .decisions(let parsed): decisions = parsed
      case .stale:
        // The entries changed, so earlier choices no longer map to what is on screen.
        return try await render(req, target: target, meta: meta, error: .staleReview, form: [:])
      case .incomplete:
        return try await render(
          req, target: target, meta: meta, error: .decisionsRequired, form: form)
      }
      let outcome: ReviewOutcome
      do {
        outcome = try await req.catalogAPI.acceptVolume(
          volumeID: target.volumeID, version: target.version, decisions: decisions, token: token)
      } catch {
        req.logger.warning("volume-review-accept: no answer: \(error)")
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
    _ req: Request, target: Target, meta: PageMeta, error: ReviewFailure?,
    form: [String: String] = [:]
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
      return LeafReviewEntry(
        key: key, type: ref.type,
        typeLabel: table["volume_review.type_\(ref.type)"] ?? ref.type, id: ref.id,
        state: ref.state, hasChoices: !entryDecisionChoices(forState: ref.state).isEmpty,
        choices: entryDecisionChoices(forState: ref.state).map {
          LeafEntryChoice(
            value: $0, label: table["volume_review.choice_\($0)"] ?? $0,
            isSelected: form["decision_\(key)"] == $0)
        },
        comment: form["comment_\(key)"] ?? "", usedBy: used[key]?.uses ?? [],
        hasUsedBy: !(used[key]?.uses.isEmpty ?? true), usedByMore: used[key]?.more ?? 0,
        usedByMoreText: used[key]?.moreText(table) ?? "")
    }
    let base = "\(req.basePath)/review-queue/volumes/\(target.volumeID)/versions/\(target.version)"
    let who = submitterDisplay(
      name: item?.record.submittedByName, id: item?.record.submittedBy ?? attributes.submittedBy)
    let context = VolumeReviewContext(
      volumeID: target.volumeID, version: LeafVersionDetail(attributes), entries: entries,
      hasEntries: !entries.isEmpty, actionURL: "\(base)/accept", rejectURL: "\(base)/reject",
      backURL: "\(req.basePath)/review-queue?type=volume", submitter: who.label,
      submitterTitle: who.title, hasSubmitter: !who.label.isEmpty,
      errorMessage: error.flatMap { table[$0.messageKey] } ?? "", hasError: error != nil,
      user: LeafUser(target.user), meta: meta)
    let view = try await req.view.render("review-queue/volume", context)
    let response = try await view.encodeResponse(for: req)
    response.status = error?.httpStatus ?? .ok
    return response
  }
}
