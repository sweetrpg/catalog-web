import Foundation
import NIOConcurrencyHelpers
import Testing
import Vapor
import VaporTesting

@testable import App

@Suite("Combined review page")
struct CombinedReviewTests: CombinedReviewFixture {
  @Test("a reviewer sees every slot, its proposals, who made them, and the live-change warning")
  func rendersSlots() async throws {
    try await withFake { app, seen in
      try register(app, roles: ["editor"])
      try await app.testing().test(.GET, "review-queue/volume/vol-1/combined") { res in
        #expect(res.status == .ok)
        let body = res.body.string
        #expect(body.contains("Rusthaven 2e") && body.contains("Rust Haven"))
        #expect(body.contains("(Version 5)") && body.contains("(Version 6)"))
        #expect(body.contains("Changed since the base of: Version 6"))
        #expect(body.contains("Publishers"))
        #expect(body.contains("<em>Remove</em>"))
        #expect(body.contains("Additions: 1. Removals: 1. Changed since the base: 1."))
        // Only the list entry the live record lacks is marked as an addition.
        #expect(body.components(separatedBy: #"tag-neutral">Add</span>"#).count == 2)
        #expect(body.contains("Not on the list"))
        #expect(body.contains("zzz_unknown"))
        #expect(body.contains("Alpha, Beta"))
        #expect(body.contains("per-1"))
        #expect(body.contains("not finished"))
        let v5 = try #require(body.range(of: "Version 5: "))
        let v6 = try #require(body.range(of: "Version 6: "))
        #expect(v5.lowerBound < v6.lowerBound)
        #expect(body.contains("Keep the current value"))
        // The line a submission removes offers Keep this, and nothing is preselected.
        #expect(body.contains("Keep this</label>"))
        #expect(!body.contains(" checked"))
      }
      let call = seen.withLockedValue { $0.first }
      #expect(call?.path == "/volumes/vol-1/review")
      #expect(call?.authorization == "tok-9")
    }
  }

  @Test("an entry shows the other pending volumes that use it, not this one")
  func entryShowsOtherUsers() async throws {
    let pending = """
      {"items":[{"record":{"recordId":"per-1","version":1,"name":"Ann"},
      "usedBy":[{"id":"vol-1","version":1,"title":"This one"},{"id":"vol-2","version":3,"title":"Other one"}],
      "usedByTotal":2}],"total":1}
      """
    try await withFake(pending: pending) { app, _ in
      try register(app, roles: ["editor"])
      try await app.testing().test(.GET, "review-queue/volume/vol-1/combined") { res in
        #expect(res.status == .ok)
        let body = res.body.string
        #expect(body.contains(#"<a href="/volumes/vol-2/versions/3">Other one</a>"#))
        #expect(!body.contains("This one"))
      }
    }
  }

  @Test(
    "each record type reads its own plural route",
    arguments: [
      ("publisher", "/publishers/x-1/review"), ("studio", "/studios/x-1/review"),
      ("person", "/persons/x-1/review"), ("license", "/licenses/x-1/review"),
    ])
  func routesPerType(type: String, path: String) async throws {
    try await withFake { app, seen in
      try register(app, roles: ["admin"])
      try await app.testing().test(.GET, "review-queue/\(type)/x-1/combined") {
        #expect($0.status == .ok)
      }
      #expect(seen.withLockedValue { $0.first?.path } == path)
    }
  }

