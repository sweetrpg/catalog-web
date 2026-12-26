import Foundation
import Testing
import VaporTesting

@testable import App

@Suite("Volume rejection")
struct VolumeRejectTests {
  private let entries = [
    PendingReference(type: "publisher", id: "pub-1", state: "submitted"),
    PendingReference(type: "person", id: "per-2", state: "returned"),
    PendingReference(type: "studio", id: "stu-3", state: "published"),
  ]

  private func form(
    _ fields: [String: String], markers: [String] = ["publisher_pub-1", "person_per-2"]
  )
    -> [String: String]
  {
    var result = fields
    for marker in markers { result["entry_\(marker)"] = "1" }
    return result
  }

  private let complete = [
    "mode": "return", "note": " fix the cover ",
    "decision_publisher_pub-1": "reject_return", "decision_person_per-2": "keep",
    "comment_publisher_pub-1": "duplicate",
  ]

  @Test("a returned entry offers keep and remove; a published one nothing")
  func choicesByState() {
    #expect(rejectEntryChoices(forState: "returned") == ["keep", "reject_remove"])
    #expect(rejectEntryChoices(forState: "submitted").count == 4)
    #expect(rejectEntryChoices(forState: "published").isEmpty)
  }

  @Test("a complete form gives the mode, a trimmed note, and one decision per entry")
  func parsesCompleteForm() {
    #expect(
      parseRejection(entries: entries, form: form(complete))
        == .rejection(
          mode: "return", note: "fix the cover",
          decisions: [
            EntryDecision(
              type: "publisher", id: "pub-1", decision: "reject_return", comment: "duplicate"),
            EntryDecision(type: "person", id: "per-2", decision: "keep", comment: nil),
          ]))
  }

  @Test(
    "no mode, an unknown mode, or a bad entry choice is incomplete",
    arguments: [
      ["mode": ""], ["mode": "delete"], ["decision_person_per-2": "publish"],
      ["decision_publisher_pub-1": "approve"],
    ])
  func incompleteForms(change: [String: String]) {
    var fields = complete
    for (key, value) in change { fields[key] = value }
    #expect(parseRejection(entries: entries, form: form(fields)) == .incomplete)
  }

  @Test("a missing mode is incomplete even when everything else is set")
  func modeNeverDefaults() {
    var fields = complete
    fields["mode"] = nil
    #expect(parseRejection(entries: entries, form: form(fields)) == .incomplete)
  }

  @Test("entries that changed between render and submit make the form stale")
  func staleWhenEntriesChange() {
    let now = [PendingReference(type: "license", id: "lic-9", state: "submitted")]
    #expect(parseRejection(entries: now, form: form(complete)) == .stale)
  }

  @Test("the request body carries the mode, note, and decisions catalog-api expects")
  func bodyShape() throws {
    let body = RejectVolumeBody(
      mode: "remove", note: nil,
      decisions: [EntryDecision(type: "publisher", id: "p", decision: "keep", comment: nil)])
    let json = try #require(
      try JSONSerialization.jsonObject(with: JSONEncoder().encode(body)) as? [String: Any])
    #expect(json["mode"] as? String == "remove")
    #expect((json["decisions"] as? [[String: Any]])?.first?["decision"] as? String == "keep")
  }

  @Test("the rejection screen sends a visitor with no session to log in")
  func anonymousIsRedirected() async throws {
    try await withApp { app in
      app.views.use(.leaf)
      try app.register(collection: VolumeRejectController())
      try await app.testing().test(.GET, "review-queue/volumes/vol-9/versions/1/reject") { res in
        #expect(res.status == .seeOther)
      }
      try await app.testing().test(.POST, "review-queue/volumes/vol-9/versions/1/reject") { res in
        #expect(res.status == .seeOther)
      }
    }
  }

  private func render(form: [String: String] = [:], withEntries: Bool = true) async throws -> String
  {
    var body = ""
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-reject") { req async throws -> View in
        let table = I18n.table(for: req)
        let rows = (withEntries ? entries : []).map { ref in
          let key = entryFieldKey(ref)
          let choices = rejectEntryChoices(forState: ref.state)
          return LeafReviewEntry(
            key: key, type: ref.type, typeLabel: ref.type, id: ref.id, state: ref.state,
            hasChoices: !choices.isEmpty,
            choices: choices.map {
              LeafEntryChoice(
                value: $0, label: table["volume_reject.choice_\($0)"] ?? $0,
                isSelected: ($0 == (form["decision_\(key)"] ?? "keep")))
            },
            comment: "",
            usedBy: [LeafPendingUse(title: "Other Volume", url: "/volumes/v2/versions/1")],
            hasUsedBy: true, usedByMore: 2, usedByMoreText: "and 2 more")
        }
        return try await req.view.render(
          "review-queue/volume-reject",
          VolumeRejectContext(
            volumeID: "vol-9",
            version: LeafVersionDetail(testVersion(version: 1, state: "submitted")),
            modes: rejectModes.map {
              LeafRejectMode(
                value: $0, label: table["volume_reject.mode_\($0)"] ?? $0,
                isSelected: form["mode"] == $0)
            },
            note: "", entries: rows, hasEntries: withEntries,
            actionURL: "/review-queue/volumes/vol-9/versions/1/reject",
            backURL: "/review-queue/volumes/vol-9/versions/1", errorMessage: "", hasError: false,
            user: nil, meta: await PageMeta.make(req)))
      }
      try await app.testing().test(.GET, "test-reject") { body = $0.body.string }
    }
    return body
  }

  @Test("no mode is preselected and every entry starts on keep in review")
  func defaults() async throws {
    let body = try await render()
    #expect(body.contains(#"name="mode" value="return" required>"#))
    #expect(body.contains(#"name="mode" value="remove" required>"#))
    #expect(body.contains(#"name="decision_publisher_pub-1" value="keep" required checked"#))
    #expect(!body.contains(#"value="reject_remove" required checked"#))
  }

  @Test("an entry lists the other submissions using it beside its choices")
  func listsSharedUsers() async throws {
    let body = try await render()
    #expect(body.contains("Also used by these submissions"))
    #expect(body.contains(#"<a href="/volumes/v2/versions/1">Other Volume</a>"#))
    #expect(body.contains("and 2 more"))
  }

  @Test("a published entry has no controls")
  func publishedEntryHasNoControls() async throws {
    let body = try await render()
    #expect(!body.contains(#"name="decision_studio_stu-3""#))
  }

  @Test("the submit button asks first through the hosted confirm dialog")
  func submitIsConfirmed() async throws {
    let body = try await render()
    #expect(body.contains(#"data-confirm-dialog="reject-volume-dialog""#))
    #expect(body.contains(#"<dialog id="reject-volume-dialog""#))
    #expect(body.contains("data-confirm-host"))
    #expect(body.contains("confirm-dialog.js"))
  }

  @Test("the form has a Cancel link back to the review screen")
  func cancelReturnsToReview() async throws {
    let body = try await render()
    #expect(
      body.contains(
        #"<a class="btn btn-secondary" href="/review-queue/volumes/vol-9/versions/1">Cancel</a>"#))
  }

  @Test("the submit button and the dialog's confirm button use the destructive style")
  func destructiveStyle() async throws {
    let body = try await render()
    #expect(body.contains(#"class="btn btn-danger" data-confirm-dialog="reject-volume-dialog""#))
    #expect(body.contains(#"class="btn btn-danger" data-confirm-accept"#))
    let form = try #require(body.range(of: "<form method=\"post\""))
    #expect(!body[form.lowerBound...].contains("btn-primary"))
  }

  @Test("the dialog keeps the Discard dialog's order: keep first, confirm last")
  func dialogOrder() async throws {
    let body = try await render()
    let keep = try #require(body.range(of: "data-confirm-cancel"))
    let confirm = try #require(body.range(of: "data-confirm-accept"))
    #expect(keep.lowerBound < confirm.lowerBound)
  }

  @Test("the dialog's stylesheet is loaded on the page")
  func loadsDialogStyles() async throws {
    #expect(try await render().contains("/static/css/catalog/edit.css"))
  }

  @Test("a volume with no new entries says so instead of showing nothing")
  func noEntriesNotice() async throws {
    #expect(try await render(withEntries: false).contains("no new entries to decide on"))
    #expect(!(try await render()).contains("no new entries to decide on"))
  }

  @Test("the form's own buttons run Cancel then Reject, like the dialog's keep then confirm")
  func formButtonOrder() async throws {
    let body = try await render()
    let cancel = try #require(body.range(of: ">Cancel</a>"))
    let reject = try #require(body.range(of: #"data-confirm-dialog="reject-volume-dialog""#))
    #expect(cancel.lowerBound < reject.lowerBound)
  }
}
