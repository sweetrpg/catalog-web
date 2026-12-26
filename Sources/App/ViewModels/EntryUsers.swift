import Vapor

/// How long one entry's lookup may take; catalog-api answers a pending list in 0.7 to 1.8 s.
let entryUsersTimeout = Duration.seconds(8)

/// The other pending volumes using one entry.
struct EntryUsers: Sendable {
  var uses: [LeafPendingUse] = []
  var more = 0
}

/// For each entry, the pending volumes besides `volumeID` that use it, keyed by `entryFieldKey`.
/// Read from the entry type's queue item. A lookup that fails or runs long leaves that entry's
/// list empty: the reviewer can still decide, and the page says nothing false.
func entryUsers(
  _ references: [PendingReference], excluding volumeID: String, req: Request, token: String
) async -> [String: EntryUsers] {
  let client = req.catalogAPI
  let basePath = req.basePath
  return await withTaskGroup(of: (String, EntryUsers).self) { group in
    for ref in references {
      group.addTask {
        let key = entryFieldKey(ref)
        let item = await withTimeout(entryUsersTimeout) {
          try await client.fetchPendingItem(type: ref.type, id: ref.id, token: token)
        }
        guard let item = item ?? nil else { return (key, EntryUsers()) }
        let others = (item.usedBy ?? []).filter { $0.id != volumeID }
        let listed = item.usedBy?.count ?? 0
        return (
          key,
          EntryUsers(
            uses: others.map {
              LeafPendingUse(
                title: $0.title, url: "\(basePath)/volumes/\($0.id)/versions/\($0.version ?? 1)")
            },
            more: max(0, (item.usedByTotal ?? 0) - listed))
        )
      }
    }
    var result: [String: EntryUsers] = [:]
    for await (key, users) in group { result[key] = users }
    return result
  }
}
