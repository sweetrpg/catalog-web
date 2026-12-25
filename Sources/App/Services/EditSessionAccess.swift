import Foundation
import NIOConcurrencyHelpers
import Redis
import Tracing
import Vapor

/// Names the Redis connection this app reads/writes the durable volume-edit session store on -
/// a distinct connection from both this app's own cache Redis (`.default`, DB 1) and the shared
/// auth session Redis (`.sharedSession`), pointed instead at DB 2 on catalog-api's own Redis
/// instance in `sweetrpg-catalog`. See docs/frontend-conventions.md's edit-session schema in
/// sweetrpg/platform, and `configure.swift`.
extension RedisID {
  static let editSession = RedisID("editSession")
}

/// A `fields` value: catalog-api's `patchVolumeRequest` (what `finalize-session` decodes a
/// session's `fields` map into) has both scalar fields (title, description, notes, format -
/// plain strings) and list-shaped ones (publisherIds/studioIds - `[]string`; credits/properties
/// - `[]struct{...}`), so `fields` can't be a homogeneous `[String: String]`. Covers exactly
/// the shapes Volume's editable fields actually need, not general-purpose JSON.
enum FieldValue: Codable, Equatable, Sendable {
  case string(String)
  case stringArray([String])
  case objectArray([[String: String]])

  init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    if let value = try? container.decode(String.self) {
      self = .string(value)
    } else if let value = try? container.decode([String].self) {
      self = .stringArray(value)
    } else if let value = try? container.decode([[String: String]].self) {
      self = .objectArray(value)
    } else {
      throw DecodingError.typeMismatch(
        FieldValue.self,
        DecodingError.Context(
          codingPath: decoder.codingPath,
          debugDescription: "Expected a string, an array of strings, or an array of objects"))
    }
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .string(let value): try container.encode(value)
    case .stringArray(let value): try container.encode(value)
    case .objectArray(let value): try container.encode(value)
    }
  }
}

/// Mirrors the JSON schema catalog-api's `editsession.Session` reads at finalize time - the two
/// sides are independently maintained (Swift here, Go there) but must agree on wire shape.
/// `createdAt`/`updatedAt` are encoded/decoded manually (not through Redis's `asJSON`/`toJSON`
/// convenience helpers, whose default `JSONEncoder` encodes `Date` as a epoch-seconds number,
/// not the RFC3339 string Go's `time.Time` JSON unmarshaling expects) - see `EditSessionStore`.
struct EditSession: Codable, Sendable {
  var recordId: String
  var fields: [String: FieldValue]
  var stagedCoverAssetId: String?
  var sampleAssetIds: [String]?
  var createdAt: Date
  var updatedAt: Date
  /// The draft slot reserved for this session (`POST /volume-drafts`); catalog-api reads it at
  /// finalize. Absent for an editor or admin, when gating is off, and for a session older than
  /// the reservation.
  var reservationId: String?
  /// Set only in memory, for the write that stores a slot just taken: if that write fails the
  /// slot is given back. Never stored.
  var slotJustTaken = false
  /// Set only in memory, on the write of a new volume's first autosave: the content is saved
  /// now, so the slot is renewed (which records the save) even though it was just taken.
  var firstSave = false

  private enum CodingKeys: String, CodingKey {
    case recordId, fields, stagedCoverAssetId, sampleAssetIds, createdAt, updatedAt, reservationId
  }

  /// Reads `key` as a string field, or `nil` if absent or a different shape.
  func stringField(_ key: String) -> String? {
    if case .string(let value)? = fields[key] { return value }
    return nil
  }

  /// Reads `key` as a string-array field, or `nil` if absent or a different shape.
  func stringArrayField(_ key: String) -> [String]? {
    if case .stringArray(let value)? = fields[key] { return value }
    return nil
  }

  /// Reads `key` as an object-array field (credits/properties), or `nil` if absent or a
  /// different shape.
  func objectArrayField(_ key: String) -> [[String: String]]? {
    if case .objectArray(let value)? = fields[key] { return value }
    return nil
  }
}

/// Reads/writes the caller's in-flight edit session for a given record type. catalog-web is the
/// primary writer of this store (catalog-api only reads it at finalize time and deletes it once
/// finalize completes, plus one exception for pull-back - see catalog-api's own
/// `editsession` package doc comment).
struct EditSessionStore {
  let request: Request

