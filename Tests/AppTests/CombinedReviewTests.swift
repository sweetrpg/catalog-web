import Foundation
import NIOConcurrencyHelpers
import Testing
import Vapor
import VaporTesting

@testable import App

@Suite("Combined review page")
struct CombinedReviewTests {
  private let viewJSON = """
    {"current":4,
    "submissions":[{"version":6,"submittedBy":"u2","submittedAt":"2026-12-02T00:00:00Z"},
    {"version":5,"submittedBy":"u1","submittedAt":"2026-12-01T00:00:00Z"}],
    "slots":[
    {"field":"title","kind":"value","current":"Rusthaven",
    "proposals":[{"content":"Rusthaven 2e","by":[5]},{"content":"Rust Haven","by":[6]}],
    "liveChanged":[6],"needsChoice":true},
    {"field":"publisher_ids","key":"pub-9","kind":"item","current":null,
    "proposals":[{"content":"pub-9","by":[5]}],"needsChoice":true},
    {"field":"tags","key":"horror","kind":"name","current":"horror",
    "proposals":[{"content":null,"by":[6]}],"needsChoice":true},
    {"field":"zzz_unknown","kind":"value","current":null,
    "proposals":[{"content":{"ids":["s1"],"titles":["Alpha","Beta"]},"by":[5,6]}],
    "needsChoice":true}],
    "entries":[{"type":"person","id":"per-1","version":1,"state":"submitted"}],
    "token":"abc","unfinished":true}
    """

  private static let previewJSON = """
    {"current":4,"changesCurrent":true,"creditsChanged":true,"coverFrom":"stg-9",
    "result":[{"field":"title","content":"Rust Haven"},
    {"field":"publisher_ids","key":"pub-9","content":"pub-9"}],
    "submissions":[
    {"version":5,"state":"partially_accepted","changes":[
    {"field":"title","proposed":"Rusthaven 2e","outcome":"replaced","result":"Rust Haven"}]},
    {"version":6,"state":"returned","changes":[
    {"field":"tags","key":"horror","proposed":null,"outcome":"not_applied","result":"horror"}]}]}
    """

  private struct Seen {
    let method: String
    let path: String
    let authorization: String?
    let body: String
  }

  private struct Post {
    var status: HTTPStatus = .ok
    var body = #"{"version":5}"#
    /// Closes the connection mid-response.
    var drop = false
  }

  private static func dropped() -> Response {
    Response(
      status: .ok, headers: ["content-length": "100"],
      body: .init(stream: { writer in _ = writer.write(.error(Abort(.internalServerError))) }))
  }

