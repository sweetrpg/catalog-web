import Foundation
import Tracing
import Vapor

/// The reviewer queue (add-web-volume-submission, task 3.4): everything awaiting review, by type.
/// Editor and admin only. The page lists; deciding happens on the review screens.
struct ReviewQueueController: RouteCollection {
  /// The signed-in visitor; tests supply their own.
  var resolveUser: @Sendable (Request) async -> SessionUser? = { await $0.currentUser }

  /// How long a page waits on each of its side lookups; tests on a busy runner lengthen it.
  var sectionTimeout: Duration = .seconds(3)

  /// How many edited records one page lists; the rest are counted, not paged.
  static let editsLimit = 50

  func boot(routes: RoutesBuilder) throws {
    routes.get("review-queue", use: queue)
  }

  @Sendable
  func queue(req: Request) async throws -> Response {
    try await withSpan("review-queue") { _ in
      let meta = await PageMeta.make(req)
      guard let user = await resolveUser(req) else {
        return req.redirect(to: meta.loginURL)
      }
      guard canReview(user.roles) else { throw Abort(.forbidden) }

      let requested = req.query[String.self, at: "type"] ?? "volume"
      let type = reviewQueueTypes.contains(requested) ? requested : "volume"
      let requestedPage = req.query[Int.self, at: "page"] ?? 1
      let table = I18n.table(for: req)

      async let totals = req.catalogAPI.fetchReviewQueueTotals(
        reviewer: user.sub, token: user.accessToken, limit: sectionTimeout)
      // Bounded like the totals: a slow answer is a failed section, never a stalled queue.
      let client = req.catalogAPI
      async let edits: PendingEditsLoad =
        await withTimeout(sectionTimeout) {
          await client.fetchPendingEdits(
            type: type, start: 0, limit: Self.editsLimit, token: user.accessToken)
        } ?? .failed
      var page: PendingQueuePage?
      do {
        page = try await req.catalogAPI.fetchPendingQueue(
          type: type, start: pageStartOffset(requestedPage), limit: browsePageSize,
          token: user.accessToken)
      } catch {
        req.logger.warning("review-queue: pending list failed for \(type): \(error)")
      }
      let counts = await totals
      let editsLoad = await edits
      if editsLoad == .signInRequired { return req.redirect(to: meta.loginURL) }
      // Only a known notice is shown; the query value is never echoed.
      let notice =
        req.query[String.self, at: "notice"] == "combined_gone"
        ? (table["review_queue.notice_combined_gone"] ?? "") : ""

      var editRows: [LeafPendingEdit] = []
      var editsMore = 0
      if case .page(let editsPage) = editsLoad {
        editRows = editsPage.items.compactMap {
          LeafPendingEdit($0, type: type, basePath: req.basePath, table: table)
        }
        editsMore = editsPage.notReturned
      }

      let context = ReviewQueueContext(
        type: type, typeLabel: table["review_queue.type_\(type)"] ?? type,
        tabs: reviewQueueTabs(
          basePath: req.basePath, table: table, counts: counts,
          unfinished: counts?[unfinishedTabType],
          active: type),
        items: (page?.items ?? []).map {
          LeafPendingItem($0, type: type, basePath: req.basePath)
        },
        hasItems: !(page?.items ?? []).isEmpty, loadFailed: page == nil,
        retryURL: "\(req.basePath)/review-queue?type=\(type)",
        pagination: makePagination(
          totalCount: page?.total ?? 0, page: requestedPage, basePath: req.basePath,
          path: "/review-queue", query: ["type": type]),
        noticeMessage: notice, hasNotice: !notice.isEmpty, edits: editRows,
        hasEdits: !editRows.isEmpty, editsMore: editsMore, editsFailed: editsLoad == .failed,
        user: LeafUser(user), meta: meta)
      let view = try await req.view.render("review-queue/list", context)
      return try await view.encodeResponse(for: req)
    }
  }
}