  private static let encoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    return encoder
  }()

  private static let decoder: JSONDecoder = {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return decoder
  }()

  private func key(userID: String, recordType: String) -> RedisKey {
    RedisKey("edit-session:\(userID):\(recordType)")
  }

  /// Fetches the caller's in-flight session for `recordType`, or `nil` if none exists or Redis
  /// isn't configured (fails open, same contract as `SessionUserAccess`'s read).
  func get(userID: String, recordType: String) async -> EditSession? {
    await withSpan("edit-session-get") { _ in
      request.logger.debug(
        "EditSessionAccess.get: enter",
        metadata: ["userID": "\(userID)", "recordType": "\(recordType)"])

      if let memory = request.application.memoryEditSessions {
        return memory.withLockedValue { $0[key(userID: userID, recordType: recordType).rawValue] }
      }
      guard request.application.editSessionRedisConfigured else {
        request.logger.debug(
          "EditSessionAccess.get: redis not configured",
          metadata: ["userID": "\(userID)", "recordType": "\(recordType)"])
        return nil
      }

      guard
        let raw = try? await request.redis(.editSession).get(
          key(userID: userID, recordType: recordType), as: String.self
        ).get(),
        let data = raw.data(using: .utf8),
        let session = try? Self.decoder.decode(EditSession.self, from: data)
      else {
        request.logger.debug(
          "EditSessionAccess.get: miss",
          metadata: ["userID": "\(userID)", "recordType": "\(recordType)"])
        return nil
      }

      request.logger.debug(
        "EditSessionAccess.get: hit",
        metadata: [
          "userID": "\(userID)",
          "recordType": "\(recordType)",
          "recordId": "\(session.recordId)",
          "fieldKeys": "\(session.fields.keys.sorted().joined(separator: ","))",
          "hasStagedCover": "\(session.stagedCoverAssetId != nil)",
          "sampleCount": "\(session.sampleAssetIds?.count ?? 0)",
        ])
      return session
    }
  }

  /// Whether the session store answers a PING. `get` fails open and so cannot report an outage.
  /// A store that is not configured, or does not answer within the draft-list timeout, is not
  /// reachable.
  func isReachable() async -> Bool {
    if request.application.memoryEditSessions != nil { return true }
    guard request.application.editSessionRedisConfigured else { return false }
    let request = request
    let answered = await withTimeout(request.application.draftListTimeout) {
      (try? await request.redis(.editSession).ping().get()) != nil
    }
    return answered ?? false
  }

  /// Writes `session` for the caller's `recordType`, overwriting any existing one. Throws if
  /// Redis isn't configured or the write fails - unlike reads, a session write is a user-visible
  /// action ("start editing") that must not silently no-op.
  ///
  /// With `token` (the caller's), a failed write of a session whose slot was just taken gives
  /// that slot back, so a reservation is never left without a session; and after a good write a
  /// session holding an older slot restarts that slot's expiry, so saving and uploading keep the
  /// draft alive. The renewal never fails the save.
  func set(
    userID: String, recordType: String, session: EditSession, token: String? = nil
  ) async throws {
    do {
      try await write(userID: userID, recordType: recordType, session: session)
    } catch {
      if session.slotJustTaken, let token, let draftID = session.reservationId {
        await request.catalogAPI.releaseVolumeDraft(id: draftID, token: token)
      }
      throw error
    }
    if let token, !session.slotJustTaken || session.firstSave, let draftID = session.reservationId {
      request.application.draftRenewals.renew(
        draftID: draftID, token: token, client: request.application.client,
        baseURL: request.backendConfig.catalogAPIURL, logger: request.application.logger)
    }
  }

  /// Saves the caller's volume session, giving back a slot just taken if the write fails and
  /// renewing an older slot if it succeeds.
  /// A write that fails (the store is full or unreachable) is a form error that says the draft
  /// could not be saved, not an unrelated server error.
  func save(_ session: EditSession, for user: SessionUser) async throws {
    do {
      try await set(
        userID: user.sub, recordType: recordTypeVolume, session: session, token: user.accessToken)
    } catch {
      request.logger.warning("editSessions.save: write failed: \(error)")
      let table = I18n.table(for: request)
      throw Abort(
        formErrorStatus, reason: table["draft.err_save_failed"] ?? "Your draft could not be saved")
    }
  }

  private func write(userID: String, recordType: String, session: EditSession) async throws {
    request.logger.debug(
      "EditSessionAccess.set: enter",
      metadata: [
        "userID": "\(userID)",
        "recordType": "\(recordType)",
        "recordId": "\(session.recordId)",
      ])

    try await withSpan("edit-session-set") { _ in
      if let memory = request.application.memoryEditSessions {
        memory.withLockedValue {
          $0[key(userID: userID, recordType: recordType).rawValue] = session
        }
        return
      }
      guard request.application.editSessionRedisConfigured else {
        request.logger.warning(
          "EditSessionAccess.set: redis not configured",
          metadata: ["userID": "\(userID)", "recordType": "\(recordType)"])
        throw Abort(.serviceUnavailable, reason: "Edit sessions are not configured")
      }
      let data = try Self.encoder.encode(session)
      guard let json = String(data: data, encoding: .utf8) else {
        request.logger.error(
          "EditSessionAccess.set: failed to encode session",
          metadata: ["userID": "\(userID)", "recordType": "\(recordType)"])
        throw Abort(.internalServerError, reason: "Failed to encode edit session")
      }
      // Idle sessions expire with the draft (DRAFT_TTL_DAYS, 30 by default), and each write
      // restarts the clock.
      _ = try await request.redis(.editSession).setex(
        key(userID: userID, recordType: recordType), to: json,
        expirationInSeconds: request.backendConfig.draftTTLDays * 86400
      ).get()
      request.logger.debug(
        "EditSessionAccess.set: done",
        metadata: [
          "userID": "\(userID)",
          "recordType": "\(recordType)",
          "recordId": "\(session.recordId)",
        ])
    }
  }

  /// Deletes the caller's in-flight session for `recordType` - a missing session is not an
  /// error (discarding an already-expired/finalized session is a normal, successful outcome).
  func delete(userID: String, recordType: String) async {
    request.logger.debug(
      "EditSessionAccess.delete: enter",
      metadata: ["userID": "\(userID)", "recordType": "\(recordType)"]
    )

    await withSpan("delete-session") { _ in
      if let memory = request.application.memoryEditSessions {
        memory.withLockedValue {
          _ = $0.removeValue(forKey: key(userID: userID, recordType: recordType).rawValue)
        }
        return
      }
      guard request.application.editSessionRedisConfigured else {
        request.logger.debug(
          "EditSessionAccess.delete: redis not configured",
          metadata: ["userID": "\(userID)", "recordType": "\(recordType)"])
        return
      }
      _ = try? await request.redis(.editSession).delete(
        key(userID: userID, recordType: recordType)
      ).get()
      request.logger.debug(
        "EditSessionAccess.delete: done",
        metadata: ["userID": "\(userID)", "recordType": "\(recordType)"])
    }
  }
}

extension Request {
  var editSessions: EditSessionStore { EditSessionStore(request: self) }
}

extension Application {
  private struct MemoryEditSessionsKey: StorageKey {
    typealias Value = NIOLockedValueBox<[String: EditSession]>
  }

  /// An in-process stand-in for the edit-session Redis, used when present. Never set outside
  /// tests.
  var memoryEditSessions: NIOLockedValueBox<[String: EditSession]>? {
    get { storage[MemoryEditSessionsKey.self] }
    set { storage[MemoryEditSessionsKey.self] = newValue }
  }

  private struct EditSessionRedisConfiguredKey: StorageKey {
    typealias Value = Bool
  }

  /// Whether the `.editSession` Redis connection (`REDIS_DB=2` on catalog-api's own instance)
  /// is configured - a separate flag from `redisConfigured`/`sharedSessionRedisConfigured`,
  /// which track this app's own cache Redis and the shared auth session Redis respectively.
  var editSessionRedisConfigured: Bool {
    get { storage[EditSessionRedisConfiguredKey.self] ?? false }
    set { storage[EditSessionRedisConfiguredKey.self] = newValue }
  }
}
