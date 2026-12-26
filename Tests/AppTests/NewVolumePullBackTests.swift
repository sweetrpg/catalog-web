import Foundation
import NIOConcurrencyHelpers
import Testing
import VaporTesting

@testable import App

@Suite("New-volume pull-back")
struct NewVolumePullBackTests {
  /// What the fake catalog-api saw: `METHOD path` per request.
  private typealias Seen = NIOLockedValueBox<[String]>

  /// A stand-in catalog-api. The resubmit route answers `resubmit`; the draft-reservation route
  /// answers "no slot needed" and is recorded, so a test can show it was not called.
  private func withFake(
    resubmit: HTTPStatus = .accepted,
    versions: String =
      #"[{"version":2,"state":"submitted"},{"version":3,"state":"returned"},{"version":1,"state":"returned"}]"#,
    _ test: (Application, Seen) async throws -> Void
  ) async throws {
    I18n.ensureLoaded()
    let seen = Seen([])
    let fake = try await Application.make(Environment(name: "testing", arguments: ["vapor"]))
    fake.http.server.configuration.hostname = "127.0.0.1"
    fake.http.server.configuration.port = 0
    fake.post("volumes", ":id", "versions", ":version", "resubmit") { req async -> Response in
      seen.withLockedValue { $0.append("POST \(req.url.path)") }
      return Response(
        status: resubmit, headers: ["content-type": "application/json"],
        body: .init(string: #"{"version":4,"state":"submitted"}"#))
    }
    fake.post("volume-drafts") { req async -> Response in
      seen.withLockedValue { $0.append("POST \(req.url.path)") }
      return Response(
        status: .ok, headers: ["content-type": "application/json"],
        body: .init(string: #"{"required":false}"#))
    }
    fake.get("volumes", ":id", "versions") { req async -> Response in
      seen.withLockedValue { $0.append("GET \(req.url.path)") }
      return Response(
        status: .ok, headers: ["content-type": "application/json"], body: .init(string: versions))
    }
    fake.get("volumes", ":id") { _ async -> Response in Response(status: .notFound) }
    fake.get("**") { _ async -> Response in Response(status: .internalServerError) }
    try await fake.startup()
    let port = try #require(fake.http.server.shared.localAddress?.port)
    do {
      try await withApp { app in
        app.views.use(.leaf)
        app.memoryEditSessions = NIOLockedValueBox([:])
        app.memoryCache = NIOLockedValueBox([:])
        app.editSessionRedisConfigured = true
        app.backendConfig = BackendConfig(
          catalogAPIURL: "http://127.0.0.1:\(port)", gameSystemsAPIURL: "unused",
          profilesAPIURL: "unused", gameRoomAPIURL: "unused", adminAPIURL: nil,
          volumeTagsLimit: 20)
        var controller = NewVolumeController()
        controller.resolveUser = { _ in
          SessionUser(
            sub: "abc", name: "Person", email: nil, roles: ["submitter"], accessToken: "tok-1",
            expiry: Date().addingTimeInterval(3600))
        }
        try app.register(collection: controller)
        var volumes = VolumesController()
        volumes.resolveUser = { _ in
          SessionUser(
            sub: "abc", name: "Person", email: nil, roles: ["submitter"], accessToken: "tok-1",
            expiry: Date().addingTimeInterval(3600))
        }
        try app.register(collection: volumes)
        try await test(app, seen)
      }
    } catch {
      try? await fake.asyncShutdown()
      throw error
    }
    try await fake.asyncShutdown()
  }

  private func store(_ app: Application, recordID: String) {
    app.memoryEditSessions?.withLockedValue {
      $0["edit-session:abc:volume"] = EditSession(
        recordId: recordID,
        fields: ["title": .string("Rusthaven"), "description": .string("Old text")],
        stagedCoverAssetId: nil, sampleAssetIds: nil, createdAt: Date(), updatedAt: Date())
    }
  }

  private func sessionTitle(_ app: Application) -> String? {
    app.memoryEditSessions?.withLockedValue { $0["edit-session:abc:volume"] }?
      .stringField("title")
  }

  @Test(
    "the page restores the pulled-back session's values and keeps its session routes on the real id"
  )
  func restores() async throws {
    try await withFake { app, seen in
      store(app, recordID: "vol-9")
      try await app.testing().test(.GET, "volumes/new/from/vol-9?resubmit=3") { res in
        #expect(res.status == .ok)
        let body = res.body.string
        #expect(body.contains(#"value="Rusthaven""#))
        #expect(body.contains("Old text"))
        #expect(body.contains("/volumes/new/from/vol-9/edit/session/fields"))
        #expect(body.contains(#"action="/volumes/new/from/vol-9""#))
        #expect(body.contains(#"name="resubmitVersion" value="3""#))
      }
      // The pull-back already holds the slot: opening the page asks for none.
      #expect(seen.withLockedValue { $0.isEmpty })
    }
  }

  @Test("a session for another record gets the continue-or-discard choice, not this form")
  func otherSessionConflicts() async throws {
    try await withFake { app, _ in
      store(app, recordID: "vol-other")
      try await app.testing().test(.GET, "volumes/new/from/vol-9?resubmit=3") { res in
        #expect(!res.body.string.contains(#"name="resubmitVersion""#))
        #expect(res.body.string.contains("vol-other"))
      }
    }
  }

  @Test("with no session left the page goes back to My submissions")
  func noSessionRedirects() async throws {
    try await withFake { app, _ in
      try await app.testing().test(.GET, "volumes/new/from/vol-9?resubmit=3") { res in
        #expect(res.status == .seeOther)
        #expect(res.headers.first(name: .location) == "/my-submissions?type=volume")
      }
    }
  }

  @Test("the edit page of a never-published volume with a held session restores it instead")
  func editLinkRedirectsToRestore() async throws {
    try await withFake { app, _ in
      store(app, recordID: "vol-9")
      try await app.testing().test(.GET, "volumes/vol-9/edit") { res in
        #expect(res.status == .seeOther)
        #expect(res.headers.first(name: .location) == "/volumes/new/from/vol-9")
      }
      try await app.testing().test(.GET, "volumes/vol-8/edit") { #expect($0.status == .notFound) }
    }
  }

  @Test("an id that is not a record id is a 404")
  func badIDIs404() async throws {
    try await withFake { app, _ in
      try await app.testing().test(.GET, "volumes/new/from/new") { #expect($0.status == .notFound) }
    }
  }

  @Test("autosave on the real id writes the pulled-back session")
  func autosaveWritesSession() async throws {
    try await withFake { app, _ in
      store(app, recordID: "vol-9")
      try await app.testing().test(
        .POST, "volumes/new/from/vol-9/edit/session/fields",
        beforeRequest: { try $0.content.encode(["title": "Renamed"], as: .json) }
      ) { #expect($0.status == .noContent) }
      #expect(sessionTitle(app) == "Renamed")
    }
  }

  @Test("submit saves the form into the session, resubmits that version, and ends the session")
  func submitResubmits() async throws {
    try await withFake { app, seen in
      store(app, recordID: "vol-9")
      try await app.testing().test(
        .POST, "volumes/new/from/vol-9",
        beforeRequest: {
          try $0.content.encode(
            ["title": "Edited", "description": "", "notes": "", "resubmitVersion": "3"],
            as: .urlEncodedForm)
        }
      ) { res in
        #expect(res.status == .seeOther)
        #expect(res.headers.first(name: .location) == "/my-submissions?type=volume")
      }
      #expect(seen.withLockedValue { $0 } == ["POST /volumes/vol-9/versions/3/resubmit"])
      #expect(sessionTitle(app) == nil)
    }
  }

  @Test("a submit without a version resubmits the latest returned one")
  func submitDerivesVersion() async throws {
    try await withFake { app, seen in
      store(app, recordID: "vol-9")
      try await app.testing().test(
        .POST, "volumes/new/from/vol-9",
        beforeRequest: {
          try $0.content.encode(
            ["title": "Edited", "description": "", "notes": ""], as: .urlEncodedForm)
        }
      ) { #expect($0.status == .seeOther) }
      #expect(
        seen.withLockedValue { $0 }
          == ["GET /volumes/vol-9/versions", "POST /volumes/vol-9/versions/3/resubmit"])
    }
  }

  @Test("a submit without a version and none returned shows the refusal and keeps the session")
  func submitWithoutReturnedVersion() async throws {
    try await withFake(versions: #"[{"version":2,"state":"submitted"}]"#) { app, seen in
      store(app, recordID: "vol-9")
      try await app.testing().test(
        .POST, "volumes/new/from/vol-9",
        beforeRequest: {
          try $0.content.encode(
            ["title": "Edited", "description": "", "notes": ""], as: .urlEncodedForm)
        }
      ) { res in
        #expect(res.status == .ok)
        #expect(res.body.string.contains("changed since you opened this page"))
      }
      #expect(seen.withLockedValue { $0 } == ["GET /volumes/vol-9/versions"])
      #expect(sessionTitle(app) == "Edited")
    }
  }

  @Test(
    "a refused resubmit shows the form again with the entries and keeps the session",
    arguments: [
      (HTTPStatus.conflict, "changed since you opened this page"),
      (.badRequest, "could not be changed"),
    ])
  func refused(status: HTTPStatus, message: String) async throws {
    try await withFake(resubmit: status) { app, _ in
      store(app, recordID: "vol-9")
      try await app.testing().test(
        .POST, "volumes/new/from/vol-9",
        beforeRequest: {
          try $0.content.encode(
            ["title": "Edited", "description": "", "notes": "", "resubmitVersion": "3"],
            as: .urlEncodedForm)
        }
      ) { res in
        #expect(res.body.string.contains(#"value="Edited""#))
        #expect(res.body.string.contains(message))
      }
      #expect(sessionTitle(app) == "Edited")
    }
  }

  @Test("a blank title is refused before anything is sent")
  func blankTitle() async throws {
    try await withFake { app, seen in
      store(app, recordID: "vol-9")
      try await app.testing().test(
        .POST, "volumes/new/from/vol-9",
        beforeRequest: {
          try $0.content.encode(
            ["title": "  ", "description": "", "notes": "", "resubmitVersion": "3"],
            as: .urlEncodedForm)
        }
      ) { res in
        #expect(res.body.string.contains("title-error"))
      }
      #expect(seen.withLockedValue { $0.isEmpty })
    }
  }
}
