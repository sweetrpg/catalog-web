import Foundation
import Testing
import VaporTesting

@testable import App

@Suite("Unfinished reviews")
struct UnfinishedReviewsTests {
  // The shape catalog-api's unfinished list returns (server/unfinished_bundles.go).
  private let json = """
    {"items":[
    {"record_id":"vol-9","version":2,"state":"submitted","action":"reject","mode":"return",
     "note":"fix the cover","started_by":"auth0|abc","can_cancel":true,
     "decisions":[{"entry_type":"publisher","entry_id":"pub-1","decision":"publish"},
                  {"entry_type":"person","entry_id":"per-2","decision":"keep","comment":"later"}]},
    {"record_id":"vol-4","version":1,"state":"submitted","action":"accept","started_by":"auth0|def",
     "can_cancel":false,
     "decisions":[{"entry_type":"studio","entry_id":"stu-1","decision":"leave_out","comment":""}]}
    ],"total":2}
    """

  private func decode() throws -> UnfinishedPage {
    try JSONDecoder().decode(UnfinishedPage.self, from: Data(json.utf8))
  }

  @Test("the unfinished list decodes with its stored decisions")
  func decodesList() throws {
    let page = try decode()
    #expect(page.total == 2)
    #expect(page.items[0].isRejection)
    #expect(page.items[0].decisions[1].entryId == "per-2")
    #expect(!page.items[1].canCancel)
  }

  @Test("resuming a rejection repeats its mode, note, and decisions")
  func resumeRejectionBody() throws {
    let body = ResumeBody(try #require(try decode().items.first))
    #expect(body.mode == "return")
    #expect(body.note == "fix the cover")
    #expect(
      body.decisions == [
        EntryDecision(type: "publisher", id: "pub-1", decision: "publish", comment: nil),
        EntryDecision(type: "person", id: "per-2", decision: "keep", comment: "later"),
      ])
  }

  @Test("resuming an accept sends only its decisions, with empty comments dropped")
  func resumeAcceptBody() throws {
    let body = ResumeBody(try #require(try decode().items.last))
    #expect(body.mode == nil)
    #expect(body.note == nil)
    #expect(body.decisions.first?.comment == nil)
    let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(body))
    #expect((encoded as? [String: Any])?.keys.sorted() == ["decisions"])
  }

  @Test(
    "catalog-api responses map to outcomes",
    arguments: [
      (HTTPStatus.ok, "{}", UnfinishedOutcome.done),
      (.noContent, "", .done),
      (.notFound, "", .failed(.notFound)),
      (.conflict, "{\"error\":\"cannot_cancel\"}", .failed(.cannotCancel)),
      (.conflict, "{\"error\":\"review_in_progress\"}", .failed(.inProgress)),
      (.conflict, "{\"error\":\"stale_review\"}", .failed(.staleReview)),
      (.conflict, "{\"error\":\"decisions_required\"}", .failed(.decisionsRequired)),
      (.conflict, "{\"error\":\"something_new\"}", .failed(.refused)),
      (.badRequest, "{\"error\":\"reject_mode_required\"}", .failed(.refused)),
      (.forbidden, "", .failed(.forbidden)),
      (.unauthorized, "", .signInRequired),
      (.badRequest, "{\"error\":\"invalid_request\"}", .failed(.notFound)),
      (.gatewayTimeout, "", .failed(.outcomeUnknown)),
      (.internalServerError, "", .failed(.unavailable)),
    ])
  func classifiesOutcome(status: HTTPStatus, body: String, expected: UnfinishedOutcome) {
    #expect(UnfinishedOutcome.classify(status: status, body: Data(body.utf8)) == expected)
  }

  @Test(
    "no failure re-renders with a status the ingress would replace",
    arguments: UnfinishedFailure.allCases)
  func statusesPassTheIngress(failure: UnfinishedFailure) {
    #expect(!ingressInterceptedStatuses.contains(failure.httpStatus.code))
  }

  @Test("every failure has a message string in the English table")
  func failureMessagesExist() {
    I18n.ensureLoaded()
    let table = I18n.tables["en"] ?? [:]
    for failure in UnfinishedFailure.allCases {
      #expect(table[failure.messageKey] != nil, "\(failure.messageKey)")
    }
  }

  @Test("the list and its actions send a visitor with no session to log in")
  func anonymousIsRedirected() async throws {
    try await withApp { app in
      app.views.use(.leaf)
      try app.register(collection: UnfinishedReviewsController())
      try await app.testing().test(.GET, "review-queue/unfinished") {
        #expect($0.status == .seeOther)
      }
      try await app.testing().test(.POST, "review-queue/unfinished/vol-9/2/resume") {
        #expect($0.status == .seeOther)
      }
      try await app.testing().test(.POST, "review-queue/unfinished/vol-9/2/cancel") {
        #expect($0.status == .seeOther)
      }
    }
  }

  private func render(canCancel: Bool) async throws -> String {
    var body = ""
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-unfinished") { req async throws -> View in
        try await req.view.render(
          "review-queue/unfinished",
          UnfinishedContext(
            tabs: [],
            plans: [
              LeafUnfinishedPlan(
                title: "vol-9", volumeID: "vol-9", version: 2, actionLabel: "Reject",
                startedBy: "abc", entryCount: 2, canCancel: canCancel,
                resumeURL: "/review-queue/unfinished/vol-9/2/resume",
                cancelURL: "/review-queue/unfinished/vol-9/2/cancel",
                reviewURL: "/review-queue/volumes/vol-9/versions/2")
            ], hasPlans: true, loadFailed: false, errorMessage: "", hasError: false,
            retryURL: "/review-queue/unfinished", backURL: "/review-queue?type=volume",
            user: nil, meta: await PageMeta.make(req)))
      }
      try await app.testing().test(.GET, "test-unfinished") { body = $0.body.string }
    }
    return body
  }

  @Test("a plan past its commit point can be resumed but not cancelled")
  func cancelOnlyWhenAllowed() async throws {
    let past = try await render(canCancel: false)
    #expect(past.contains("/vol-9/2/resume"))
    #expect(!past.contains("/vol-9/2/cancel"))
    let before = try await render(canCancel: true)
    #expect(before.contains("/vol-9/2/cancel"))
  }

  @Test("cancelling asks first through the hosted confirm dialog")
  func cancelIsConfirmed() async throws {
    let body = try await render(canCancel: true)
    #expect(body.contains(#"data-confirm-dialog="cancel-plan-dialog""#))
    #expect(body.contains(#"<dialog id="cancel-plan-dialog""#))
    #expect(body.contains("data-confirm-host"))
  }

  @Test("a rejection's stored leave_out is sent as keep, an accept's is left alone")
  func leaveOutBecomesKeepOnRejection() throws {
    let rejection = UnfinishedPlan(
      recordId: "v", version: 1, state: "submitted", action: "reject", mode: "remove", note: nil,
      startedBy: "a",
      decisions: [
        StoredDecision(entryType: "studio", entryId: "s", decision: "leave_out", comment: nil)
      ],
      canCancel: true)
    #expect(ResumeBody(rejection).decisions.map(\.decision) == ["keep"])
    let accept = UnfinishedPlan(
      recordId: "v", version: 1, state: "submitted", action: "accept", mode: nil, note: nil,
      startedBy: "a", decisions: rejection.decisions, canCancel: true)
    #expect(ResumeBody(accept).decisions.map(\.decision) == ["leave_out"])
  }
}
