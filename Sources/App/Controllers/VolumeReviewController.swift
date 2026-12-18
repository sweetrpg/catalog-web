import CatalogAPIClient
import Foundation
import Tracing
import Vapor

/// The single-volume review screen (add-web-volume-submission, task 3.4a): a submitted volume
/// with its new entries and one decision per entry, accepted in one action. Editor and admin only.
struct VolumeReviewController: RouteCollection {
  func boot(routes: RoutesBuilder) throws {
    let path = routes.grouped("review-queue", "volumes", ":volumeID", "versions", ":version")
    path.get(use: show)
    path.post("accept", use: accept)
  }

  private struct Target {
    let volumeID: String
    let version: Int
    let user: SessionUser
  }

  private enum Resolved {
    case found(Target)
    case redirect(Response)
  }

  /// The route's IDs and a reviewer, or the response that sends the visitor elsewhere.
  private func resolve(_ req: Request, meta: PageMeta) async throws -> Resolved {
    guard let volumeID = req.parameters.get("volumeID"),
      let version = req.parameters.get("version", as: Int.self)
    else { throw Abort(.badRequest) }
    guard let user = await req.currentUser else {
      return .redirect(req.redirect(to: meta.loginURL))
    }
    guard canReview(user.roles) else { throw Abort(.forbidden) }
    return .found(Target(volumeID: volumeID, version: version, user: user))
  }

  @Sendable
  func show(req: Request) async throws -> Response {
    try await withSpan("volume-review") { _ in
      let meta = await PageMeta.make(req)
      switch try await resolve(req, meta: meta) {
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
      switch try await resolve(req, meta: meta) {
      case .redirect(let redirect): return redirect
      case .found(let found): target = found
      }
      let token = target.user.accessToken
      guard
        let item = try await req.catalogAPI.fetchPendingVolumeItem(
          volumeID: target.volumeID, token: token)
      else { throw Abort(.notFound) }
      let form = (try? req.content.decode([String: String].self)) ?? [:]
      guard
        let decisions = parseEntryDecisions(entries: item.references ?? [], form: form)
      else {
        return try await render(
          req, target: target, meta: meta, error: .decisionsRequired, status: .unprocessableEntity)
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
        return req.redirect(to: "\(req.basePath)/review-queue?type=volume")
      case .failed(let failure):
        return try await render(
          req, target: target, meta: meta, error: failure, status: .conflict)
      }
    }
  }

  private func render(
    _ req: Request, target: Target, meta: PageMeta, error: ReviewFailure?,
    status: HTTPStatus = .ok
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
    let entries = (item?.references ?? []).enumerated().map { index, ref in
      let choices = entryDecisionChoices(forState: ref.state)
      return LeafReviewEntry(
        index: index, type: ref.type,
        typeLabel: table["volume_review.type_\(ref.type)"] ?? ref.type,
        id: ref.id, state: ref.state, hasChoices: !choices.isEmpty,
        choices: choices.map {
          LeafEntryChoice(value: $0, label: table["volume_review.choice_\($0)"] ?? $0)
        },
        usedBy: [], hasUsedBy: false)
    }
    let base = "\(req.basePath)/review-queue/volumes/\(target.volumeID)/versions/\(target.version)"
    let context = VolumeReviewContext(
      volumeID: target.volumeID, version: LeafVersionDetail(attributes), entries: entries,
      hasEntries: !entries.isEmpty, actionURL: "\(base)/accept",
      backURL: "\(req.basePath)/review-queue?type=volume",
      errorMessage: error.flatMap { table[$0.messageKey] } ?? "", hasError: error != nil,
      user: LeafUser(target.user), meta: meta)
    let view = try await req.view.render("review-queue/volume", context)
    let response = try await view.encodeResponse(for: req)
    response.status = status
    return response
  }
}