  private func withFake(
    status: HTTPStatus = .ok, gets: [HTTPStatus]? = nil, bodies: [String]? = nil,
    dropGet: Bool = false,
    body: String? = nil, post: Post = Post(),
    preview: Post = Post(body: CombinedReviewTests.previewJSON),
    _ test: (Application, NIOLockedValueBox<[Seen]>) async throws -> Void
  ) async throws {
    I18n.ensureLoaded()
    let seen = NIOLockedValueBox<[Seen]>([])
    let fake = try await Application.make(Environment(name: "testing", arguments: ["vapor"]))
    fake.http.server.configuration.hostname = "127.0.0.1"
    fake.http.server.configuration.port = 0
    let payload = body ?? viewJSON
    let getCount = NIOLockedValueBox(0)
    fake.get(":plural", ":id", "review") { req async -> Response in
      let call = getCount.withLockedValue { count -> Int in
        defer { count += 1 }
        return count
      }
      let status = gets.map { $0[min(call, $0.count - 1)] } ?? status
      let payload = bodies.map { $0[min(call, $0.count - 1)] } ?? payload
      seen.withLockedValue {
        $0.append(
          Seen(
            method: "GET", path: req.url.path,
            authorization: req.headers.bearerAuthorization?.token,
            body: ""))
      }
      if dropGet { return Self.dropped() }
      return Response(
        status: status, headers: ["content-type": "application/json"], body: .init(string: payload))
    }
    fake.post(":plural", ":id", "review", "preview") { req async -> Response in
      seen.withLockedValue {
        $0.append(
          Seen(
            method: "PREVIEW", path: req.url.path,
            authorization: req.headers.bearerAuthorization?.token,
            body: req.body.string ?? ""))
      }
      if preview.drop { return Self.dropped() }
      return Response(
        status: preview.status, headers: ["content-type": "application/json"],
        body: .init(string: preview.body))
    }
    fake.post(":plural", ":id", "review") { req async -> Response in
      seen.withLockedValue {
        $0.append(
          Seen(
            method: "POST", path: req.url.path,
            authorization: req.headers.bearerAuthorization?.token,
            body: req.body.string ?? ""))
      }
      if post.drop { return Self.dropped() }
      return Response(
        status: post.status, headers: ["content-type": "application/json"],
        body: .init(string: post.body))
    }
    do { try await fake.startup() } catch {
      try? await fake.asyncShutdown()
      throw error
    }
    let port = try #require(fake.http.server.shared.localAddress?.port)
    do {
      try await withApp { app in
        app.views.use(.leaf)
        app.backendConfig = BackendConfig(
          catalogAPIURL: "http://127.0.0.1:\(port)", gameSystemsAPIURL: "unused",
          profilesAPIURL: "unused", gameRoomAPIURL: "unused", adminAPIURL: nil,
          volumeTagsLimit: 20)
        try await test(app, seen)
      }
    } catch {
      try? await fake.asyncShutdown()
      throw error
    }
    try await fake.asyncShutdown()
  }

