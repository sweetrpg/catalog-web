import Foundation
import NIOConcurrencyHelpers
import Testing
import VaporTesting

@testable import App

@Suite("Entry users")
struct EntryUsersTests {
  /// A stand-in catalog-api on a free port. `queue` answers every pending-queue request and
  /// `hold` delays that answer until released; the volume version read always answers.
  private func withFake<T>(
    status: HTTPStatus = .ok, queue: String, queues: [String: String] = [:],
    pages: [String: String] = [:], holdStart: String = "0", hold: NIOLockedValueBox<Bool>? = nil,
    requests: NIOLockedValueBox<Int> = .init(0), _ run: (Application) async throws -> T
  ) async throws -> T {
    let fake = try await Application.make(Environment(name: "testing", arguments: ["vapor"]))
    fake.http.server.configuration.hostname = "127.0.0.1"
    fake.http.server.configuration.port = 0
    fake.get("review-queue", "pending") { req -> Response in
      let start = req.query[String.self, at: "start"] ?? "0"
      let body = pages[start] ?? queues[req.query[String.self, at: "type"] ?? ""] ?? queue
      requests.withLockedValue { $0 += 1 }
      while start == holdStart, hold?.withLockedValue({ $0 }) == true {
        try await Task.sleep(for: .milliseconds(20))
      }
      return Response(
        status: status, headers: ["content-type": "application/json"], body: .init(string: body))
    }
    fake.get("volumes", ":id", "versions", ":version") { _ -> Response in
      let encoder = JSONEncoder()
      encoder.dateEncodingStrategy = .iso8601
      let attributes = try String(
        decoding: encoder.encode(testVersion(version: 1, state: "submitted")), as: UTF8.self)
      return Response(
        status: .ok, headers: ["content-type": "application/json"],
        body: .init(string: attributes))
    }
    try await fake.startup()
    guard let port = fake.http.server.shared.localAddress?.port else {
      try await fake.asyncShutdown()
      throw Abort(.internalServerError, reason: "fake catalog-api has no port")
    }
    do {
      let result = try await withApp { app in
        app.backendConfig = BackendConfig(
          catalogAPIURL: "http://127.0.0.1:\(port)", gameSystemsAPIURL: "unused",
          profilesAPIURL: "unused", gameRoomAPIURL: "unused", adminAPIURL: nil,
          volumeTagsLimit: 20)
        app.entryUsersTimeout = .seconds(30)
        return try await run(app)
      }
      try await fake.asyncShutdown()
      return result
    } catch {
      try? await fake.asyncShutdown()
      throw error
    }
  }

  private func lookup(_ app: Application, _ references: [PendingReference]) async throws
    -> [String: EntryUsers]
  {
    let found = NIOLockedValueBox<[String: EntryUsers]>([:])
    app.get("test-users") { req async throws -> String in
      let users = await entryUsers(references, excluding: "vol-1", req: req, token: "t")
      found.withLockedValue { $0 = users }
      return "ok"
    }
    try await app.testing().test(.GET, "test-users") { _ in }
    return found.withLockedValue { $0 }
  }

  private static let ref = PendingReference(type: "publisher", id: "pub-1", state: "submitted")
  private static let key = entryFieldKey(ref)

  @Test("the other volumes using an entry are listed, this one is not, and the overflow is counted")
  func listsOthers() async throws {
    let queue = """
      {"items":[{"record":{"recordId":"pub-1","version":1,"name":"Acme"},
      "usedBy":[{"id":"vol-1","version":1,"title":"This"},{"id":"vol-2","version":3,"title":"Other"}],
      "usedByTotal":25}],"total":1}
      """
    try await withFake(queue: queue) { app in
      let result = try await lookup(app, [Self.ref])
      let users = try #require(result[Self.key])
      #expect(users.uses.map(\.title) == ["Other"])
      #expect(users.uses.first?.url == "/volumes/vol-2/versions/3")
      #expect(users.more == 23)
      #expect(users.moreText([:]) == "and 23 more")
    }
  }

  @Test("this volume counted in the total but past the listed page is not left over as another")
  func offByOne() async throws {
    let queue = """
      {"items":[{"record":{"recordId":"pub-1","version":1,"name":"Acme"},
      "usedBy":[{"id":"vol-2","version":1,"title":"Other"}],"usedByTotal":2}],"total":1}
      """
    try await withFake(queue: queue) { app in
      let result = try await lookup(app, [Self.ref])
      let users = try #require(result[Self.key])
      #expect(users.uses.count == 1)
      #expect(users.more == 0)
    }
  }

  @Test("several entries of one type are read from one pass over its queue")
  func oneRequestPerType() async throws {
    let queue = """
      {"items":[{"record":{"recordId":"pub-1","version":1,"name":"A"},
      "usedBy":[{"id":"vol-2","version":1,"title":"Two"}],"usedByTotal":2},
      {"record":{"recordId":"pub-2","version":1,"name":"B"},
      "usedBy":[{"id":"vol-3","version":1,"title":"Three"}],"usedByTotal":2}],"total":2}
      """
    let requests = NIOLockedValueBox(0)
    let second = PendingReference(type: "publisher", id: "pub-2", state: "submitted")
    try await withFake(queue: queue, requests: requests) { app in
      let result = try await lookup(app, [Self.ref, second])
      #expect(result[Self.key]?.uses.map(\.title) == ["Two"])
      #expect(result[entryFieldKey(second)]?.uses.map(\.title) == ["Three"])
    }
    #expect(requests.withLockedValue { $0 } == 1)
  }