  @Test(
    "an unknown type or an unsafe record ID is refused before any API call",
    arguments: ["review-queue/book/x-1/combined", "review-queue/volume/a.b/combined"])
  func refusesBadPaths(path: String) async throws {
    try await withFake { app, seen in
      try register(app, roles: ["editor"])
      try await app.testing().test(.GET, path) { #expect($0.status == .notFound) }
      #expect(seen.withLockedValue { $0.isEmpty })
    }
  }

  @Test("an anonymous visitor is sent to sign in, and a non-reviewer is refused")
  func access() async throws {
    try await withFake { app, seen in
      try register(app, roles: nil)
      try await app.testing().test(.GET, "review-queue/volume/vol-1/combined") {
        #expect($0.status == .seeOther)
        #expect($0.headers.first(name: .location)?.hasPrefix("/auth/login?return_to=") == true)
      }
      #expect(seen.withLockedValue { $0.isEmpty })
    }
    try await withFake { app, seen in
      try register(app, roles: ["submitter"])
      try await app.testing().test(.GET, "review-queue/volume/vol-1/combined") {
        #expect($0.status == .forbidden)
      }
      #expect(seen.withLockedValue { $0.isEmpty })
    }
  }

  @Test(
    "catalog-api failures map to not found or bad gateway",
    arguments: [(HTTPStatus.notFound, HTTPStatus.notFound), (.internalServerError, .badGateway)])
  func upstreamFailures(upstream: HTTPStatus, expected: HTTPStatus) async throws {
    try await withFake(status: upstream, body: "{}") { app, _ in
      try register(app, roles: ["editor"])
      try await app.testing().test(.GET, "review-queue/volume/vol-1/combined") {
        #expect($0.status == expected)
      }
    }
  }

  @Test("slot text reads each JSON shape")
  func jsonText() {
    #expect(JSONValue.null.text == "")
    #expect(JSONValue.number(3).text == "3")
    #expect(JSONValue.number(2.5).text == "2.5")
    #expect(JSONValue.bool(true).text == "true")
    #expect(JSONValue.array([.string("a"), .null, .string("b")]).text == "a, b")
    #expect(
      JSONValue.object(["role": .string("Author"), "person": .string("p1")]).text
        == "person: p1, role: Author")
  }

  // MARK: deciding