  private func register(_ app: Application, roles: [String]?) throws {
    var controller = CombinedReviewController()
    controller.resolveUser = { _ in
      roles.map {
        SessionUser(
          sub: "rev", name: "Reviewer", email: nil, roles: $0, accessToken: "tok-9",
          expiry: Date().addingTimeInterval(3600))
      }
    }
    try app.register(collection: controller)
  }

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
        #expect(body.contains("Not on the list"))
        #expect(body.contains("zzz_unknown"))
        #expect(body.contains("Alpha, Beta"))
        #expect(body.contains("per-1"))
        #expect(body.contains("not finished"))
        let v5 = try #require(body.range(of: "Version 5: "))
        let v6 = try #require(body.range(of: "Version 6: "))
        #expect(v5.lowerBound < v6.lowerBound)
        #expect(body.contains("Keep the current value"))
      }
      let call = seen.withLockedValue { $0.first }
      #expect(call?.path == "/volumes/vol-1/review")
      #expect(call?.authorization == "tok-9")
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

  private var view: CombinedReviewView {
    get throws { try JSONDecoder().decode(CombinedReviewView.self, from: Data(viewJSON.utf8)) }
  }

  /// A complete form for `viewJSON`: slot `i` takes `options[i]`.
  private func completeForm(
    token: String = "abc", options: [Int] = [1, -1, 0, 0], modes: [String: String] = [:]
  ) throws -> [String: String] {
    var form = ["token": token, "decision_person_per-1": "publish", "entry_person_per-1": "1"]
    for (index, slot) in try view.slots.enumerated() {
      form["sig_\(index)"] = slotSignature(slot)
      form["c_\(index)"] = "\(options[index])"
    }
    for (name, value) in modes { form[name] = value }
    return form
  }

  /// Posts a form as Apply, carrying the fingerprint a preview of it would have given.
  private func submit(
    _ app: Application, form: [String: String], previewed: Bool = true,
    after: (TestingHTTPResponse) async throws -> Void
  ) async throws {
    var form = form
    if previewed, case .body(let body) = parseCombinedDecision(try view, form: CombinedForm(form)) {
      form["preview_fp"] = decisionFingerprint(body)
    }
    try await app.testing().test(
      .POST, "review-queue/volume/vol-1/combined",
      beforeRequest: { try $0.content.encode(form, as: .urlEncodedForm) },
      afterResponse: { try await after($0) })
  }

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
    try await withFake(post: Post(status: status, body: #"{"error":"x"}"#)) { app, _ in
      try register(app, roles: ["editor"])
      try await submit(app, form: try completeForm()) { res in
        #expect(res.status == .unprocessableEntity)
        #expect(res.body.string.contains(message))
      }
    }
  }

  @Test("a rejected token sends the reviewer to sign in")
  func signIn() async throws {
    try await withFake(post: Post(status: .unauthorized, body: "{}")) { app, _ in
      try register(app, roles: ["editor"])
      try await submit(app, form: try completeForm()) { res in
        #expect(res.status == .seeOther)
        #expect(res.headers.first(name: .location)?.hasPrefix("/auth/login?return_to=") == true)
      }
    }
  }

  @Test("a decision whose credits are incomplete returns to the record's review page")
  func creditsIncomplete() async throws {
    try await withFake(post: Post(body: #"{"version":5,"creditsIncomplete":true}"#)) { app, _ in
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

  @Test("a submission that ends with nothing applied needs a mode before anything is posted")
  func modeRequired() async throws {
    try await withFake { app, seen in
      try register(app, roles: ["editor"])
      let none = try completeForm(options: [-1, -1, -1, -1])
      try await submit(app, form: none) { res in
        #expect(res.status == .unprocessableEntity)
        let body = res.body.string
        #expect(body.contains("Nothing from at least one submission"))
        #expect(body.contains("Nothing from this submission would be applied"))
        #expect(body.contains("name=\"m_5\" value=\"return\" required"))
      }
      #expect(seen.withLockedValue { $0.allSatisfy { $0.method == "GET" } })
      try await submit(
        app,
        form: try completeForm(
          options: [-1, -1, -1, -1], modes: ["m_5": "return", "m_6": "remove"])
      ) {
        #expect($0.status == .seeOther)
      }
      let post = try #require(seen.withLockedValue { $0.last })
      let sent = try JSONDecoder().decode(CombinedDecisionBody.self, from: Data(post.body.utf8))
      #expect(sent.modes == ["5": "return", "6": "remove"])
    }
  }

  @Test("which submissions end with nothing applied follows the kind of field")
  func nothingApplied() throws {
    let view = try self.view
    func ended(_ options: [Int]) -> [Int] {
      var choices: [String: Int] = [:]
      for (slot, option) in zip(view.slots, options) { choices[slotSignature(slot)] = option }
      return versionsWithNothingApplied(view, choices: choices)
    }
    #expect(ended([-1, -1, -1, -1]) == [5, 6])
    #expect(ended([0, -1, -1, -1]) == [])
    #expect(ended([-1, 0, -1, -1]) == [6])
    #expect(ended([-1, -1, 0, -1]) == [5])
    #expect(ended([-1, -1, -1, 0]) == [])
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
      try await withFake(post: Post(status: status, body: "")) { app, _ in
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
      try await withFake(gets: [.ok], post: Post(status: status, body: "{}")) { app, seen in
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
    try await withFake(post: Post(drop: true)) { app, _ in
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
    try await withFake(bodies: [viewJSON, changed], post: Post(status: .conflict, body: "{}")) {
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

  // MARK: preview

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
      try await withFake(preview: Post(body: json)) { app, _ in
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
    try await withFake(preview: Post(status: status, body: "{}")) { app, _ in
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
      (Post(status: .notFound, body: "{}"), HTTPStatus.seeOther),
      (Post(status: .unauthorized, body: "{}"), .seeOther),
      (Post(drop: true), .unprocessableEntity),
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
    try await withFake(preview: Post(body: json)) { app, _ in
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
    try await withFake(preview: Post(body: "not json")) { app, _ in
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
}
