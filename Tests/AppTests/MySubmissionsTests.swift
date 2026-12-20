import Foundation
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
    if I18n.tables.isEmpty { try? I18n.loadTables() }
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
    if I18n.tables.isEmpty { try? I18n.loadTables() }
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
}
