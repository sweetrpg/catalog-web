import Foundation
import Testing
import VaporTesting

@testable import App

@Suite("Volume review")
struct VolumeReviewTests {
  private let entries = [
    PendingReference(type: "publisher", id: "pub-1", state: "submitted"),
    PendingReference(type: "person", id: "per-2", state: "returned"),
    PendingReference(type: "studio", id: "stu-3", state: "published"),
  ]

  @Test("a submitted entry offers four choices, a returned one two, a published one none")
  func choicesByState() {
    #expect(entryDecisionChoices(forState: "submitted").count == 4)
    #expect(entryDecisionChoices(forState: "returned") == ["leave_out", "reject_remove"])
    #expect(entryDecisionChoices(forState: "published").isEmpty)
  }

  @Test("a complete form gives one decision per entry that has a choice, trimmed comments only")
  func parsesCompleteForm() {
    let decisions = parseEntryDecisions(
      entries: entries,
      form: [
        "decision_0": "publish", "comment_0": "  ",
        "decision_1": "reject_remove", "comment_1": " duplicate ",
      ])
    #expect(
      decisions == [
        EntryDecision(type: "publisher", id: "pub-1", decision: "publish", comment: nil),
        EntryDecision(type: "person", id: "per-2", decision: "reject_remove", comment: "duplicate"),
      ])
  }

  @Test(
    "a missing, unknown, or not-allowed choice fails the whole form",
    arguments: [
      ["decision_1": "reject_remove"],
      ["decision_0": "publish"],
      ["decision_0": "approve", "decision_1": "leave_out"],
      ["decision_0": "publish", "decision_1": "publish"],
    ])
  func rejectsIncompleteForm(form: [String: String]) {
    #expect(parseEntryDecisions(entries: entries, form: form) == nil)
  }

  @Test(
    "catalog-api responses map to outcomes",
    arguments: [
      (HTTPStatus.ok, "{\"version\":2,\"state\":\"live\"}", ReviewOutcome.done),
      (.conflict, "{\"error\":\"decisions_required\"}", .failed(.decisionsRequired)),
      (.conflict, "{\"error\":\"stale_review\"}", .failed(.staleReview)),
      (.conflict, "{\"error\":\"review_in_progress\"}", .failed(.reviewInProgress)),
      (.badRequest, "{\"error\":\"whole_version_only\"}", .failed(.invalidRequest)),
      (.forbidden, "", .failed(.forbidden)),
      (.notFound, "", .failed(.notFound)),
      (.gatewayTimeout, "", .failed(.outcomeUnknown)),
      (.internalServerError, "", .failed(.unavailable)),
    ])
  func classifiesOutcome(status: HTTPStatus, body: String, expected: ReviewOutcome) {
    #expect(ReviewOutcome.classify(status: status, body: Data(body.utf8)) == expected)
  }

  @Test("every failure has a message string in the English table")
  func failureMessagesExist() {
    if I18n.tables.isEmpty { try? I18n.loadTables() }
    let table = I18n.tables["en"] ?? [:]
    for failure in ReviewFailure.allCases {
      #expect(table[failure.messageKey] != nil, "\(failure.messageKey)")
    }
  }

  @Test("the review screen sends a visitor with no session to log in")
  func anonymousIsRedirected() async throws {
    try await withApp { app in
      app.views.use(.leaf)
      try app.register(collection: VolumeReviewController())
      try await app.testing().test(.GET, "review-queue/volumes/vol-9/versions/1") { res in
        #expect(res.status == .seeOther)
      }
      try await app.testing().test(.POST, "review-queue/volumes/vol-9/versions/1/accept") { res in
        #expect(res.status == .seeOther)
      }
    }
  }

  private func renderScreen(error: ReviewFailure? = nil) async throws -> String {
    var body = ""
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-review") { req async throws -> View in
        let table = I18n.table(for: req)
        let rows = entries.enumerated().map { index, ref in
          let choices = entryDecisionChoices(forState: ref.state)
          return LeafReviewEntry(
            index: index, type: ref.type, typeLabel: ref.type, id: ref.id, state: ref.state,
            hasChoices: !choices.isEmpty,
            choices: choices.map {
              LeafEntryChoice(value: $0, label: table["volume_review.choice_\($0)"] ?? $0)
            },
            usedBy: [], hasUsedBy: false)
        }
        return try await req.view.render(
          "review-queue/volume",
          VolumeReviewContext(
            volumeID: "vol-9",
            version: LeafVersionDetail(testVersion(version: 1, state: "submitted")),
            entries: rows, hasEntries: true,
            actionURL: "/review-queue/volumes/vol-9/versions/1/accept",
            backURL: "/review-queue?type=volume",
            errorMessage: error.flatMap { table[$0.messageKey] } ?? "", hasError: error != nil,
            user: nil, meta: await PageMeta.make(req)))
      }
      try await app.testing().test(.GET, "test-review") { body = $0.body.string }
    }
    return body
  }

  @Test("no choice is preselected and every choice is required")
  func nothingPreselected() async throws {
    let body = try await renderScreen()
    #expect(body.contains(#"name="decision_0" value="publish" required"#))
    #expect(body.contains(#"name="decision_1" value="reject_remove" required"#))
    #expect(!body.contains("checked"))
  }

  @Test("a returned entry has two choices and a published one is shown without any")
  func choicesFollowState() async throws {
    let body = try await renderScreen()
    #expect(body.components(separatedBy: #"name="decision_1""#).count - 1 == 2)
    #expect(!body.contains(#"name="decision_2""#))
  }

  @Test("a refused review shows its message in an alert")
  func showsError() async throws {
    let body = try await renderScreen(error: .staleReview)
    #expect(body.contains(#"role="alert""#))
    #expect(body.contains("changed since this page loaded"))
  }
}
