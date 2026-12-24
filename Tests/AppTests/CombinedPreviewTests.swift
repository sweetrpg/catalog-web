import Foundation
import NIOConcurrencyHelpers
import Testing
import Vapor
import VaporTesting

@testable import App

@Suite("Combined review preview")
struct CombinedPreviewTests: CombinedReviewFixture {

  @Test("a preview shows the result and outcomes, posts to the preview route, and offers Apply")
  func previews() async throws {
    try await withFake { app, seen in
      try register(app, roles: ["editor"])
      var form = try completeForm()
      form["intent"] = "preview"
      try await submit(app, form: form, previewed: false) { res in
        #expect(res.status == .ok)
        let body = res.body.string
        #expect(body.contains("A new version is created from your choices."))
        #expect(body.contains("Credits change."))
        #expect(body.contains("The chosen images replace the live ones."))
        #expect(body.contains("Rust Haven"))
        #expect(body.contains("Replaced by another value") && body.contains("Not applied"))
        #expect(body.contains("Accepted in part") && body.contains("Returned for changes"))
        #expect(body.contains("name=\"preview_fp\""))
        #expect(body.contains("value=\"apply\""))
        #expect(body.contains("name=\"c_0\" value=\"1\" required checked"))
      }
      let calls = seen.withLockedValue { $0.map(\.method) }
      #expect(calls.contains("PREVIEW") && !calls.contains("POST"))
      let call = try #require(seen.withLockedValue { $0.first { $0.method == "PREVIEW" } })
      #expect(call.path == "/volumes/vol-1/review/preview" && call.authorization == "tok-9")
    }
  }

  @Test("the page offers Apply only with a preview")
  func applyOnlyAfterPreview() async throws {
    try await withFake { app, _ in
      try register(app, roles: ["editor"])
      try await app.testing().test(.GET, "review-queue/volume/vol-1/combined") {
        #expect($0.body.string.contains("value=\"preview\""))
        #expect(!$0.body.string.contains("value=\"apply\""))
      }
    }
  }

  @Test("apply without a matching preview is refused before anything is posted")
  func applyNeedsMatchingPreview() async throws {
    try await withFake { app, seen in
      try register(app, roles: ["editor"])
      try await submit(app, form: try completeForm(), previewed: false) { res in
        #expect(res.status == .unprocessableEntity)
        #expect(res.body.string.contains("Preview again"))
      }
      var other = try completeForm()
      if case .body(let body) = parseCombinedDecision(try view, form: CombinedForm(other)) {
        other["preview_fp"] = decisionFingerprint(body)
      }
      other["c_0"] = "0"
      try await submit(app, form: other, previewed: false) {
        #expect($0.status == .unprocessableEntity)
      }
      #expect(seen.withLockedValue { $0.allSatisfy { $0.method == "GET" } })
    }
  }

