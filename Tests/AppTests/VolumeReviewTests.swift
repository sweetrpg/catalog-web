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

  private func form(
    _ choices: [String: String], markers: [String] = ["publisher_pub-1", "person_per-2"]
  )
    -> [String: String]
  {
    var result = choices
    for marker in markers { result["entry_\(marker)"] = "1" }
    return result
  }

  @Test("a complete form gives one decision per entry that has a choice, trimmed comments only")
  func parsesCompleteForm() {
    let parsed = parseEntryDecisions(
      entries: entries,
      form: form([
        "decision_publisher_pub-1": "publish", "comment_publisher_pub-1": "  ",
        "decision_person_per-2": "reject_remove", "comment_person_per-2": " duplicate ",
      ]))
    #expect(
      parsed
        == .decisions([
          EntryDecision(type: "publisher", id: "pub-1", decision: "publish", comment: nil),
          EntryDecision(
            type: "person", id: "per-2", decision: "reject_remove", comment: "duplicate"),
        ]))
  }

  @Test(
    "a missing, unknown, or not-allowed choice leaves the form incomplete",
    arguments: [
      ["decision_person_per-2": "reject_remove"],
      ["decision_publisher_pub-1": "publish"],
      ["decision_publisher_pub-1": "approve", "decision_person_per-2": "leave_out"],
      ["decision_publisher_pub-1": "publish", "decision_person_per-2": "publish"],
    ])
  func rejectsIncompleteForm(choices: [String: String]) {
    #expect(parseEntryDecisions(entries: entries, form: form(choices)) == .incomplete)
  }

  @Test("a choice follows its entry when the reference list changes between render and submit")
  func staleWhenEntriesChange() {
    // Rendered with pub-1 and per-2; by submit pub-1 was published elsewhere and a new license
    // appeared, so the same positions now hold different entries.
    let now = [
      PendingReference(type: "person", id: "per-2", state: "returned"),
      PendingReference(type: "license", id: "lic-9", state: "submitted"),
    ]
    let submitted = form([
      "decision_publisher_pub-1": "reject_remove", "decision_person_per-2": "leave_out",
    ])
    #expect(parseEntryDecisions(entries: now, form: submitted) == .stale)
  }

  @Test("a form from a client that sent no entry markers is stale, not applied by position")
  func staleWithoutMarkers() {
    #expect(
      parseEntryDecisions(entries: entries, form: ["decision_publisher_pub-1": "publish"])
        == .stale)
  }

  /// Statuses the ingress's errors middleware replaces with the generic error page.
  private static let interceptedStatuses: Set<UInt> = [
    400, 401, 403, 404, 409, 413, 500, 502, 503, 504,
  ]

  @Test(
    "no failure re-renders with a status the ingress would replace",
    arguments: ReviewFailure.allCases)
  func failureStatusesPassTheIngress(failure: ReviewFailure) {
    #expect(!Self.interceptedStatuses.contains(failure.httpStatus.code))
  }

  @Test("entries with unusual IDs still key their own choices")
  func unusualEntryIDs() {
    let odd = [PendingReference(type: "publisher", id: "a b/c&d=e_f", state: "submitted")]
    let parsed = parseEntryDecisions(
      entries: odd,
      form: ["entry_publisher_a b/c&d=e_f": "1", "decision_publisher_a b/c&d=e_f": "publish"])
    #expect(
      parsed
        == .decisions([
          EntryDecision(type: "publisher", id: "a b/c&d=e_f", decision: "publish", comment: nil)
        ]))
  }

  @Test(
    "catalog-api responses map to outcomes",
    arguments: [
      (HTTPStatus.ok, "{\"version\":2,\"state\":\"live\"}", ReviewOutcome.done),
      (.conflict, "{\"error\":\"decisions_required\"}", .failed(.decisionsRequired)),
      (.conflict, "{\"error\":\"stale_review\"}", .failed(.staleReview)),
      (.conflict, "{\"error\":\"review_in_progress\"}", .failed(.reviewInProgress)),
      (.badRequest, "{\"error\":\"whole_version_only\"}", .failed(.invalidRequest)),
      (.badRequest, "{\"error\":\"not_enabled\"}", .failed(.returnNotEnabled)),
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

  private func renderScreen(
    error: ReviewFailure? = nil, selected: String? = nil, withEntries: Bool = true
  ) async throws
    -> String
  {
    var body = ""
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-review") { req async throws -> View in
        let table = I18n.table(for: req)
        let rows = (withEntries ? entries : []).map { ref in
          let choices = entryDecisionChoices(forState: ref.state)
          return LeafReviewEntry(
            key: entryFieldKey(ref), type: ref.type, typeLabel: ref.type, id: ref.id,
            state: ref.state, hasChoices: !choices.isEmpty,
            choices: choices.map {
              LeafEntryChoice(
                value: $0, label: table["volume_review.choice_\($0)"] ?? $0,
                isSelected: ref.type == "person" && $0 == selected)
            },
            comment: ref.type == "person" && selected != nil ? "keep it" : "", usedBy: [],
            hasUsedBy: false)
        }
        return try await req.view.render(
          "review-queue/volume",
          VolumeReviewContext(
            volumeID: "vol-9",
            version: LeafVersionDetail(testVersion(version: 1, state: "submitted")),
            entries: rows, hasEntries: withEntries,
            actionURL: "/review-queue/volumes/vol-9/versions/1/accept",
            rejectURL: "/review-queue/volumes/vol-9/versions/1/reject",
            backURL: "/review-queue?type=volume", submitter: "Pat", submitterTitle: "auth0|abc",
            hasSubmitter: true,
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
    #expect(body.contains(#"name="decision_publisher_pub-1" value="publish" required"#))
    #expect(body.contains(#"name="decision_person_per-2" value="reject_remove" required"#))
    #expect(!body.contains("checked"))
  }

  @Test("a returned entry has two choices and a published one is shown without any")
  func choicesFollowState() async throws {
    let body = try await renderScreen()
    #expect(body.components(separatedBy: #"name="decision_person_per-2""#).count - 1 == 2)
    #expect(!body.contains(#"name="decision_studio_stu-3""#))
  }

  @Test("a refused review shows its message in an alert")
  func showsError() async throws {
    let body = try await renderScreen(error: .staleReview)
    #expect(body.contains(#"role="alert""#))
    #expect(body.contains("changed since this page loaded"))
  }

  @Test("a failed submit re-renders the reviewer's choice and comment")
  func keepsChoicesOnFailure() async throws {
    let body = try await renderScreen(error: .decisionsRequired, selected: "leave_out")
    #expect(body.contains(#"value="leave_out" required checked"#))
    #expect(body.contains(#"value="keep it""#))
  }

  @Test(
    "Approve and Reject sit above the entry choices, and a volume with no entries still has both")
  func approveAndRejectAtTop() async throws {
    let body = try await renderScreen()
    let approve = try #require(body.range(of: #"form="review-form""#))
    let firstChoice = try #require(body.range(of: "decision_publisher_pub-1"))
    #expect(approve.lowerBound < firstChoice.lowerBound)
    #expect(body.contains("/reject"))
  }

  @Test("the submitter shows as a name with the full id as a tooltip")
  func submitterShown() async throws {
    let body = try await renderScreen()
    #expect(body.contains(#"<span title="auth0|abc">Pat</span>"#))
  }

  @Test("a volume with no new entries still shows Approve and the Reject link")
  func noEntriesStillHasBothActions() async throws {
    let body = try await renderScreen(withEntries: false)
    #expect(body.contains(#"form="review-form""#))
    #expect(body.contains(#"<form id="review-form""#))
    #expect(body.contains(#"href="/review-queue/volumes/vol-9/versions/1/reject""#))
    #expect(!body.contains("decision_"))
  }

  @Test("an accept with no entry decisions sends no decisions key, a plain accept")
  func emptyDecisionsAreOmitted() throws {
    let empty = try JSONSerialization.jsonObject(
      with: JSONEncoder().encode(AcceptWithDecisionsBody(decisions: [])))
    #expect((empty as? [String: Any])?.keys.contains("decisions") == false)
    let some = try JSONSerialization.jsonObject(
      with: JSONEncoder().encode(
        AcceptWithDecisionsBody(decisions: [
          EntryDecision(type: "publisher", id: "p", decision: "publish", comment: nil)
        ])))
    #expect((some as? [String: Any])?.keys.contains("decisions") == true)
  }
}
