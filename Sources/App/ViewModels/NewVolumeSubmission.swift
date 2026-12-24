import Foundation
import Vapor

/// The `POST /volumes` request body (catalog-api `createVolumeRequest`). Only `title` is
/// required; the rest come from the caller's edit session for record `new`.
struct CreateVolumeBody: Content, Equatable {
  struct Property: Content, Equatable {
    let name: String
    let kind: String
    let value: String
  }

  struct Credit: Content, Equatable {
    let personId: String
    let contributionType: String
  }

  var title: String
  var description: String
  var notes: String
  var tags: [String]
  var properties: [Property]
  var publisherIds: [String]
  var studioIds: [String]
  var systemIds: [String]
  var licenseIds: [String]
  var credits: [Credit]
  var coverAssetId: String
  var sampleAssetIds: [String]
  /// The session's draft slot, which the new volume takes.
  var reservationId: String?

  /// `title`, `description` and `notes` come from the submitted form; everything else from the
  /// session. A missing session gives a body with those three alone.
  static func make(
    title: String, description: String, notes: String, session: EditSession?
  ) -> CreateVolumeBody {
    CreateVolumeBody(
      title: title.trimmingCharacters(in: .whitespacesAndNewlines),
      description: description, notes: notes,
      tags: session?.stringArrayField("tags") ?? [],
      properties: (session?.objectArrayField("properties") ?? []).compactMap { entry in
        guard let name = entry["name"], let value = entry["value"] else { return nil }
        return Property(name: name, kind: entry["kind"] ?? "string", value: value)
      },
      publisherIds: session?.stringArrayField("publisherIds") ?? [],
      studioIds: session?.stringArrayField("studioIds") ?? [],
      systemIds: session?.stringArrayField("systemIds") ?? [],
      licenseIds: session?.stringArrayField("licenseIds") ?? [],
      credits: (session?.objectArrayField("credits") ?? []).compactMap { entry in
        guard let personId = entry["personId"], let type = entry["contributionType"] else {
          return nil
        }
        return Credit(personId: personId, contributionType: type)
      },
      coverAssetId: session?.stagedCoverAssetId ?? "",
      sampleAssetIds: session?.sampleAssetIds ?? [], reservationId: session?.reservationId)
  }
}

/// Why a create did not produce a volume or a submission. Each case has a `volume_new.err_*`
/// string; none carries catalog-api's own message.
enum CreateFailure: String, Equatable, CaseIterable {
  case capReached
  case forbidden
  case invalidStagedAsset
  case unknownReference
  case unknownVocabularyValue
  case sampleLimit
  case invalidRequest
  case busy
  /// A field is longer, or a list longer, than catalog-api allows (`field_too_long`,
  /// `too_many_items`, `body_too_large`).
  case tooBig
  case stagedAssetChanged
  case unavailable
  /// The request may have reached catalog-api: the volume may exist.
  case outcomeUnknown

  /// The `volume_new` string key for this failure.
  var messageKey: String {
    switch self {
    case .capReached: "volume_new.err_cap"
    case .forbidden: "volume_new.err_forbidden"
    case .invalidStagedAsset: "volume_new.err_staged_asset"
    case .unknownReference: "volume_new.err_reference"
    case .unknownVocabularyValue: "volume_new.err_vocabulary"
    case .sampleLimit: "volume_new.err_sample_limit"
    case .invalidRequest: "volume_new.err_invalid"
    case .busy: "volume_new.err_busy"
    case .tooBig: "volume_new.err_too_big"
    case .stagedAssetChanged: "volume_new.err_staged_changed"
    case .unavailable: "volume_new.err_unavailable"
    case .outcomeUnknown: "volume_new.err_unknown_outcome"
    }
  }
}

enum CreateOutcome: Equatable {
  /// `201`: live. `missingCredits` and `unattachedAssets` hold the raw header values the volume
  /// was created despite.
  case published(id: String, missingCredits: [String], unattachedAssets: [String])
  /// `202`: waiting for review.
  case submitted(id: String)
  case failed(CreateFailure)

  /// Reads a `POST /volumes` response. The `201` body is JSON:API (`data.id`), the `202` body a
  /// plain `{id, version, state}`, and errors `{error, message}`.
  static func classify(status: HTTPStatus, headers: HTTPHeaders, body: Data) -> CreateOutcome {
    let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    switch status {
    case .created:
      let id = (json?["data"] as? [String: Any])?["id"] as? String
      guard let id else { return .failed(.outcomeUnknown) }
      return .published(
        id: id, missingCredits: headers[canonicalForm: "X-Missing-Credit"].map(String.init),
        unattachedAssets: headers[canonicalForm: "X-Unattached-Asset"].map(String.init))
    case .accepted:
      guard let id = json?["id"] as? String else { return .failed(.outcomeUnknown) }
      return .submitted(id: id)
    case .unauthorized, .forbidden:
      return .failed(.forbidden)
    case .badRequest, .conflict:
      return .failed(failure(forErrorCode: json?["error"] as? String))
    case .payloadTooLarge:
      return .failed(.tooBig)
    case .gatewayTimeout:
      // The gateway gave up waiting; catalog-api may still have created the volume.
      return .failed(.outcomeUnknown)
    default:
      return .failed(.unavailable)
    }
  }

  private static func failure(forErrorCode code: String?) -> CreateFailure {
    switch code {
    case "submission_cap_reached": .capReached
    case "invalid_staged_asset": .invalidStagedAsset
    case "unknown_reference": .unknownReference
    case "unknown_vocabulary_value": .unknownVocabularyValue
    case "sample_limit_exceeded": .sampleLimit
    case "draft_exists", "draft_invalid", "draft_busy": .busy
    case "staged_asset_changed": .stagedAssetChanged
    case "field_too_long", "too_many_items", "body_too_large": .tooBig
    default: .invalidRequest
    }
  }
}