  @Test("a complete form posts one decision with the token, choices, modes, notes, and entries")
  func decides() async throws {
    try await withFake { app, seen in
      try register(app, roles: ["editor"])
      app.memoryCache = NIOLockedValueBox([:])
      app.get("seed") { req async -> String in
        await req.cacheService.set(
          "catalog:review-queue-totals", value: ["volume": 3], ttlSeconds: 60)
        return "ok"
      }
      app.get("totals") { req async -> String in
        let totals: [String: Int]? = await req.cacheService.get("catalog:review-queue-totals")
        return totals == nil ? "gone" : "kept"
      }
      try await app.testing().test(.GET, "seed") { _ in }
      var form = try completeForm(modes: ["m_6": "return", "m_99": "remove", "m_5": "bogus"])
      form["n_6"] = "  Needs a clearer title  "
      try await submit(app, form: form) { res in
        #expect(res.status == .seeOther)
        #expect(res.headers.first(name: .location) == "/review-queue?type=volume")
      }
      let post = try #require(seen.withLockedValue { $0.last })
      #expect(post.method == "POST" && post.path == "/volumes/vol-1/review")
      #expect(post.authorization == "tok-9")
      let sent = try JSONDecoder().decode(CombinedDecisionBody.self, from: Data(post.body.utf8))
      #expect(sent.token == "abc")
      #expect(
        sent.choices == [
          CombinedChoiceBody(field: "title", key: nil, option: 1),
          CombinedChoiceBody(field: "publisher_ids", key: "pub-9", option: -1),
          CombinedChoiceBody(field: "tags", key: "horror", option: 0),
          CombinedChoiceBody(field: "zzz_unknown", key: nil, option: 0),
        ])
      #expect(sent.modes == ["6": "return"])
      #expect(sent.notes == ["6": "Needs a clearer title"])
      #expect(
        sent.decisions == [
          EntryDecision(type: "person", id: "per-1", decision: "publish", comment: nil)
        ])
      try await app.testing().test(.GET, "totals") { #expect($0.body.string == "gone") }
    }
  }

  @Test("a field with no choice re-renders as 422 with the other choices kept and posts nothing")
  func missingChoice() async throws {
    try await withFake { app, seen in
      try register(app, roles: ["editor"])
      var form = try completeForm()
      form["c_2"] = nil
      try await submit(app, form: form) { res in
        #expect(res.status == .unprocessableEntity)
        #expect(res.body.string.contains("Choose a value for every field"))
        #expect(res.body.string.contains("name=\"c_0\" value=\"1\" required checked"))
      }
      #expect(seen.withLockedValue { $0.allSatisfy { $0.method == "GET" } })
    }
  }

  @Test("an entry with no decision re-renders as 422 and posts nothing")
  func missingEntryDecision() async throws {
    try await withFake { app, seen in
      try register(app, roles: ["editor"])
      var form = try completeForm()
      form["decision_person_per-1"] = nil
      try await submit(app, form: form) { res in
        #expect(res.status == .unprocessableEntity)
        #expect(res.body.string.contains("every new entry"))
      }
      #expect(seen.withLockedValue { $0.allSatisfy { $0.method == "GET" } })
    }
  }

  @Test("a form from an older token reloads, keeps matching choices, and marks the rest new")
  func staleToken() async throws {
    try await withFake { app, seen in
      try register(app, roles: ["editor"])
      var form = try completeForm(token: "old")
      form["sig_3"] = "gone"
      try await submit(app, form: form) { res in
        #expect(res.status == .unprocessableEntity)
        let body = res.body.string
        #expect(body.contains("changed since the page loaded"))
        #expect(body.contains("name=\"c_0\" value=\"1\" required checked"))
        #expect(body.contains("New since you opened this page"))
      }
      #expect(seen.withLockedValue { $0.allSatisfy { $0.method == "GET" } })
    }
  }

  @Test(
    "catalog-api refusals re-render as 422 with their own message",
    arguments: [
      (HTTPStatus.conflict, "changed since the page loaded"),
      (.badRequest, "needs a return or remove choice"),
      (.forbidden, "review this record"),
      (.internalServerError, "could not complete"),
    ])
  func refusals(status: HTTPStatus, message: String) async throws {
    try await withFake(post: FakePost(status: status, body: #"{"error":"x"}"#)) { app, _ in
      try register(app, roles: ["editor"])
      try await submit(app, form: try completeForm()) { res in
        #expect(res.status == .unprocessableEntity)
        #expect(res.body.string.contains(message))
      }
    }
  }

  @Test("a rejected token sends the reviewer to sign in")
  func signIn() async throws {
    try await withFake(post: FakePost(status: .unauthorized, body: "{}")) { app, _ in
      try register(app, roles: ["editor"])
      try await submit(app, form: try completeForm()) { res in
        #expect(res.status == .seeOther)
        #expect(res.headers.first(name: .location)?.hasPrefix("/auth/login?return_to=") == true)
      }
    }
  }

  @Test("a decision whose credits are incomplete returns to the record's review page")
  func creditsIncomplete() async throws {
    try await withFake(post: FakePost(body: #"{"version":5,"creditsIncomplete":true}"#)) { app, _ in
      try register(app, roles: ["editor"])
      try await submit(app, form: try completeForm()) { res in
        #expect(res.status == .seeOther)
        #expect(res.headers.first(name: .location) == "/review-queue/volume/vol-1/combined")
      }
    }
  }

  @Test("posting as a non-reviewer or an anonymous visitor reaches no API")
  func postAccess() async throws {
    for (roles, expected) in [(["submitter"], HTTPStatus.forbidden), (nil, .seeOther)] {
      try await withFake { app, seen in
        try register(app, roles: roles)
        try await submit(app, form: try completeForm()) { #expect($0.status == expected) }
        #expect(seen.withLockedValue { $0.isEmpty })
      }
    }
  }

  @Test("a submission's mode and note come from the form, and only for known versions")
  func formParsing() throws {
    var raw = [
      "token": "t", "m_5": "remove", "m_6": "keep", "n_5": String(repeating: "x", count: 3000),
    ]
    raw["sig_0"] = "a"
    raw["c_0"] = "2"
    raw["sig_1"] = "b"
    raw["c_1"] = "-5"
    let form = CombinedForm(raw)
    #expect(form.modes == [5: "remove"])
    #expect(form.notes[5]?.count == CombinedForm.maxNoteLength)
    #expect(form.choices == ["a": 2])
    #expect(form.signatures == ["a", "b"])
  }

  @Test("a slot's signature changes with its options")
  func signatures() throws {
    let slots = try view.slots
    #expect(Set(slots.map(slotSignature)).count == slots.count)
    #expect(slotSignature(slots[0]) == slotSignature(slots[0]))
  }

  @Test("null lists, a missing token, and missing flags still render")
  func nullsAndMissing() async throws {
    let json = """
      {"current":2,"submissions":null,"slots":[
      {"field":"title","kind":"value","current":"A","proposals":null,"liveChanged":null},
      {"field":"notes","proposals":[{"content":"B","by":null}]}],"entries":null}
      """
    try await withFake(body: json) { app, _ in
      try register(app, roles: ["editor"])
      try await app.testing().test(.GET, "review-queue/volume/vol-1/combined") { res in
        #expect(res.status == .ok)
        #expect(res.body.string.contains("Current version 2"))
        #expect(res.body.string.contains(">B"))
      }
    }
  }

  @Test("an unreadable catalog-api body is a bad gateway, not a server error")
  func unreadable() async throws {
    try await withFake(body: #"{"slots":{"not":"a list"}}"#) { app, _ in
      try register(app, roles: ["editor"])
      try await app.testing().test(.GET, "review-queue/volume/vol-1/combined") {
        #expect($0.status == .badGateway)
      }
    }
  }

  @Test("cover and sample slots show their asset ids, and odd content shapes do not break the page")
  func imageAndOddSlots() async throws {
    let json = """
      {"current":1,"submissions":[],"entries":[],"slots":[
      {"field":"cover_asset_id","kind":"value","current":"vol-1","proposals":[{"content":"stg-9","by":[2]}]},
      {"field":"sample_asset_ids","kind":"value","current":null,
      "proposals":[{"content":["stg-1","stg-2"],"by":[2]}]},
      {"field":"systems","kind":"value","current":{"titles":"not a list"},
      "proposals":[{"content":7,"by":[2]}]}]}
      """
    try await withFake(body: json) { app, _ in
      try register(app, roles: ["editor"])
      try await app.testing().test(.GET, "review-queue/volume/vol-1/combined") { res in
        #expect(res.status == .ok)
        let body = res.body.string
        #expect(body.contains("Cover image") && body.contains("stg-9"))
        #expect(body.contains("Sample images") && body.contains("stg-1, stg-2"))
        #expect(body.contains("titles: not a list"))
        #expect(body.contains("> 7 <span"))
      }
    }
  }

  @Test("a viewer is refused and an anonymous visitor is sent to sign in before any path check")
  func accessOrder() async throws {
    try await withFake { app, seen in
      try register(app, roles: ["viewer"])
      try await app.testing().test(.GET, "review-queue/volume/vol-1/combined") {
        #expect($0.status == .forbidden)
      }
      #expect(seen.withLockedValue { $0.isEmpty })
    }
    try await withFake { app, _ in
      try register(app, roles: nil)
      try await app.testing().test(.GET, "review-queue/book/a.b/combined") {
        #expect($0.status == .seeOther)
      }
    }
  }

  @Test("a record that has no edits waiting at submit goes back to the queue with a notice")
  func preFetchGone() async throws {
    try await withFake(gets: [.notFound]) { app, seen in
      try register(app, roles: ["editor"])
      try await submit(app, form: try completeForm()) { res in
        #expect(res.status == .seeOther)
        #expect(
          res.headers.first(name: .location) == "/review-queue?type=volume&notice=combined_gone")
      }
      #expect(seen.withLockedValue { $0.allSatisfy { $0.method == "GET" } })
    }
  }

  @Test("an expired session at submit goes to sign in, not an error page")
  func preFetchSignIn() async throws {
    try await withFake(gets: [.unauthorized]) { app, seen in
      try register(app, roles: ["editor"])
      try await submit(app, form: try completeForm()) { res in
        #expect(res.status == .seeOther)
        #expect(res.headers.first(name: .location)?.hasPrefix("/auth/login?return_to=") == true)
      }
      #expect(seen.withLockedValue { $0.allSatisfy { $0.method == "GET" } })
    }
  }

  @Test("a record that cannot be read at submit re-renders as 422 and posts nothing")
  func preFetchFails() async throws {
    for status in [HTTPStatus.internalServerError, .forbidden, .badGateway] {
      try await withFake(gets: [status]) { app, seen in
        try register(app, roles: ["editor"])
        try await submit(app, form: try completeForm()) { res in
          #expect(res.status == .unprocessableEntity)
          #expect(res.body.string.contains("could not be read"))
        }
        #expect(seen.withLockedValue { $0.allSatisfy { $0.method == "GET" } })
      }
    }
  }

  @Test("a double submit lands on the queue both times, and the decision is posted once")
  func doubleSubmit() async throws {
    try await withFake(gets: [.ok, .notFound]) { app, seen in
      try register(app, roles: ["editor"])
      let form = try completeForm()
      try await submit(app, form: form) {
        #expect($0.headers.first(name: .location) == "/review-queue?type=volume")
      }
      try await submit(app, form: form) {
        #expect($0.status == .seeOther)
        #expect($0.headers.first(name: .location)?.contains("notice=combined_gone") == true)
      }
      #expect(seen.withLockedValue { $0.filter { $0.method == "POST" }.count } == 1)
    }
  }

  @Test("a view with no token posts nothing")
  func emptyToken() async throws {
    let json = viewJSON.replacingOccurrences(of: #""token":"abc","#, with: "")
    try await withFake(body: json) { app, seen in
      try register(app, roles: ["editor"])
      try await submit(app, form: try completeForm(token: "")) { res in
        #expect(res.status == .unprocessableEntity)
        #expect(res.body.string.contains("could not complete"))
      }
      #expect(seen.withLockedValue { $0.allSatisfy { $0.method == "GET" } })
    }
  }

  @Test("any 2xx from catalog-api counts as decided")
  func anyTwoXX() async throws {
    for status in [HTTPStatus.accepted, .noContent] {
      try await withFake(post: FakePost(status: status, body: "")) { app, _ in
        try register(app, roles: ["editor"])
        try await submit(app, form: try completeForm()) { #expect($0.status == .seeOther) }
      }
    }
  }

  @Test("a repeated form field is not read as a stale form")
  func duplicatedFields() async throws {
    try await withFake { app, seen in
      try register(app, roles: ["editor"])
      var form = try completeForm()
      if case .body(let body) = parseCombinedDecision(try view, form: CombinedForm(form)) {
        form["preview_fp"] = decisionFingerprint(body)
      }
      var pairs = form.map { "\($0.key)=\($0.value)" }
      pairs.append("token=abc")
      var headers = HTTPHeaders()
      headers.contentType = .urlEncodedForm
      try await app.testing().test(
        .POST, "review-queue/volume/vol-1/combined", headers: headers,
        body: ByteBuffer(string: pairs.joined(separator: "&"))
      ) { #expect($0.status == .seeOther) }
      #expect(seen.withLockedValue { $0.contains { $0.method == "POST" } })
    }
  }

  @Test("an entry comment longer than the form allows is cut before it is sent")
  func entryCommentClamped() async throws {
    try await withFake { app, seen in
      try register(app, roles: ["editor"])
      var form = try completeForm()
      form["comment_person_per-1"] = String(repeating: "c", count: 900)
      try await submit(app, form: form) { #expect($0.status == .seeOther) }
      let post = try #require(seen.withLockedValue { $0.last })
      let sent = try JSONDecoder().decode(CombinedDecisionBody.self, from: Data(post.body.utf8))
      #expect(sent.decisions?.first?.comment?.count == CombinedForm.maxCommentLength)
    }
  }

  @Test("the queue shows the already-decided notice only when one is set")
  func queueNotice() async throws {
    var bodies: [String] = []
    try await withApp { app in
      app.views.use(.leaf)
      I18n.ensureLoaded()
      app.get("q") { req async throws -> View in
        let on = req.query[String.self, at: "on"] == "1"
        let table = I18n.table(for: req)
        return try await req.view.render(
          "review-queue/list",
          ReviewQueueContext(
            type: "volume", typeLabel: "Volumes", tabs: [], items: [], hasItems: false,
            loadFailed: false, retryURL: "",
            pagination: makePagination(
              totalCount: 0, page: 1, basePath: "", path: "/review-queue", query: [:]),
            noticeMessage: on ? (table["review_queue.notice_combined_gone"] ?? "") : "",
            hasNotice: on, user: nil, meta: await PageMeta.make(req)))
      }
      for flag in ["1", "0"] {
        try await app.testing().test(.GET, "q?on=\(flag)") { bodies.append($0.body.string) }
      }
    }
    #expect(bodies[0].contains("no edits waiting for review"))
    #expect(!bodies[1].contains("no edits waiting for review"))
  }

  @Test("a concurrent submit that loses to another one lands on the queue with the notice")
  func concurrentLoser() async throws {
    for status in [HTTPStatus.notFound] {
      try await withFake(gets: [.ok], post: FakePost(status: status, body: "{}")) { app, seen in
        try register(app, roles: ["editor"])
        try await submit(app, form: try completeForm()) { res in
          #expect(res.status == .seeOther)
          #expect(
            res.headers.first(name: .location) == "/review-queue?type=volume&notice=combined_gone")
        }
        #expect(seen.withLockedValue { $0.contains { $0.method == "POST" } })
      }
    }
  }

  @Test("a read that drops the connection at submit shows the unreadable page and posts nothing")
  func transportErrorOnRead() async throws {
    try await withFake(dropGet: true) { app, seen in
      try register(app, roles: ["editor"])
      try await submit(app, form: try completeForm()) { res in
        #expect(res.status == .unprocessableEntity)
        #expect(res.body.string.contains("could not be read"))
      }
      #expect(seen.withLockedValue { $0.allSatisfy { $0.method == "GET" } })
    }
  }

  @Test("a post that drops the connection says the outcome is unknown and keeps the choices")
  func transportErrorOnPost() async throws {
    try await withFake(post: FakePost(drop: true)) { app, _ in
      try register(app, roles: ["editor"])
      try await submit(app, form: try completeForm()) { res in
        #expect(res.status == .unprocessableEntity)
        #expect(res.body.string.contains("may have been applied"))
        #expect(res.body.string.contains("name=\"c_0\" value=\"1\" required checked"))
      }
    }
  }

  @Test("a 409 reloads the record as it is now, keeping unchanged choices and marking new ones")
  func conflictShowsChangedRecord() async throws {
    let changed =
      viewJSON
      .replacingOccurrences(of: #""token":"abc""#, with: #""token":"def""#)
      .replacingOccurrences(of: "Rusthaven 2e", with: "Rusthaven Third")
    try await withFake(bodies: [viewJSON, changed], post: FakePost(status: .conflict, body: "{}")) {
      app, _ in
      try register(app, roles: ["editor"])
      try await submit(app, form: try completeForm()) { res in
        #expect(res.status == .unprocessableEntity)
        let body = res.body.string
        #expect(body.contains("Rusthaven Third"))
        #expect(!body.contains("Rusthaven 2e"))
        #expect(body.contains("value=\"def\""))
        #expect(body.contains("New since you opened this page"))
        #expect(body.contains("name=\"c_1\" value=\"-1\" required checked"))
        #expect(!body.contains("name=\"c_0\" value=\"1\" required checked"))
      }
    }
  }
}

@Suite("Combined review change counts")
struct CombinedReviewCountTests {
  private func counts(_ slots: String) throws -> (additions: Int, removals: Int, live: Int) {
    let json = #"{"current":1,"slots":[\#(slots)]}"#
    return changeCounts(try JSONDecoder().decode(CombinedReviewView.self, from: Data(json.utf8)))
  }

  @Test("removing an item the live record lacks counts as nothing")
  func noOpRemovalIsNotCounted() throws {
    let result = try counts(
      #"{"field":"tags","key":"x","kind":"item","current":null,"proposals":[{"content":null,"by":[2]}]}"#
    )
    #expect(result.removals == 0 && result.additions == 0)
  }

  @Test("a scalar proposed as null counts as a removal when the record has a value")
  func scalarNullIsRemoval() throws {
    let result = try counts(
      #"{"field":"title","kind":"value","current":"Rusthaven","proposals":[{"content":null,"by":[2]}]}"#
    )
    #expect(result.removals == 1 && result.additions == 0)
  }

  @Test("a slot with two proposals counts once, and a removal beside an edit still counts")
  func twoProposalsCountOnce() throws {
    let result = try counts(
      #"{"field":"title","kind":"value","current":"A","proposals":[{"content":"B","by":[2]},{"content":null,"by":[3]}],"liveChanged":[3]}"#
        + #",{"field":"publisher_ids","key":"p","kind":"item","proposals":[{"content":"p","by":[2]},{"content":"p","by":[3]}]}"#
    )
    #expect(result.removals == 1)
    #expect(result.additions == 1)
    #expect(result.live == 1)
  }
}
