import AdminAPIClient
import CatalogAPIClient
import Foundation
import NIOConcurrencyHelpers
import Redis
import Testing
import VaporTesting

@testable import App

func testEditSession(for volume: VolumeViewModel) -> EditSession {
  EditSession(
    recordId: volume.id,
    fields: [
      "title": .string(volume.title), "description": .string(volume.description),
      "notes": .string(volume.notes),
    ],
    stagedCoverAssetId: nil, sampleAssetIds: nil, createdAt: Date(), updatedAt: Date())
}

func testVersion(
  version: Int, state: String, submittedBy: String = "auth0|submitter",
  reviewedBy: String? = nil, reviewNote: String? = nil
) -> VolumeVersionAttributes {
  VolumeVersionAttributes(
    id: "ver-\(version)", recordId: "1", version: version, title: "Rusthaven",
    description: "", notes: "", format: "", coverAssetId: "", sampleAssetIds: [], state: state,
    baseVersion: version > 1 ? version - 1 : nil, submittedBy: submittedBy,
    submittedAt: Date(timeIntervalSince1970: 0), reviewedBy: reviewedBy, reviewedAt: nil,
    reviewNote: reviewNote, resultingVersion: nil)
}

/// Holds a fake's answer back for `delay`, in slices so a test can release it early by setting
/// `stop`. Returns whether the full delay passed: a request the page gave up on sees `false`.
func holdAnswer(_ delay: Duration, stop: NIOLockedValueBox<Bool>) async -> Bool {
  let end = ContinuousClock.now + delay
  while ContinuousClock.now < end {
    if stop.withLockedValue({ $0 }) { return false }
    try? await Task.sleep(for: .milliseconds(25))
  }
  return true
}