  @Test("an entry that is not in the queue has no other users")
  func notInQueue() async throws {
    try await withFake(queue: #"{"items":[],"total":0}"#) { app in
      let result = try await lookup(app, [Self.ref])
      #expect(result[Self.key] == nil)
    }
  }

  @Test("a catalog-api failure leaves the entry without a list instead of failing")
  func failsOpen() async throws {
    try await withFake(status: .internalServerError, queue: "{}") { app in
      let result = try await lookup(app, [Self.ref])
      #expect(result[Self.key] == nil)
    }
  }

  @Test("a failing page keeps its own error instead of reading as a timeout")
  func failureIsNotATimeout() async throws {
    try await withFake(status: .internalServerError, queue: "{}") { app in
      let outcome = NIOLockedValueBox<String>("")
      app.get("test-page-error") { req async throws -> String in
        do {
          _ = try await req.catalogAPI.fetchPendingItems(
            type: "publisher", ids: ["pub-1"], token: "t", pageTimeout: .seconds(30))
        } catch let abort as Abort {
          outcome.withLockedValue { $0 = abort.status == .gatewayTimeout ? "timeout" : "other" }
        } catch {
          outcome.withLockedValue { $0 = "other" }
        }
        return "ok"
      }
      try await app.testing().test(.GET, "test-page-error") { _ in }
      #expect(outcome.withLockedValue { $0 } == "other")
    }
  }

  @Test("a queue that does not answer within the timeout leaves the entry without a list")
  func timesOut() async throws {
    let hold = NIOLockedValueBox(true)
    try await withFake(queue: #"{"items":[],"total":0}"#, hold: hold) { app in
      defer { hold.withLockedValue { $0 = false } }
      app.entryUsersTimeout = .milliseconds(100)
      let result = try await lookup(app, [Self.ref])
      #expect(result[Self.key] == nil)
    }
  }

  private static let entryPage = """
    {"items":[{"record":{"recordId":"pub-1","version":1,"name":"Acme"},
    "usedBy":[{"id":"vol-2","version":1,"title":"Other"}],"usedByTotal":2}],"total":150}
    """
  private static let emptyPage = #"{"items":[],"total":150}"#

  @Test("an entry past the first page of a long queue is still found")
  func longQueue() async throws {
    try await withFake(queue: Self.emptyPage, pages: ["100": Self.entryPage]) { app in
      let result = try await lookup(app, [Self.ref])
      #expect(result[Self.key]?.uses.map(\.title) == ["Other"])
    }
  }

  @Test("a page that does not answer within its budget leaves the entry without a list")
  func laterPageTimesOut() async throws {
    let hold = NIOLockedValueBox(true)
    try await withFake(
      queue: Self.emptyPage, pages: ["100": Self.entryPage], holdStart: "100", hold: hold
    ) { app in
      defer { hold.withLockedValue { $0 = false } }
      app.entryUsersTimeout = .milliseconds(100)
      let result = try await lookup(app, [Self.ref])
      #expect(result[Self.key] == nil)
    }
  }

  // MARK: the screens

  private func screen(_ app: Application, _ path: String) async throws -> (HTTPStatus, String) {
    let user = SessionUser(
      sub: "ed", name: "Ed", email: nil, roles: ["editor"], accessToken: "tok",
      expiry: Date().addingTimeInterval(3600))
    var review = VolumeReviewController()
    review.resolveUser = { _ in user }
    var reject = VolumeRejectController()
    reject.resolveUser = { _ in user }
    app.views.use(.leaf)
    try app.register(collection: review)
    try app.register(collection: reject)
    var out: (HTTPStatus, String) = (.internalServerError, "")
    try await app.testing().test(.GET, path) { out = ($0.status, $0.body.string) }
    return out
  }

  private static let publisherQueue = """
    {"items":[{"record":{"recordId":"pub-1","version":1,"name":"Acme"},
    "usedBy":[{"id":"vol-2","version":1,"title":"Other Volume"}],"usedByTotal":2}],"total":1}
    """

  private static let volumeQueue = """
    {"items":[{"record":{"recordId":"vol-1","version":1,"title":"This"},
    "references":[{"type":"publisher","id":"pub-1","state":"submitted"}]}],"total":1}
    """

  @Test(
    "both screens list the other users beside an entry's choices",
    arguments: [
      "review-queue/volumes/vol-1/versions/1", "review-queue/volumes/vol-1/versions/1/reject",
    ])
  func screensShowUsers(path: String) async throws {
    try await withFake(
      queue: Self.volumeQueue, queues: ["publisher": Self.publisherQueue]
    ) { app in
      let (status, body) = try await screen(app, path)
      #expect(status == .ok)
      #expect(body.contains("Also used by these submissions"))
      #expect(body.contains(">Other Volume</a>"))
    }
  }

  @Test(
    "both screens still render, without a list, when the entry queue fails",
    arguments: [
      "review-queue/volumes/vol-1/versions/1", "review-queue/volumes/vol-1/versions/1/reject",
    ])
  func screensSurviveFailure(path: String) async throws {
    // The volume's own item is served; only the publisher queue errors.
    try await withFake(queue: Self.volumeQueue, queues: ["publisher": "not json"]) { app in
      let (status, body) = try await screen(app, path)
      #expect(status == .ok)
      #expect(body.contains("pub-1"))
      #expect(!body.contains("Also used by these submissions"))
    }
  }
}
