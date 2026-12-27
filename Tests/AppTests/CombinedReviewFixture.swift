import Foundation
import NIOConcurrencyHelpers
import Testing
import Vapor
import VaporTesting

@testable import App

let combinedViewJSON = """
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

let combinedPreviewJSON = """
  {"current":4,"changesCurrent":true,"creditsChanged":true,"coverFrom":"stg-9",
  "result":[{"field":"title","content":"Rust Haven"},
  {"field":"publisher_ids","key":"pub-9","content":"pub-9"}],
  "submissions":[
  {"version":5,"state":"partially_accepted","changes":[
  {"field":"title","proposed":"Rusthaven 2e","outcome":"replaced","result":"Rust Haven"}]},
  {"version":6,"state":"returned","changes":[
  {"field":"tags","key":"horror","proposed":null,"outcome":"not_applied","result":"horror"}]}]}
  """

struct FakeSeen {
  let method: String
  let path: String
  let authorization: String?
  let body: String
}

struct FakePost {
  var status: HTTPStatus = .ok
  var body = #"{"version":5}"#
  /// Closes the connection mid-response.
  var drop = false
}

/// The fake catalog-api and form helpers the combined review suites share.
protocol CombinedReviewFixture {}

extension CombinedReviewFixture {
  var viewJSON: String { combinedViewJSON }

  static func dropped() -> Response {
    Response(
      status: .ok, headers: ["content-length": "100"],
      body: .init(stream: { writer in _ = writer.write(.error(Abort(.internalServerError))) }))
  }

  func withFake(
    status: HTTPStatus = .ok, gets: [HTTPStatus]? = nil, bodies: [String]? = nil,
    dropGet: Bool = false, pending: String = #"{"items":[],"total":0}"#,
    body: String? = nil, post: FakePost = FakePost(),
    preview: FakePost = FakePost(body: combinedPreviewJSON),
    previewFor: (@Sendable (String) -> FakePost)? = nil,
    _ test: (Application, NIOLockedValueBox<[FakeSeen]>) async throws -> Void
  ) async throws {
    I18n.ensureLoaded()
    let seen = NIOLockedValueBox<[FakeSeen]>([])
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
          FakeSeen(
            method: "GET", path: req.url.path,
            authorization: req.headers.bearerAuthorization?.token,
            body: ""))
      }
      if dropGet { return Self.dropped() }
      return Response(
        status: status, headers: ["content-type": "application/json"], body: .init(string: payload))
    }
    fake.get("review-queue", "pending") { _ -> Response in
      Response(
        status: .ok, headers: ["content-type": "application/json"], body: .init(string: pending))
    }
    fake.post(":plural", ":id", "review", "preview") { req async -> Response in
      seen.withLockedValue {
        $0.append(
          FakeSeen(
            method: "PREVIEW", path: req.url.path,
            authorization: req.headers.bearerAuthorization?.token,
            body: req.body.string ?? ""))
      }
      let preview = previewFor?(req.body.string ?? "") ?? preview
      if preview.drop { return Self.dropped() }
      return Response(
        status: preview.status, headers: ["content-type": "application/json"],
        body: .init(string: preview.body))
    }
    fake.post(":plural", ":id", "review") { req async -> Response in
      seen.withLockedValue {
        $0.append(
          FakeSeen(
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

  func register(_ app: Application, roles: [String]?) throws {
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

  var view: CombinedReviewView {
    get throws { try JSONDecoder().decode(CombinedReviewView.self, from: Data(viewJSON.utf8)) }
  }

  /// A complete form for `viewJSON`: slot `i` takes `options[i]`.
  func completeForm(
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
  func submit(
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

}
