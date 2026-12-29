import Foundation
import Testing
import VaporTesting

@testable import App

@Suite("Submitter wording")
struct SubmitterWordingTests {
  @Test("a _submitter entry replaces its base key and the base keys stay otherwise")
  func overlay() {
    let table = [
      "volumes.add": "Add volume", "volumes.add_submitter": "Submit volume",
      "volumes.title": "Volumes",
    ]
    let result = I18n.withSubmitterWording(table)
    #expect(result["volumes.add"] == "Submit volume")
    #expect(result["volumes.title"] == "Volumes")
  }

  @Test("every _submitter key in en.json has a base key it replaces")
  func submitterKeysHaveBases() throws {
    I18n.ensureLoaded()
    let table = I18n.tables["en"] ?? [:]
    let submitterKeys = table.keys.filter { $0.hasSuffix("_submitter") }
    #expect(submitterKeys.count >= 8)
    for key in submitterKeys {
      #expect(table[String(key.dropLast("_submitter".count))] != nil, "\(key) has no base key")
    }
  }

  @Test("the volume add wording becomes Submit volume for a submitter and stays for a reviewer")
  func volumeWording() {
    I18n.ensureLoaded()
    let table = I18n.tables["en"] ?? [:]
    #expect(I18n.withSubmitterWording(table)["volumes.add"] == "Submit volume")
    #expect(I18n.withSubmitterWording(table)["volume_new.heading"] == "Submit volume")
    #expect(I18n.withSubmitterWording(table)["volume_new.submit"] == "Submit volume")
    #expect(table["volumes.add"] == "Add volume")
  }

  @Test("gating is read from submission-settings and a failure reads as nil")
  func gatingLookup() async throws {
    for (status, body, expected) in [
      (HTTPResponseStatus.ok, #"{"gating":"on"}"#, "on" as String?),
      (.ok, #"{"gating":"off"}"#, "off"),
      (.internalServerError, "{}", nil),
    ] {
      let fake = try await Application.make(Environment(name: "testing", arguments: ["vapor"]))
      fake.http.server.configuration.hostname = "127.0.0.1"
      fake.http.server.configuration.port = 0
      fake.get("submission-settings") { _ -> Response in
        Response(
          status: status, headers: ["content-type": "application/json"], body: .init(string: body))
      }
      try await fake.startup()
      let port = try #require(fake.http.server.shared.localAddress?.port)
      var gating: String?
      do {
        try await withApp { app in
          app.backendConfig = BackendConfig(
            catalogAPIURL: "http://127.0.0.1:\(port)", gameSystemsAPIURL: "unused",
            profilesAPIURL: "unused", gameRoomAPIURL: "unused", adminAPIURL: nil,
            volumeTagsLimit: 20)
          app.get("t") { req async -> String in await req.catalogAPI.submissionGating() ?? "nil" }
          try await app.testing().test(.GET, "t") { res in gating = res.body.string }
        }
      } catch {
        try? await fake.asyncShutdown()
        throw error
      }
      try await fake.asyncShutdown()
      #expect(gating == (expected ?? "nil"))
    }
  }
}
