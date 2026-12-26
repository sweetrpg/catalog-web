import Vapor

private struct EntryUsersTimeoutKey: StorageKey {
  typealias Value = Duration
}

extension Application {
  /// How long a review screen waits for one entry type's queue before listing no other users for
  /// those entries. A test raises it so a slow runner doesn't flip the result.
  var entryUsersTimeout: Duration {
    get { storage[EntryUsersTimeoutKey.self] ?? .seconds(3) }
    set { storage[EntryUsersTimeoutKey.self] = newValue }
  }
}

/// The other pending volumes using one entry.
struct EntryUsers: Sendable {
  var uses: [LeafPendingUse] = []
  /// Users past the ones listed.
  var more = 0

  /// "and 3 more", for the "+N" a reader would otherwise get without context.
  func moreText(_ table: [String: String]) -> String {
    filled(table["volume_review.used_by_more"] ?? "and {count} more", ["count": "\(more)"])
  }
}

/// For each entry, the pending volumes besides `volumeID` that use it, keyed by `entryFieldKey`.
/// Each entry type's queue is read once for all its entries. A lookup that fails or runs long
/// leaves those entries' lists empty and logs a warning: the reviewer can still decide, and the
/// page says nothing false.
func entryUsers(
  _ references: [PendingReference], excluding volumeID: String, req: Request, token: String
) async -> [String: EntryUsers] {
  let client = req.catalogAPI
  let basePath = req.basePath
  let logger = req.logger
  let limit = req.application.entryUsersTimeout
  let byType = Dictionary(grouping: references, by: \.type)
  return await withTaskGroup(of: [String: EntryUsers].self) { group in
    for (type, refs) in byType {
      group.addTask {
        let wanted = Set(refs.map(\.id))
        let items = await withTimeout(limit) {
          do {
            return try await client.fetchPendingItems(type: type, ids: wanted, token: token)
          } catch {
            logger.warning(
              "entry users: lookup failed", metadata: ["type": "\(type)", "error": "\(error)"])
            return [:]
          }
        }
        if items == nil {
          logger.warning("entry users: lookup timed out", metadata: ["type": "\(type)"])
        }
        var found: [String: EntryUsers] = [:]
        for ref in refs {
          guard let item = items?[ref.id] else { continue }
          let others = (item.usedBy ?? []).filter { $0.id != volumeID }
          found[entryFieldKey(ref)] = EntryUsers(
            uses: others.map {
              LeafPendingUse(
                title: $0.title, url: "\(basePath)/volumes/\($0.id)/versions/\($0.version ?? 1)")
            },
            // The total counts this volume, which uses the entry whether or not it is listed.
            more: max(0, (item.usedByTotal ?? 0) - 1 - others.count))
        }
        return found
      }
    }
    var result: [String: EntryUsers] = [:]
    for await part in group { result.merge(part) { $1 } }
    return result
  }
}
