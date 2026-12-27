import Foundation
import NIOConcurrencyHelpers
import Testing
import VaporTesting

@testable import App

@Suite("My submissions")
struct MySubmissionsTests {
  private let user = SessionUser(
    sub: "abc", name: "Submitter", email: nil, roles: ["submitter"], accessToken: "t",
    expiry: Date().addingTimeInterval(3600))

  private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
    try JSONDecoder().decode(type, from: Data(json.utf8))
  }

  // Shapes catalog-api returns (server/submission_cap.go, my_submissions.go, drafts.go).
  private let capsJSON = """
    {"userId":"abc","caps":[{"type":"volume","limit":5,"source":"default","inUse":5},
    {"type":"publisher","limit":3,"source":"override","inUse":1}]}
    """
  private let decidedJSON = """
    {"items":[{"recordId":"vol-1","version":2,"title":"Rusthaven","state":"returned",
    "reviewNote":"Cover is cropped","submittedAt":"2026-12-10T01:02:03Z"},
    {"recordId":"vol-2","version":1,"title":"Ashfall","state":"live",
    "submittedAt":"2026-12-01T00:00:00Z"}],"total":2}
    """
  private let draftsJSON = """
    [{"id":"d-1","recordId":"new","expiresAt":"2027-01-10T00:00:00Z","expired":false},
    {"id":"d-2","recordId":"vol-9","expiresAt":"2026-12-01T00:00:00Z","expired":true}]
    """

  @Test("the cap, decided, and draft responses decode")
  func decodes() throws {
    #expect(try decode(CapsResponse.self, capsJSON).caps[0].inUse == 5)
    let decided = try decode(DecidedPage.self, decidedJSON)
    #expect(decided.items[0].reviewNote == "Cover is cropped")
    #expect(decided.items[1].displayName == "Ashfall")
    #expect(try decode([VolumeDraft].self, draftsJSON)[1].expired)
  }

  private func context(
    caps: [CapUsage]? = nil, decided: DecidedPage? = nil, drafts: [VolumeDraft]? = nil,
    open: PendingQueuePage? = nil, meta: PageMeta
  ) -> MySubmissionsContext {
    I18n.ensureLoaded()
    return MySubmissionsController.context(
      type: "volume", table: I18n.tables["en"] ?? [:], basePath: "/catalog", caps: caps, open: open,
      decided: decided, drafts: drafts, user: user, meta: meta)
  }

  @Test("a full slot is flagged and a section that failed to load says so")
  func capsAndFailures() async throws {
    try await withApp { app in
      app.get("t") { req async throws -> String in
        let meta = await PageMeta.make(req)
        let ok = context(caps: try decode(CapsResponse.self, capsJSON).caps, meta: meta)
        let failed = context(meta: meta)
        return
          "\(ok.caps[0].isFull) \(ok.caps[1].isFull) \(failed.capsFailed) \(failed.open.loadFailed) \(failed.draftsFailed)"
      }
      try await app.testing().test(.GET, "t") {
        #expect($0.body.string == "true false true true true")
      }
    }
  }

  @Test("decided rows link to their version page and carry the reviewer's comment")
  func decidedRows() async throws {
    try await withApp { app in
      app.get("t") { req async throws -> String in
        let c = context(
          decided: try decode(DecidedPage.self, decidedJSON), meta: await PageMeta.make(req))
        let row = c.decided.items[0]
        return "\(row.url) \(row.stateLabel) \(row.note) \(row.submittedOn)"
      }
      try await app.testing().test(.GET, "t") {
        #expect(
          $0.body.string
            == "/catalog/volumes/vol-1/versions/2 Returned for changes Cover is cropped 2026-12-10")
      }
    }
  }

  @Test("only an open entry with a known count of zero is marked unused")
  func unusedMarkGuards() async throws {
    let open = try decode(
      PendingQueuePage.self,
      """
      {"items":[
      {"record":{"id":"v1","recordId":"pub-1","version":1,"title":"Alone","submittedBy":"abc",
      "submittedAt":"2026-12-16T20:01:02Z"},"usedByTotal":0},
      {"record":{"id":"v2","recordId":"pub-2","version":1,"title":"Unknown","submittedBy":"abc",
      "submittedAt":"2026-12-16T20:01:02Z"}}],"total":2}
      """)
    try await withApp { app in
      app.get("t") { req async throws -> String in
        I18n.ensureLoaded()
        let meta = await PageMeta.make(req)
        let table = I18n.tables["en"] ?? [:]
        func rows(_ type: String) -> [Bool] {
          MySubmissionsController.context(
            type: type, table: table, basePath: "", caps: [], open: open,
            decided: try? decode(DecidedPage.self, decidedJSON), drafts: [], user: user, meta: meta
          ).open.items.map(\.isUnused)
        }
        let decided = MySubmissionsController.context(
          type: "publisher", table: table, basePath: "", caps: [], open: nil,
          decided: try decode(DecidedPage.self, decidedJSON), drafts: [], user: user, meta: meta
        ).decided.items.map(\.isUnused)
        return "\(rows("publisher")) \(rows("volume")) \(decided)"
      }
      try await app.testing().test(.GET, "t") {
        // Entry: count 0 marked, no count not. Volume: count 0 not marked. Decided rows: never.
        #expect($0.body.string == "[true, false] [false, false] [false, false]")
      }
    }
  }

  @Test(
    "a new-volume draft links to the new-volume page, an existing one resumes at its edit page, and an expired one says so"
  )
  func draftRows() async throws {
    try await withApp { app in
      app.get("t") { req async throws -> String in
        let c = context(
          drafts: try decode([VolumeDraft].self, draftsJSON), meta: await PageMeta.make(req))
        return "\(c.drafts[0].url) \(c.drafts[0].expired) \(c.drafts[1].url) \(c.drafts[1].expired)"
      }
      try await app.testing().test(.GET, "t") {
        #expect($0.body.string == "/catalog/volumes/new false /catalog/volumes/vol-9/edit true")
      }
    }
  }

  @Test("the page renders every section and a failed one shows an alert")
  func rendersPage() async throws {
    try await withApp { app in
      app.views.use(.leaf)
      app.get("t") { req async throws -> View in
        let meta = await PageMeta.make(req)
        return try await req.view.render(
          "my-submissions",
          context(
            caps: try decode(CapsResponse.self, capsJSON).caps,
            decided: try decode(DecidedPage.self, decidedJSON), drafts: [], open: nil, meta: meta))
      }
      try await app.testing().test(.GET, "t") { res in
        let body = res.body.string
        #expect(res.status == .ok)
        #expect(body.contains("5 of 5"))
        #expect(body.contains("Cover is cropped"))
        #expect(body.contains(#"role="alert""#))
      }
    }
  }

  @Test("the page sends a visitor with no session to log in")
  func anonymousIsRedirected() async throws {
    try await withApp { app in
      app.views.use(.leaf)
      try app.register(collection: MySubmissionsController())
      try await app.testing().test(.GET, "my-submissions") { #expect($0.status == .seeOther) }
    }
  }

  @Test("every state a decided submission can have has a label")
  func stateLabelsExist() {
    I18n.ensureLoaded()
    let table = I18n.tables["en"] ?? [:]
    for state in ["returned", "rejected", "withdrawn", "live", "partially_accepted"] {
      #expect(table["my_submissions.state_\(state)"] != nil, "\(state)")
    }
  }

  @Test("the open list asks catalog-api for the caller's own records only when told to")
  func pendingURLOwnerFilter() {
    #expect(
      pendingQueueURL(base: "http://api", type: "volume", start: 0, limit: 50, ownOnly: true)
        == "http://api/review-queue/pending?type=volume&start=0&limit=50&owner=me")
    #expect(
      pendingQueueURL(base: "http://api", type: "person", start: 100, limit: 30, ownOnly: false)
        == "http://api/review-queue/pending?type=person&start=100&limit=30")
  }

  // MARK: withdraw

  @Test(
    "a retract answer maps to one outcome, and no failure is a status the ingress replaces",
    arguments: [
      (HTTPStatus.ok, WithdrawOutcome.done), (.accepted, .done), (.unauthorized, .signInRequired),
      (.forbidden, .failed(.forbidden)), (.notFound, .failed(.notFound)),
      (.conflict, .failed(.stateChanged)), (.badRequest, .failed(.invalidRequest)),
      (.gatewayTimeout, .failed(.outcomeUnknown)), (.internalServerError, .failed(.outcomeUnknown)),
      (.badGateway, .failed(.outcomeUnknown)), (.serviceUnavailable, .failed(.outcomeUnknown)),
      (.tooManyRequests, .failed(.tooManyRequests)),
    ])
  func classifiesWithdraw(status: HTTPStatus, expected: WithdrawOutcome) {
    #expect(WithdrawOutcome.classify(status: status) == expected)
    if case .failed(let failure) = expected {
      #expect(!ingressInterceptedStatuses.contains(failure.httpStatus.code))
    }
  }

  @Test("every withdraw failure has a message")
  func withdrawMessagesExist() {
    I18n.ensureLoaded()
    let table = I18n.tables["en"] ?? [:]
    for failure in WithdrawFailure.allCases {
      #expect(table[failure.messageKey] != nil, "\(failure)")
    }
  }

  @Test("only a submission that waits or was returned can be withdrawn, and its URL names the type")
  func withdrawRows() {
    func row(_ state: String, type: String = "publisher") -> LeafOwnSubmission {
      leafOwnSubmission(
        recordId: "pub-3", version: 2, title: "Alpha", state: state, submittedAt: nil, note: nil,
        type: type, basePath: "/catalog", stateLabel: state)
    }
    #expect(row("submitted").canWithdraw)
    #expect(row("returned").canWithdraw)
    for state in ["rejected", "withdrawn", "live", "partially_accepted"] {
      #expect(!row(state).canWithdraw, "\(state)")
      #expect(row(state).withdrawURL.isEmpty, "\(state)")
    }
    #expect(row("submitted").withdrawURL == "/catalog/my-submissions/publisher/pub-3/2/withdraw")
    #expect(row("submitted").dialogID == "withdraw-pub-3-2")
  }

  @Test(
    "withdrawing an entry that pending volumes use says how many, and an unused one says nothing")
  func withdrawWarnsAboutUsers() async throws {
    let open = try decode(
      PendingQueuePage.self,
      """
      {"items":[
      {"record":{"id":"v1","recordId":"pub-1","version":1,"title":"Used","submittedBy":"abc",
      "submittedAt":"2026-12-16T20:01:02Z"},"usedByTotal":2},
      {"record":{"id":"v2","recordId":"pub-2","version":1,"title":"Alone","submittedBy":"abc",
      "submittedAt":"2026-12-16T20:01:02Z"},"usedByTotal":0}],"total":2}
      """)
    try await withApp { app in
      app.views.use(.leaf)
      app.get("t") { req async throws -> View in
        I18n.ensureLoaded()
        return try await req.view.render(
          "my-submissions",
          MySubmissionsController.context(
            type: "publisher", table: I18n.tables["en"] ?? [:], basePath: "/catalog", caps: [],
            open: open, decided: nil, drafts: [], user: user, meta: await PageMeta.make(req)))
      }
      try await app.testing().test(.GET, "t") { res in
        let body = res.body.string
        let used = try #require(body.range(of: #"<dialog id="withdraw-pub-1-1""#))
        let alone = try #require(body.range(of: #"<dialog id="withdraw-pub-2-1""#))
        let warning = "need it left out to be accepted. Volumes using it: 2"
        let warned = body.ranges(of: warning)
        #expect(warned.count == 1)
        #expect(
          warned.first.map { used.lowerBound < $0.lowerBound && $0.lowerBound < alone.lowerBound }
            == true)
        // Only the entry no volume uses is marked unused, with the withdraw offer in its dialog.
        let unusedNote = body.ranges(of: "No pending volume uses this record.")
        #expect(unusedNote.count == 1)
        #expect(unusedNote.first.map { $0.lowerBound > alone.lowerBound } == true)
        #expect(body.ranges(of: ">Not used</span>").count == 1)
      }
    }
  }

  @Test("every record type has a route segment")
  func routePlurals() {
    #expect(Set(submissionRoutePlurals.keys) == Set(reviewQueueTypes))
  }

  @Test(
    "a record ID is letters, digits, hyphen, and underscore only",
    arguments: [
      ("vol-9", true), ("a_B-1", true), ("", false), ("a/b", false), ("x/../other", false),
      ("..", false), ("a%2Fb", false), ("a b", false), ("a?x=1", false),
    ])
  func recordIDValidation(id: String, valid: Bool) {
    #expect(isValidRecordID(id) == valid)
  }

  // MARK: the real route against a fake catalog-api

  /// What the fake catalog-api saw.
  private struct Seen: Sendable {
    var method = ""
    var path = ""
    var authorization = ""
    var body = ""
  }

  /// A bound listener standing in for catalog-api (the client has no request-level stub point).
  /// Retract answers `status` after `delay`; every other path answers 500, so the page's own
  /// sections show as failed.
  private func withFakeCatalogAPI(
    status: HTTPStatus, delay: Duration = .zero, dropConnection: Bool = false,
    liveVolume: Bool = false, deletedVolume: Bool = false, volumeReadFails: Bool = false,
    holdVolume: NIOLockedValueBox<Bool> = .init(false),
    _ test: (Application, NIOLockedValueBox<[Seen]>) async throws -> Void
  ) async throws {
    I18n.ensureLoaded()
    let seen = NIOLockedValueBox<[Seen]>([])
    let fake = try await Application.make(Environment(name: "testing", arguments: ["vapor"]))
    fake.http.server.configuration.hostname = "127.0.0.1"
    fake.http.server.configuration.port = 0
    for segment in ["retract", "pull-back", "resubmit"] {
      fake.post(":plural", ":id", "versions", ":version", PathComponent(stringLiteral: segment)) {
        req async throws -> Response in
        seen.withLockedValue {
          $0.append(
            Seen(
              method: req.method.rawValue, path: req.url.path,
              authorization: req.headers.first(name: .authorization) ?? "",
              body: req.body.string ?? ""))
        }
        if delay > .zero { try await Task.sleep(for: delay) }
        if dropConnection {
          // The body stream fails after the headers, which closes the connection mid-response.
          return Response(
            status: .ok, headers: ["content-length": "100"],
            body: .init(stream: { writer in _ = writer.write(.error(Abort(.internalServerError))) })
          )
        }
        return Response(
          status: status, headers: ["content-type": "application/json"],
          body: .init(string: #"{"version":1,"state":"withdrawn"}"#))
      }
    }
    fake.get("volumes", ":id") { _ -> Response in
      // Bounded so a regression ends the test instead of hanging it.
      for _ in 0..<500 where holdVolume.withLockedValue({ $0 }) {
        try await Task.sleep(for: .milliseconds(20))
      }
      if volumeReadFails { return Response(status: .internalServerError) }
      guard liveVolume else { return Response(status: .notFound) }
      let deleted = deletedVolume ? #","deleted_at":"2026-12-01T00:00:00Z""# : ""
      return Response(
        status: .ok, headers: ["content-type": "application/vnd.api+json"],
        body: .init(
          string:
            #"{"data":{"id":"vol-1","type":"volumes","attributes":{"title":"Rusthaven","description":"","notes":""\#(deleted)}}}"#
        ))
    }
    fake.get("**") { _ -> Response in Response(status: .internalServerError) }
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
          profilesAPIURL: "unused", gameRoomAPIURL: "unused", adminAPIURL: nil, volumeTagsLimit: 20)
        try await test(app, seen)
      }
    } catch {
      try? await fake.asyncShutdown()
      throw error
    }
    try await fake.asyncShutdown()
  }

  private func register(
    _ app: Application, roles: [String]? = ["submitter"], timeout: Duration,
    liveness: Duration = .seconds(30)
  ) throws {
    var controller = MySubmissionsController()
    controller.sectionTimeout = .seconds(30)
    let signedIn = roles.map {
      SessionUser(
        sub: "abc", name: "Submitter", email: nil, roles: $0, accessToken: "tok-123",
        expiry: Date().addingTimeInterval(3600))
    }
    controller.resolveUser = { _ in signedIn }
    controller.withdrawTimeout = timeout
    controller.livenessTimeout = liveness
    try app.register(collection: controller)
  }

  @Test(
    "a failed withdraw, pull back, or resubmit shows the page again as 422 with the reason",
    arguments: ["withdraw", "pull-back", "resubmit"],
    [
      (HTTPStatus.notFound, "was not found"),
      (.conflict, "no longer waiting for review"),
      (.badRequest, "could not be changed"),
      (.forbidden, "do not have permission"),
      (.internalServerError, "may already have been changed"),
      (.badGateway, "may already have been changed"),
      (.tooManyRequests, "nothing was changed"),
    ])
  func failureThroughTheRoute(action: String, outcome: (HTTPStatus, String)) async throws {
    let (status, expected) = outcome
    let message =
      status == .conflict && action == "resubmit" ? "changed since you opened" : expected
    try await withFakeCatalogAPI(status: status) { app, seen in
      try register(app, timeout: .seconds(5))
      try await app.testing().test(.POST, "my-submissions/publisher/pub-3/2/\(action)") { res in
        #expect(res.status == .unprocessableEntity)
        #expect(res.body.string.contains(message))
        #expect(res.body.string.contains("<h2>My submissions</h2>"))
        #expect(
          res.body.string.split(separator: "\n").contains {
            $0.contains("form-error") && $0.contains(message)
          })
      }
      let calls = seen.withLockedValue { $0 }
      #expect(calls.count == 1)
      #expect(calls.first?.method == "POST")
      let segment = ["withdraw": "retract", "pull-back": "pull-back", "resubmit": "resubmit"][
        action]
      #expect(calls.first?.path == "/publishers/pub-3/versions/2/\(segment ?? "")")
      #expect(calls.first?.authorization == "Bearer tok-123")
    }
  }

  @Test("a withdraw the API accepts goes back to the list for that type")
  func withdrawSucceeds() async throws {
    try await withFakeCatalogAPI(status: .ok) { app, seen in
      try register(app, timeout: .seconds(5))
      try await app.testing().test(.POST, "my-submissions/studio/st-1/4/withdraw") { res in
        #expect(res.status == .seeOther)
        #expect(res.headers.first(name: .location) == "/my-submissions?type=studio")
      }
      #expect(seen.withLockedValue { $0.first?.path } == "/studios/st-1/versions/4/retract")
    }
  }

  @Test("an expired token sends the caller to sign in again")
  func withdrawUnauthorized() async throws {
    try await withFakeCatalogAPI(status: .unauthorized) { app, _ in
      try register(app, timeout: .seconds(5))
      try await app.testing().test(.POST, "my-submissions/volume/vol-1/1/withdraw") { res in
        #expect(res.status == .seeOther)
        #expect((res.headers.first(name: .location) ?? "").contains("/auth/login"))
      }
    }
  }

  @Test(
    "a slow answer is reported as an unknown outcome, 422",
    arguments: ["withdraw", "pull-back", "resubmit"])
  func timesOut(action: String) async throws {
    try await withFakeCatalogAPI(status: .ok, delay: .seconds(2)) { app, _ in
      try register(app, timeout: .milliseconds(200))
      try await app.testing().test(.POST, "my-submissions/publisher/pub-1/1/\(action)") { res in
        #expect(res.status == .unprocessableEntity)
        #expect(res.body.string.contains("may already have been changed"))
      }
    }
  }

  @Test(
    "a connection dropped mid-answer is reported as an unknown outcome, 422",
    arguments: ["withdraw", "pull-back", "resubmit"])
  func transportError(action: String) async throws {
    try await withFakeCatalogAPI(status: .ok, dropConnection: true) { app, _ in
      try register(app, timeout: .seconds(5))
      try await app.testing().test(.POST, "my-submissions/publisher/pub-1/1/\(action)") { res in
        #expect(res.status == .unprocessableEntity)
        #expect(res.body.string.contains("may already have been changed"))
      }
    }
  }

  @Test(
    "a record ID with a slash, a bad type, or a bad version is a 404 and never reaches the API",
    arguments: [
      "my-submissions/volume/x%2F..%2Fother/1/withdraw",
      "my-submissions/bogus/vol-1/1/withdraw",
      "my-submissions/volume/vol-1/abc/withdraw",
    ])
  func withdrawRefusesBadPath(path: String) async throws {
    try await withFakeCatalogAPI(status: .ok) { app, seen in
      try register(app, timeout: .seconds(5))
      try await app.testing().test(.POST, path) { #expect($0.status == .notFound) }
      #expect(seen.withLockedValue { $0.isEmpty })
    }
  }

  @Test("a visitor without an editing role is forbidden and the API is not called")
  func withdrawNeedsEditRole() async throws {
    try await withFakeCatalogAPI(status: .ok) { app, seen in
      try register(app, roles: ["viewer"], timeout: .seconds(5))
      try await app.testing().test(.POST, "my-submissions/volume/vol-1/1/withdraw") {
        #expect($0.status == .forbidden)
      }
      #expect(seen.withLockedValue { $0.isEmpty })
    }
  }

  @Test("a signed-out visitor posting a withdraw is sent to log in")
  func anonymousWithdrawIsRedirected() async throws {
    try await withApp { app in
      app.views.use(.leaf)
      try register(app, roles: nil, timeout: .seconds(5))
      try await app.testing().test(.POST, "my-submissions/volume/vol-1/1/withdraw") {
        #expect($0.status == .seeOther)
      }
    }
  }

  @Test("the page offers Withdraw with a confirm dialog on open and returned rows only")
  func rendersWithdrawButtons() async throws {
    let open = try decode(
      PendingQueuePage.self,
      """
      {"items":[{"record":{"id":"v","recordId":"vol-1","version":1,"title":"Rusthaven",
      "submittedBy":"abc","submittedAt":"2026-12-16T20:01:02Z"}}],"total":1}
      """)
    try await withApp { app in
      app.views.use(.leaf)
      app.get("t") { req async throws -> View in
        I18n.ensureLoaded()
        return try await req.view.render(
          "my-submissions",
          MySubmissionsController.context(
            type: "volume", table: I18n.tables["en"] ?? [:], basePath: "/catalog", caps: [],
            open: open, decided: try decode(DecidedPage.self, decidedJSON), drafts: [],
            user: user, meta: await PageMeta.make(req)))
      }
      try await app.testing().test(.GET, "t") { res in
        let body = res.body.string
        #expect(body.contains(#"action="/catalog/my-submissions/volume/vol-1/1/withdraw""#))
        #expect(body.contains(#"data-confirm-dialog="withdraw-vol-1-1""#))
        #expect(body.contains(#"<dialog id="withdraw-vol-1-1""#))
        #expect(body.contains(#"action="/catalog/my-submissions/volume/vol-1/2/withdraw""#))
        #expect(!body.contains("/vol-2/1/withdraw"))
        #expect(body.contains(#"action="/catalog/my-submissions/volume/vol-1/1/pull-back""#))
        #expect(body.contains(#"<dialog id="pull-back-vol-1-1""#))
        #expect(!body.contains("/vol-1/2/pull-back"))
      }
    }
  }

  @Test("only a submission waiting for review can be pulled back")
  func pullBackRows() {
    func row(_ state: String) -> LeafOwnSubmission {
      leafOwnSubmission(
        recordId: "pub-3", version: 2, title: "Alpha", state: state, submittedAt: nil, note: nil,
        type: "publisher", basePath: "/catalog", stateLabel: state)
    }
    #expect(row("submitted").canPullBack)
    #expect(row("submitted").pullBackURL == "/catalog/my-submissions/publisher/pub-3/2/pull-back")
    for state in ["returned", "rejected", "withdrawn", "live", "partially_accepted"] {
      #expect(!row(state).canPullBack, "\(state)")
      #expect(row(state).pullBackURL.isEmpty, "\(state)")
    }
  }

  @Test("pull back calls catalog-api's pull-back route with the caller's token and redirects")
  func pullBackSucceeds() async throws {
    try await withFakeCatalogAPI(status: .ok) { app, seen in
      try register(app, timeout: .seconds(5))
      try await app.testing().test(.POST, "my-submissions/volume/vol-1/3/pull-back") { res in
        #expect(res.status == .seeOther)
        // The fake has no live volume (404), so the new-volume page restores the session.
        #expect(res.headers.first(name: .location) == "/volumes/new/from/vol-1?resubmit=3")
      }
      let call = seen.withLockedValue { $0.first }
      #expect(call?.path == "/volumes/vol-1/versions/3/pull-back")
      #expect(call?.method == "POST")
      #expect(call?.authorization == "Bearer tok-123")
    }
  }

  @Test("pulling back an edit of a live volume opens the editor")
  func pullBackOpensEditorForLiveVolume() async throws {
    try await withFakeCatalogAPI(status: .ok, liveVolume: true) { app, _ in
      try register(app, timeout: .seconds(5))
      try await app.testing().test(.POST, "my-submissions/volume/vol-1/3/pull-back") { res in
        #expect(res.status == .seeOther)
        #expect(res.headers.first(name: .location) == "/volumes/vol-1/edit")
      }
    }
  }

  @Test("a pulled-back volume that was deleted stays on the list")
  func pullBackSkipsDeletedVolume() async throws {
    try await withFakeCatalogAPI(status: .ok, liveVolume: true, deletedVolume: true) { app, _ in
      try register(app, timeout: .seconds(5))
      try await app.testing().test(.POST, "my-submissions/volume/vol-1/3/pull-back") { res in
        #expect(res.headers.first(name: .location) == "/my-submissions?type=volume")
      }
    }
  }

  @Test("a volume read that fails after a pull back leaves the user on the list")
  func pullBackVolumeReadFails() async throws {
    try await withFakeCatalogAPI(status: .ok, volumeReadFails: true) { app, _ in
      try register(app, timeout: .seconds(5))
      try await app.testing().test(.POST, "my-submissions/volume/vol-1/3/pull-back") { res in
        #expect(res.status == .seeOther)
        #expect(res.headers.first(name: .location) == "/my-submissions?type=volume")
      }
    }
  }

  @Test("a stalled volume read after a pull back leaves the user on the list")
  func pullBackVolumeReadStalls() async throws {
    let hold = NIOLockedValueBox(true)
    defer { hold.withLockedValue { $0 = false } }
    try await withFakeCatalogAPI(status: .ok, liveVolume: true, holdVolume: hold) { app, _ in
      try register(app, timeout: .seconds(30), liveness: .seconds(1))
      try await app.testing().test(.POST, "my-submissions/volume/vol-1/3/pull-back") { res in
        #expect(res.status == .seeOther)
        #expect(res.headers.first(name: .location) == "/my-submissions?type=volume")
      }
      hold.withLockedValue { $0 = false }
    }
  }

  @Test("a pull back the API refuses shows the page again as 422")
  func pullBackConflict() async throws {
    try await withFakeCatalogAPI(status: .conflict) { app, _ in
      try register(app, timeout: .seconds(5))
      try await app.testing().test(.POST, "my-submissions/volume/vol-1/3/pull-back") { res in
        #expect(res.status == .unprocessableEntity)
        #expect(res.body.string.contains("no longer waiting for review"))
      }
    }
  }

  @Test(
    "a withdraw or pull back that succeeds drops the cached review-queue badge counts",
    arguments: ["withdraw", "pull-back", "resubmit"])
  func successForgetsBadgeCounts(action: String) async throws {
    try await withFakeCatalogAPI(status: action == "resubmit" ? .accepted : .ok) { app, _ in
      app.memoryCache = NIOLockedValueBox([:])
      try register(app, timeout: .seconds(5))
      app.get("seed") { req async -> String in
        await req.cacheService.set(
          "catalog:review-queue-totals", value: ["volume": 3], ttlSeconds: 60)
        await req.cacheService.set(
          "catalog:review-queue-totals-last-known", value: ["volume": 3], ttlSeconds: 60)
        await req.cacheService.set(
          "catalog:review-queue-totals-failed:abc", value: true, ttlSeconds: 30)
        return "ok"
      }
      app.get("cached") { req async -> String in
        let fresh: [String: Int]? = await req.cacheService.get("catalog:review-queue-totals")
        let known: [String: Int]? = await req.cacheService.get(
          "catalog:review-queue-totals-last-known")
        let failed: Bool? = await req.cacheService.get("catalog:review-queue-totals-failed:abc")
        return "\(fresh == nil) \(known == nil) \(failed == nil)"
      }
      try await app.testing().test(.GET, "seed") { _ in }
      try await app.testing().test(.GET, "cached") {
        #expect($0.body.string == "false false false")
      }
      try await app.testing().test(.POST, "my-submissions/publisher/pub-1/1/\(action)") {
        #expect($0.status == .seeOther)
      }
      try await app.testing().test(.GET, "cached") { #expect($0.body.string == "true true true") }
    }
  }

  @Test("a failed withdraw leaves the cached badge counts alone")
  func failureKeepsBadgeCounts() async throws {
    try await withFakeCatalogAPI(status: .conflict) { app, _ in
      app.memoryCache = NIOLockedValueBox([:])
      try register(app, timeout: .seconds(5))
      app.get("seed") { req async -> String in
        await req.cacheService.set(
          "catalog:review-queue-totals", value: ["volume": 3], ttlSeconds: 60)
        return "ok"
      }
      app.get("cached") { req async -> String in
        let fresh: [String: Int]? = await req.cacheService.get("catalog:review-queue-totals")
        return "\(fresh == nil)"
      }
      try await app.testing().test(.GET, "seed") { _ in }
      try await app.testing().test(.POST, "my-submissions/volume/vol-1/1/withdraw") { _ in }
      try await app.testing().test(.GET, "cached") { #expect($0.body.string == "false") }
    }
  }

  @Test("only a returned publisher, studio, person, or license offers Resubmit")
  func resubmitRows() {
    func row(_ state: String, _ type: String) -> LeafOwnSubmission {
      leafOwnSubmission(
        recordId: "x-1", version: 2, title: "T", state: state, submittedAt: nil, note: nil,
        type: type, basePath: "/catalog", stateLabel: state)
    }
    for type in ["publisher", "studio", "person", "license"] {
      #expect(row("returned", type).canResubmit, "\(type)")
    }
    #expect(
      row("returned", "publisher").resubmitURL == "/catalog/my-submissions/publisher/x-1/2/resubmit"
    )
    #expect(!row("returned", "volume").canResubmit)
    for state in ["submitted", "rejected", "withdrawn", "live", "partially_accepted"] {
      #expect(!row(state, "publisher").canResubmit, "\(state)")
      #expect(row(state, "publisher").resubmitURL.isEmpty, "\(state)")
    }
  }

  @Test("resubmit posts an empty change set to catalog-api's resubmit route and accepts a 202")
  func resubmitSucceeds() async throws {
    try await withFakeCatalogAPI(status: .accepted) { app, seen in
      try register(app, timeout: .seconds(5))
      try await app.testing().test(.POST, "my-submissions/publisher/pub-3/2/resubmit") { res in
        #expect(res.status == .seeOther)
        #expect(res.headers.first(name: .location) == "/my-submissions?type=publisher")
      }
      let call = seen.withLockedValue { $0.first }
      #expect(call?.path == "/publishers/pub-3/versions/2/resubmit")
      #expect(call?.body == "{}")
      #expect(call?.authorization == "Bearer tok-123")
    }
  }

  @Test("a hand-crafted volume resubmit is a 404 and never reaches catalog-api")
  func volumeResubmitRefused() async throws {
    try await withFakeCatalogAPI(status: .accepted) { app, seen in
      try register(app, timeout: .seconds(5))
      try await app.testing().test(.POST, "my-submissions/volume/vol-1/2/resubmit") {
        #expect($0.status == .notFound)
      }
      #expect(seen.withLockedValue { $0.isEmpty })
    }
  }

  @Test("a resubmit refused with 409 says the submission changed since the page was opened, as 422")
  func resubmitConflict() async throws {
    try await withFakeCatalogAPI(status: .conflict) { app, _ in
      try register(app, timeout: .seconds(5))
      try await app.testing().test(.POST, "my-submissions/publisher/pub-3/2/resubmit") { res in
        #expect(res.status == .unprocessableEntity)
        #expect(res.body.string.contains("changed since you opened"))
        #expect(!res.body.string.contains("no longer waiting"))
      }
    }
  }

  @Test("a returned submission links to the form that revises it, and nothing else does")
  func editResubmitRows() {
    func row(_ state: String, _ type: String) -> LeafOwnSubmission {
      leafOwnSubmission(
        recordId: "vol-1", version: 2, title: "T", state: state, submittedAt: nil, note: nil,
        type: type, basePath: "/catalog", stateLabel: state)
    }
    let returned = row("returned", "volume")
    #expect(returned.canEditResubmit && !returned.canResubmit)
    #expect(returned.editResubmitURL == "/catalog/volumes/vol-1/edit?resubmit=2")
    let entry = row("returned", "publisher")
    #expect(entry.canEditResubmit && entry.canResubmit)
    #expect(entry.editResubmitURL == "/catalog/my-submissions/publisher/vol-1/2/revise")
    #expect(!row("submitted", "volume").canEditResubmit)
    #expect(row("submitted", "volume").editResubmitURL.isEmpty)
  }

  @Test("the page offers Resubmit for a returned entity and not for a returned volume")
  func rendersResubmit() async throws {
    let decided = try decode(
      DecidedPage.self,
      """
      {"items":[{"recordId":"pub-3","version":2,"name":"Alpha","state":"returned"}],"total":1}
      """)
    try await withApp { app in
      app.views.use(.leaf)
      app.get("t") { req async throws -> View in
        I18n.ensureLoaded()
        let meta = await PageMeta.make(req)
        let table = I18n.tables["en"] ?? [:]
        return try await req.view.render(
          "my-submissions",
          MySubmissionsController.context(
            type: req.query["type"] ?? "volume", table: table, basePath: "/catalog", caps: [],
            open: nil, decided: decided, drafts: [], user: user, meta: meta))
      }
      try await app.testing().test(.GET, "t?type=publisher") {
        #expect(
          $0.body.string.contains(#"action="/catalog/my-submissions/publisher/pub-3/2/resubmit""#))
      }
      try await app.testing().test(.GET, "t?type=volume") {
        #expect(!$0.body.string.contains("/resubmit\""))
        #expect($0.body.string.contains(#"href="/catalog/volumes/pub-3/edit?resubmit=2""#))
      }
    }
  }

  // MARK: volume resubmit through the edit page's submit

  private func registerVolumes(
    _ app: Application, timeout: Duration, rendered: NIOLockedValueBox<[String]>
  ) async throws {
    var controller = VolumesController()
    let signedIn = SessionUser(
      sub: "abc", name: "Submitter", email: nil, roles: ["submitter"], accessToken: "tok-123",
      expiry: Date().addingTimeInterval(3600))
    controller.resolveUser = { _ in signedIn }
    controller.resubmitTimeout = timeout
    controller.editFailureRenderer = { _, message in
      rendered.withLockedValue { $0.append(message) }
      return Response(status: formErrorStatus, body: .init(string: message))
    }
    app.memoryEditSessions = NIOLockedValueBox([:])
    app.memoryCache = NIOLockedValueBox([:])
    let volume = VolumeViewModel(
      id: "vol-1", title: "Rusthaven", description: "", notes: "",
      tags: [], systemNames: [], publisherNames: [], studioNames: [], licenseNames: [])
    app.get("seed") { req async throws -> String in
      try await req.editSessions.set(
        userID: "abc", recordType: recordTypeVolume, session: testEditSession(for: volume))
      await req.cacheService.set(
        "catalog:review-queue-totals", value: ["volume": 3], ttlSeconds: 60)
      return "ok"
    }
    app.get("state") { req async -> String in
      let kept = await req.editSessions.get(userID: "abc", recordType: recordTypeVolume) != nil
      let totals: [String: Int]? = await req.cacheService.get("catalog:review-queue-totals")
      return "session=\(kept) totals=\(totals != nil)"
    }
    try app.register(collection: controller)
    try await app.testing().test(.GET, "seed") { _ in }
  }

  private func submitVolume(
    _ app: Application, version: String, _ check: (TestingHTTPResponse) -> Void
  ) async throws {
    try await app.testing().test(
      .POST, "volumes/vol-1/edit",
      beforeRequest: {
        try $0.content.encode(
          ["title": "Rusthaven", "description": "", "notes": "", "resubmitVersion": version],
          as: .urlEncodedForm)
      }, afterResponse: { check($0) })
  }

  @Test("a volume resubmit that lands posts no body, drops the badge counts, and ends at the list")
  func volumeResubmitDone() async throws {
    try await withFakeCatalogAPI(status: .accepted) { app, seen in
      let rendered = NIOLockedValueBox<[String]>([])
      try await registerVolumes(app, timeout: .seconds(5), rendered: rendered)
      try await submitVolume(app, version: "3") { res in
        #expect(res.status == .seeOther)
        #expect(res.headers.first(name: .location) == "/my-submissions?type=volume")
      }
      let call = seen.withLockedValue { $0.first }
      #expect(call?.path == "/volumes/vol-1/versions/3/resubmit")
      #expect(call?.body.isEmpty == true)
      #expect(call?.authorization == "Bearer tok-123")
      try await app.testing().test(.GET, "state") {
        #expect($0.body.string == "session=false totals=false")
      }
      #expect(rendered.withLockedValue { $0.isEmpty })
    }
  }

  @Test(
    "a volume resubmit that fails re-renders the edit page as 422 with the reason, keeping the session",
    arguments: [
      (HTTPStatus.conflict, "changed since you opened"),
      (.internalServerError, "may already have been changed"),
      (.notFound, "was not found"),
    ])
  func volumeResubmitFails(status: HTTPStatus, message: String) async throws {
    try await withFakeCatalogAPI(status: status) { app, _ in
      let rendered = NIOLockedValueBox<[String]>([])
      try await registerVolumes(app, timeout: .seconds(5), rendered: rendered)
      try await submitVolume(app, version: "3") { res in
        #expect(res.status == .unprocessableEntity)
      }
      #expect(rendered.withLockedValue { $0.first?.contains(message) } == true)
      try await app.testing().test(.GET, "state") {
        #expect($0.body.string == "session=true totals=true")
      }
    }
  }

  @Test("a volume resubmit that times out says the outcome is unknown and keeps the session")
  func volumeResubmitTimeout() async throws {
    try await withFakeCatalogAPI(status: .accepted, delay: .seconds(2)) { app, _ in
      let rendered = NIOLockedValueBox<[String]>([])
      try await registerVolumes(app, timeout: .milliseconds(200), rendered: rendered)
      try await submitVolume(app, version: "3") { #expect($0.status == .unprocessableEntity) }
      #expect(
        rendered.withLockedValue { $0.first?.contains("may already have been changed") } == true)
      try await app.testing().test(.GET, "state") {
        #expect($0.body.string == "session=true totals=true")
      }
    }
  }

  @Test("a volume resubmit with a rejected token sends the visitor to sign in again")
  func volumeResubmitSignIn() async throws {
    try await withFakeCatalogAPI(status: .unauthorized) { app, _ in
      let rendered = NIOLockedValueBox<[String]>([])
      try await registerVolumes(app, timeout: .seconds(5), rendered: rendered)
      try await submitVolume(app, version: "3") { res in
        #expect(res.status == .seeOther)
        // The login link returns the visitor to the page they were on.
        let location = res.headers.first(name: .location) ?? ""
        #expect(location.hasPrefix("/auth/login?return_to="))
        #expect(location.contains("volumes/vol-1/edit"))
      }
      #expect(rendered.withLockedValue { $0.isEmpty })
    }
  }

  @Test("a tampered resubmit version falls back to the normal submit and never resubmits")
  func volumeResubmitTampered() async throws {
    try await withFakeCatalogAPI(status: .accepted) { app, seen in
      let rendered = NIOLockedValueBox<[String]>([])
      try await registerVolumes(app, timeout: .seconds(5), rendered: rendered)
      try await submitVolume(app, version: "abc") { #expect($0.status == .unprocessableEntity) }
      #expect(seen.withLockedValue { $0.isEmpty })
      #expect(rendered.withLockedValue { $0.count } == 1)
    }
  }
}
