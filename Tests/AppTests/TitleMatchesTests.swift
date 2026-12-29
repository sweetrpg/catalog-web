import Foundation
import NIOConcurrencyHelpers
import Testing
import VaporTesting

@testable import App

private func volume(_ id: String, _ title: String, systems: [String] = [], deleted: Bool = false)
  -> VolumeViewModel
{
  var v = VolumeViewModel(
    id: id, title: title, description: "", notes: "", tags: [], systemNames: [],
    publisherNames: [], studioNames: [], licenseNames: [])
  v.systemIds = systems
  v.isDeleted = deleted
  return v
}

@Suite("Title matches")
struct TitleMatchesTests {
  @Test("matching ignores case, surrounding space and Unicode form")
  func normalizedMatch() {
    let volumes = [volume("v1", "Café Guide"), volume("v2", "Other")]
    let found = titleMatches(
      in: volumes, title: "  cafe\u{301} GUIDE ", systemIDs: [], basePath: "/catalog")
    #expect(found == [TitleMatch(title: "Café Guide", url: "/catalog/volumes/v1")])
  }

  @Test("with systems selected only volumes sharing one match; with none, any does")
  func systemRule() {
    let volumes = [volume("v1", "Guide", systems: ["a"]), volume("v2", "Guide", systems: ["b"])]
    #expect(
      titleMatches(in: volumes, title: "Guide", systemIDs: ["b"], basePath: "").map(\.url)
        == ["/volumes/v2"])
    #expect(titleMatches(in: volumes, title: "Guide", systemIDs: [], basePath: "").count == 2)
    #expect(titleMatches(in: volumes, title: "Guide", systemIDs: ["z"], basePath: "").isEmpty)
  }

  @Test("deleted volumes, partial titles and an empty title do not match")
  func exclusions() {
    let volumes = [volume("v1", "Guide", deleted: true), volume("v2", "Guide to Ruins")]
    #expect(titleMatches(in: volumes, title: "Guide", systemIDs: [], basePath: "").isEmpty)
    #expect(titleMatches(in: volumes, title: "   ", systemIDs: [], basePath: "").isEmpty)
  }

  @Test("at most five volumes are listed")
  func limit() {
    let volumes = (1...8).map { volume("v\($0)", "Same") }
    #expect(titleMatches(in: volumes, title: "same", systemIDs: [], basePath: "").count == 5)
  }

  @Test("the new-volume page wires the notice to the module and the endpoint")
  func pageWiring() async throws {
    try await withApp { app in
      app.views.use(.leaf)
      app.get("test-new-dup") { req async throws -> View in
        try await req.view.render(
          "volumes/new",
          NewVolumeContext(
            title: "", description: "", notes: "", titleError: false, reviewed: false,
            sessionAvailable: true,
            user: LeafUser(
              SessionUser(
                sub: "abc", name: "Sub", email: nil, roles: ["submitter"], accessToken: "t",
                expiry: Date().addingTimeInterval(3600))),
            meta: await PageMeta.make(req)))
      }
      try await app.testing().test(.GET, "test-new-dup") { res in
        let body = res.body.string
        #expect(body.contains("data-title-duplicates"))
        #expect(body.contains("/volumes/new/title-matches"))
        #expect(body.contains("data-title-notice"))
        #expect(body.contains("data-title-input"))
        #expect(body.contains("title-duplicates.js"))
        #expect(body.contains("A volume with this title is already listed:"))
      }
    }
  }
}
