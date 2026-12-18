import Foundation
import Testing
import VaporTesting

@testable import App

/// Sends requests through the real router with both controllers registered as in routes.swift.
/// A `404` here means no route matched; an anonymous caller that reaches a handler is refused.
@Suite("New-volume session routes")
struct DiscardRouteTests {
  private func withRoutes(_ body: (Application) async throws -> Void) async throws {
    try await withApp { app in
      app.views.use(.leaf)
      try app.register(collection: NewVolumeController())
      try app.register(collection: VolumesController())
      try await body(app)
    }
  }

  private static let postTails = [
    "edit/session/fields", "edit/session/associations", "edit/session/credits",
    "edit/session/properties", "edit/session/samples", "edit/session/cover",
    "edit/session/discard", "edit/vocabulary/tag", "edit/vocabulary/contribution-type",
    "edit/vocabulary/property-name",
    "create-entity",
  ]

  @Test(
    "every POST the new-volume page makes reaches a handler for record new and for a volume",
    arguments: postTails, ["new", "abc123"])
  func postReachesAHandler(tail: String, volumeID: String) async throws {
    try await withRoutes { app in
      try await app.testing().test(
        .POST, "volumes/\(volumeID)/\(tail)",
        beforeRequest: { req in
          try req.content.encode(["redirect": "/browse"], as: .urlEncodedForm)
        }
      ) { res in
        #expect(res.status != .notFound, "no route matched volumes/\(volumeID)/\(tail)")
      }
    }
  }

  @Test(
    "the session routes refuse an anonymous caller for record new",
    arguments: [
      "edit/session/fields", "edit/session/associations", "edit/session/credits",
      "edit/session/properties", "edit/session/samples", "edit/session/cover",
      "edit/session/discard",
    ])
  func anonymousIsRefused(tail: String) async throws {
    try await withRoutes { app in
      try await app.testing().test(
        .POST, "volumes/new/\(tail)",
        beforeRequest: { req in
          try req.content.encode(["redirect": "/browse"], as: .urlEncodedForm)
        }
      ) { res in
        #expect(res.status == .forbidden)
      }
    }
  }

  @Test("GET on the new-volume discard path goes back to the new-volume page")
  func getRedirectsToNewVolume() async throws {
    try await withRoutes { app in
      try await app.testing().test(.GET, "volumes/new/edit/session/discard") { res in
        #expect(res.status == .seeOther)
        #expect(res.headers.first(name: .location) == "/volumes/new")
      }
    }
  }

  @Test("GET on a volume's discard path goes back to that volume's edit page")
  func getRedirectsToEdit() async throws {
    try await withRoutes { app in
      try await app.testing().test(.GET, "volumes/abc123/edit/session/discard") { res in
        #expect(res.status == .seeOther)
        #expect(res.headers.first(name: .location) == "/volumes/abc123/edit")
      }
    }
  }

  @Test("the new-volume page and its submit still resolve")
  func newVolumePageRoutesResolve() async throws {
    try await withRoutes { app in
      try await app.testing().test(.GET, "volumes/new") { res in
        #expect(res.status != .notFound)
      }
      try await app.testing().test(.POST, "volumes/new") { res in
        #expect(res.status != .notFound)
      }
    }
  }

  @Test(
    "a discard GET never puts an id with control characters or a backslash in the redirect",
    arguments: ["ab%0D%0Ac", "ab%0Ac", "a%5Cb"])
  func getRedirectIsSameSiteForOddIDs(id: String) async throws {
    try await withRoutes { app in
      try await app.testing().test(.GET, "volumes/\(id)/edit/session/discard") { res in
        let location = res.headers.first(name: .location) ?? ""
        #expect(res.status == .seeOther)
        #expect(location == "/browse")
        #expect(!location.contains("\r") && !location.contains("\n"))
      }
    }
  }
}