  @Test("the preview headline follows promotedVersion and changesCurrent")
  func previewHeadlines() async throws {
    let cases: [(String, String)] = [
      (#"{"changesCurrent":true,"promotedVersion":5}"#, "Version 5 goes live as it is."),
      (#"{"changesCurrent":true}"#, "A new version is created"),
      (#"{"changesCurrent":false}"#, "Nothing changes. No version is created."),
    ]
    for (json, text) in cases {
      try await withFake(preview: FakePost(body: json)) { app, _ in
        try register(app, roles: ["editor"])
        var form = try completeForm()
        form["intent"] = "preview"
        try await submit(app, form: form, previewed: false) {
          #expect($0.status == .ok)
          #expect($0.body.string.contains(text))
        }
      }
    }
  }

  @Test(
    "preview refusals use the decision's re-renders",
    arguments: [
      (HTTPStatus.conflict, "changed since the page loaded"),
      (.badRequest, "needs a return or remove choice"),
      (.internalServerError, "could not complete"),
    ])
  func previewRefusals(status: HTTPStatus, message: String) async throws {
    try await withFake(preview: FakePost(status: status, body: "{}")) { app, _ in
      try register(app, roles: ["editor"])
      var form = try completeForm()
      form["intent"] = "preview"
      try await submit(app, form: form, previewed: false) {
        #expect($0.status == .unprocessableEntity)
        #expect($0.body.string.contains(message))
      }
    }
  }

  @Test("a preview that finds the record gone, signed out, or unreachable ends like Apply")
  func previewEndings() async throws {
    for (reply, expected) in [
      (FakePost(status: .notFound, body: "{}"), HTTPStatus.seeOther),
      (FakePost(status: .unauthorized, body: "{}"), .seeOther),
      (FakePost(drop: true), .unprocessableEntity),
    ] {
      try await withFake(preview: reply) { app, _ in
        try register(app, roles: ["editor"])
        var form = try completeForm()
        form["intent"] = "preview"
        try await submit(app, form: form, previewed: false) { #expect($0.status == expected) }
      }
    }
  }

  @Test("the fingerprint changes with any choice, mode, note, or entry decision")
  func fingerprints() throws {
    let base = try completeForm()
    func fp(_ form: [String: String]) -> String {
      guard case .body(let body) = parseCombinedDecision(try! view, form: CombinedForm(form)) else {
        return "none"
      }
      return decisionFingerprint(body)
    }
    let original = fp(base)
    var changes: [[String: String]] = []
    var one = base
    one["c_0"] = "0"
    changes.append(one)
    var two = base
    two["m_5"] = "return"
    changes.append(two)
    var three = base
    three["n_5"] = "note"
    changes.append(three)
    var four = base
    four["decision_person_per-1"] = "leave_out"
    changes.append(four)
    for changed in changes { #expect(fp(changed) != original) }
    #expect(fp(base) == original)
  }

  @Test("a preview with null lists, unknown strings, and markup in content renders safely")
  func previewTolerantAndEscaped() async throws {
    let json = """
      {"changesCurrent":true,"result":[{"field":"title","content":"<script>alert(1)</script>"}],
      "submissions":[{"version":5,"state":"brand_new_state","changes":[
      {"field":"title","proposed":null,"outcome":"surprising","result":null}]},
      {"version":6,"state":"returned","changes":null}],"samplesFrom":null}
      """
    try await withFake(preview: FakePost(body: json)) { app, _ in
      try register(app, roles: ["editor"])
      var form = try completeForm()
      form["intent"] = "preview"
      try await submit(app, form: form, previewed: false) { res in
        #expect(res.status == .ok)
        let body = res.body.string
        #expect(!body.contains("<script>alert(1)</script>"))
        #expect(body.contains("&lt;script&gt;"))
        #expect(body.contains("brand_new_state") && body.contains("surprising"))
      }
    }
  }

  @Test("a preview body that is not readable ends as an unavailable 422")
  func previewUnreadable() async throws {
    try await withFake(preview: FakePost(body: "not json")) { app, _ in
      try register(app, roles: ["editor"])
      var form = try completeForm()
      form["intent"] = "preview"
      try await submit(app, form: form, previewed: false) {
        #expect($0.status == .unprocessableEntity)
        #expect($0.body.string.contains("could not complete"))
      }
    }
  }

  @Test("the fingerprint a preview page carries is accepted by Apply, and posts once")
  func previewThenApply() async throws {
    try await withFake { app, seen in
      try register(app, roles: ["editor"])
      var form = try completeForm()
      form["intent"] = "preview"
      var fingerprint = ""
      try await submit(app, form: form, previewed: false) { res in
        let body = res.body.string
        let marker = "name=\"preview_fp\" value=\""
        let start = try #require(body.range(of: marker)).upperBound
        fingerprint = String(body[start...].prefix { $0 != "\"" })
      }
      #expect(!fingerprint.isEmpty)
      var apply = try completeForm()
      apply["intent"] = "apply"
      apply["preview_fp"] = fingerprint
      try await submit(app, form: apply, previewed: false) { #expect($0.status == .seeOther) }
      #expect(seen.withLockedValue { $0.filter { $0.method == "POST" }.count } == 1)
    }
  }

  @Test("a preview missing outcome, field, version, or whole lists still shows")
  func previewMissingParts() async throws {
    let json = """
      {"result":null,"samplesFrom":null,"submissions":[
      {"state":"returned","changes":[{"field":"title"}]},
      {"version":5,"changes":[{"proposed":"<b>x</b>","outcome":"applied","result":"<i>y</i>"}]},
      {"version":6,"state":"rejected","changes":null}]}
      """
    try await withFake(preview: FakePost(body: json)) { app, _ in
      try register(app, roles: ["editor"])
      var form = try completeForm()
      form["intent"] = "preview"
      try await submit(app, form: form, previewed: false) { res in
        #expect(res.status == .ok)
        let body = res.body.string
        #expect(body.contains("Version 5") && body.contains("Version 6"))
        #expect(!body.contains("<b>x</b>") && !body.contains("<i>y</i>"))
        #expect(body.contains("&lt;b&gt;x&lt;/b&gt;"))
      }
    }
  }

  @Test("a preview refused as forbidden re-renders as 422")
  func previewForbidden() async throws {
    try await withFake(preview: FakePost(status: .forbidden, body: "{}")) { app, _ in
      try register(app, roles: ["editor"])
      var form = try completeForm()
      form["intent"] = "preview"
      try await submit(app, form: form, previewed: false) {
        #expect($0.status == .unprocessableEntity)
        #expect($0.body.string.contains("review this record"))
      }
    }
  }

  @Test("a stale preview shows the record as it is now and keeps the choices that still apply")
  func previewStaleKeepsChoices() async throws {
    let changed =
      viewJSON
      .replacingOccurrences(of: #""token":"abc""#, with: #""token":"def""#)
      .replacingOccurrences(of: "Rusthaven 2e", with: "Rusthaven Third")
    try await withFake(
      bodies: [viewJSON, changed], preview: FakePost(status: .conflict, body: "{}")
    ) {
      app, _ in
      try register(app, roles: ["editor"])
      var form = try completeForm()
      form["intent"] = "preview"
      try await submit(app, form: form, previewed: false) { res in
        #expect(res.status == .unprocessableEntity)
        let body = res.body.string
        #expect(body.contains("Rusthaven Third") && body.contains("value=\"def\""))
        #expect(body.contains("New since you opened this page"))
        #expect(body.contains("name=\"c_1\" value=\"-1\" required checked"))
        #expect(!body.contains("name=\"c_0\" value=\"1\" required checked"))
      }
    }
  }

  private let needsModeJSON = """
    {"changesCurrent":true,"submissions":[
    {"version":5,"state":"needs_mode","changes":[]},
    {"version":6,"state":"partially_accepted","changes":[]}]}
    """

  @Test("a preview that says a submission needs a mode marks it and offers no Apply")
  func needsModeBlocksApply() async throws {
    try await withFake(preview: FakePost(body: needsModeJSON)) { app, seen in
      try register(app, roles: ["editor"])
      var form = try completeForm(options: [-1, -1, -1, -1])
      form["intent"] = "preview"
      try await submit(app, form: form, previewed: false) { res in
        #expect(res.status == .ok)
        let body = res.body.string
        #expect(body.contains("choose what happens to it"))
        #expect(body.contains("Nothing from this submission would be applied"))
        #expect(body.contains("name=\"m_5\" value=\"return\" required"))
        #expect(!body.contains("name=\"m_6\" value=\"return\" required"))
        #expect(!body.contains("value=\"apply\""))
        #expect(body.contains("value=\"preview\""))
      }
      #expect(seen.withLockedValue { $0.contains { $0.method == "PREVIEW" } })
      #expect(seen.withLockedValue { !$0.contains { $0.method == "POST" } })
    }
  }

  @Test("with the mode chosen the preview no longer needs one and Apply is offered")
  func modeChosenOffersApply() async throws {
    try await withFake { app, seen in
      try register(app, roles: ["editor"])
      var form = try completeForm(options: [-1, -1, -1, -1], modes: ["m_5": "return"])
      form["intent"] = "preview"
      try await submit(app, form: form, previewed: false) { res in
        #expect(res.status == .ok)
        #expect(res.body.string.contains("value=\"apply\""))
      }
      let call = try #require(seen.withLockedValue { $0.first { $0.method == "PREVIEW" } })
      let sent = try JSONDecoder().decode(CombinedDecisionBody.self, from: Data(call.body.utf8))
      #expect(sent.modes == ["5": "return"])
    }
  }

  @Test("a new, unknown preview state still shows and does not block Apply")
  func unknownStateDoesNotBlock() async throws {
    let json = #"{"submissions":[{"version":5,"state":"something_new","changes":[]}]}"#
    try await withFake(preview: FakePost(body: json)) { app, _ in
      try register(app, roles: ["editor"])
      var form = try completeForm()
      form["intent"] = "preview"
      try await submit(app, form: form, previewed: false) { res in
        #expect(res.body.string.contains("something_new"))
        #expect(res.body.string.contains("value=\"apply\""))
      }
    }
  }

  @Test("a decision sent without a needed mode is refused by catalog-api and says so")
  func applyWithoutModeIsRefused() async throws {
    try await withFake(post: FakePost(status: .badRequest, body: #"{"error":"invalid_choice"}"#)) {
      app, _ in
      try register(app, roles: ["editor"])
      try await submit(app, form: try completeForm(options: [-1, -1, -1, -1])) {
        #expect($0.status == .unprocessableEntity)
        #expect($0.body.string.contains("needs a return or remove choice"))
      }
    }
  }

  private func fingerprint(in body: String) -> String {
    let marker = "name=\"preview_fp\" value=\""
    guard let start = body.range(of: marker)?.upperBound else { return "" }
    return String(body[start...].prefix { $0 != "\"" })
  }

  @Test("the whole mode flow: needs a mode, choose one, preview again, change it, apply once")
  func modeFlow() async throws {
    let reply: @Sendable (String) -> FakePost = { body in
      let sent = try? JSONDecoder().decode(CombinedDecisionBody.self, from: Data(body.utf8))
      let state =
        sent?.modes["5"] == nil
        ? "needs_mode" : (sent?.modes["5"] == "remove" ? "rejected" : "returned")
      return FakePost(
        body:
          #"{"changesCurrent":true,"submissions":[{"version":5,"state":"\#(state)","changes":[]},{"version":6,"state":"partially_accepted","changes":[]}]}"#
      )
    }
    try await withFake(previewFor: reply) { app, seen in
      try register(app, roles: ["editor"])
      var form = try completeForm(options: [-1, -1, -1, -1])
      form["intent"] = "preview"
      try await submit(app, form: form, previewed: false) { res in
        let body = res.body.string
        #expect(body.contains("name=\"m_5\" value=\"return\" required"))
        #expect(!body.contains("value=\"apply\""))
      }
      // Choose a mode and preview again: Apply appears and the choice is still shown and checked.
      form["m_5"] = "return"
      var fp = ""
      try await submit(app, form: form, previewed: false) { res in
        let body = res.body.string
        #expect(body.contains("value=\"apply\""))
        #expect(body.contains("name=\"m_5\" value=\"return\" checked"))
        #expect(body.contains("name=\"m_5\" value=\"remove\""))
        fp = fingerprint(in: body)
      }
      #expect(!fp.isEmpty)
      // Switch to remove and preview again: a different fingerprint, the new choice checked.
      form["m_5"] = "remove"
      var changed = ""
      try await submit(app, form: form, previewed: false) { res in
        #expect(res.body.string.contains("name=\"m_5\" value=\"remove\" checked"))
        changed = fingerprint(in: res.body.string)
      }
      #expect(changed != fp && !changed.isEmpty)
      // Apply the first preview's fingerprint against the changed form: refused, nothing posted.
      var stale = form
      stale["intent"] = "apply"
      stale["preview_fp"] = fp
      try await submit(app, form: stale, previewed: false) {
        #expect($0.status == .unprocessableEntity)
        #expect($0.body.string.contains("Preview again"))
      }
      #expect(seen.withLockedValue { !$0.contains { $0.method == "POST" } })
      // Apply with the matching fingerprint: posted exactly once, with the chosen mode.
      var apply = form
      apply["intent"] = "apply"
      apply["preview_fp"] = changed
      try await submit(app, form: apply, previewed: false) { #expect($0.status == .seeOther) }
      let posts = seen.withLockedValue { $0.filter { $0.method == "POST" } }
      #expect(posts.count == 1)
      let sent = try JSONDecoder().decode(
        CombinedDecisionBody.self, from: Data(try #require(posts.first).body.utf8))
      #expect(sent.modes == ["5": "remove"])
      #expect(decisionFingerprint(sent) == changed)
    }
  }
}
