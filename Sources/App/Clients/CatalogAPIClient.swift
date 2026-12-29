import CatalogAPIClient
import Foundation
import Tracing
import Vapor

/// Thin wrapper around the `catalog-api-client.swift` SDK: assembles this app's decorated
/// `VolumeViewModel`s from the SDK's raw JSON:API fetches, and adds this app's own Redis
/// response caching (see `CacheService`) - the SDK deliberately has none, since caching backend
/// and TTL policy are a per-app decision, not part of the SDK's contract. Named
/// `CatalogAPIClientService` (not `CatalogAPIClient`) to avoid shadowing the imported SDK
/// module of the same name within this file.
struct CatalogAPIClientService {
  let sdk: CatalogAPIClient
  let cache: CacheService
  /// One shared lookup of the review totals per reviewer across concurrent page views.
  private static let totalsFlight = SingleFlight<[String: Int]?>()
  let req: Request

  init(request: Request) {
    self.sdk = CatalogAPIClient(baseURL: request.backendConfig.catalogAPIURL)
    self.cache = request.cacheService
    self.req = request
  }

  /// Loops `page[start]`/`page[limit]` until a short page comes back, accumulating every
  /// record - the dedicated `fetchX()` SDK methods only ask for one page at catalog-api's own
  /// default size (50), so a browse page silently dropped anything past it once a collection
  /// grew past that (persons at 177, volumes at 165 both already do). 100 is catalog-api's own
  /// hard per-page cap (`mongodb.go`'s `QueryMaxSize`), the largest `page[limit]` a single
  /// request can actually get back.
  private func fetchAllPages<Attrs: Codable & Sendable>(
    path: String
  ) async throws -> [JSONAPIDocument<Attrs>.Resource] {
    var all: [JSONAPIDocument<Attrs>.Resource] = []
    var start = 0
    let limit = 100
    while true {
      let doc: JSONAPIDocument<Attrs> = try await sdk.fetch(
        path: "\(path)?page[limit]=\(limit)&page[start]=\(start)")
      all.append(contentsOf: doc.data)
      if doc.data.count < limit { break }
      start += limit
    }
    return all
  }

  /// One page of a browse list plus the server's total match count (`meta.total`), so a caller
  /// can build its pager without fetching the whole collection. `totalCount` falls back to the
  /// returned page length only for an older catalog-api that omits `meta` - a single short page
  /// then reads as the whole result, which is the pre-pushdown behavior anyway.
  struct Page<Attrs: Codable & Sendable>: Sendable {
    let resources: [JSONAPIDocument<Attrs>.Resource]
    let totalCount: Int
  }

  /// A browse list decorated into view models, plus its server-side total match count.
  struct BrowseResult<Item: Sendable>: Sendable {
    let items: [Item]
    let totalCount: Int
  }

  /// Builds the `filter[...]`/`sort`/`page[...]` query string for a browse request and fetches
  /// exactly that one page. `q` is catalog-api's reserved multi-field substring key
  /// (`filter[q]=`, ORed across the entity's search fields); `exactFilters` carries any
  /// single-field exact match (volumes' tag). `sortField` is the entity's browse sort column;
  /// `descending` prefixes it with `-` (catalog-data.go's `normalizeSort` reads that).
  ///
  /// Not response-cached: each call is now a bounded, indexed catalog-api query (the reason the
  /// old whole-collection `fetchX()` was cached - shielding catalog-api from a full scan per
  /// request - no longer applies), and a per-query cache would also go stale on a
  /// delete/restore that `invalidateListCache` can't enumerate. Add a short TTL here if
  /// catalog-api browse load ever needs it.
  private func fetchBrowsePage<Attrs: Codable & Sendable>(
    path: String, q: String?, exactFilters: [String: String] = [:],
    sortField: String?, descending: Bool, page: Int
  ) async throws -> Page<Attrs> {
    // Brackets must be encoded too: given a literal `[`, the SDK's `URL(string:)` re-encodes
    // the whole string, turning each `%` into `%25`.
    var filterParts: [String] = []
    if let q, !q.isEmpty { filterParts.append("filter%5Bq%5D=\(encodeQueryValue(q))") }
    for (field, value) in exactFilters.sorted(by: { $0.key < $1.key }) where !value.isEmpty {
      filterParts.append("filter%5B\(field)%5D=\(encodeQueryValue(value))")
    }
    if let sortField, !sortField.isEmpty {
      filterParts.append("sort=\(descending ? "-" : "")\(sortField)")
    }

    func fetch(pageNumber: Int) async throws -> Page<Attrs> {
      let query =
        (filterParts + [
          "page%5Bstart%5D=\(pageStartOffset(pageNumber))", "page%5Blimit%5D=\(browsePageSize)",
        ]).joined(separator: "&")
      let doc: JSONAPIDocument<Attrs> = try await sdk.fetch(path: "\(path)?\(query)")
      return Page(resources: doc.data, totalCount: doc.meta?.total ?? doc.data.count)
    }

    let result = try await fetch(pageNumber: page)
    // A stale bookmarked `?page=99` after the list shrank lands past the end - clamp to the
    // real last page rather than showing an empty grid. Only when the page came back empty but
    // there are matches, so the common in-range case stays one request.
    let lastPage = max(1, Int((Double(result.totalCount) / Double(browsePageSize)).rounded(.up)))
    if result.resources.isEmpty && page > lastPage && result.totalCount > 0 {
      return try await fetch(pageNumber: lastPage)
    }
    return result
  }

  /// Every volume, decorated and title-sorted - the full list the edit-page pickers and the
  /// per-entity "associated volumes" maps filter client-side. Browse pages do not use this;
  /// they call `browseVolumes` so the filter/sort/page runs in catalog-api.
  func fetchVolumes() async throws -> [VolumeViewModel] {
    try await withSpan("sdk-fetch-volumes") { _ in
      async let volumesResources = getCached("catalog:volumes") {
        try await self.fetchAllPages(path: "/volumes")
          as [JSONAPIDocument<VolumeAttributes>.Resource]
      }
      async let publishers = fetchNameMap(path: "/publishers")
      async let studios = fetchNameMap(path: "/studios")
      async let licenses = fetchNameMap(path: "/licenses")

      let (resources, publisherNames, studioNames, licenseNames) =
        try await (volumesResources, publishers, studios, licenses)

      return resources.map { resource in
        decorateVolume(
          id: resource.id,
          attributes: resource.attributes,
          relationships: resource.relationships,
          publisherNames: publisherNames,
          studioNames: studioNames,
          licenseNames: licenseNames)
      }.sorted { $0.title < $1.title }
    }
  }

  /// One page of the volumes browse list. `q` is a title/description/tag substring search,
  /// `tag` an exact tag match - both applied by catalog-api (`filter[q]=` / `filter[tags.name]=`),
  /// not here. Sort stays catalog-api's default (title asc); the volumes browse page has no
  /// sort control. Relationship name maps are still fetched whole (id -> name lookups, not a
  /// browse list) so a page's publisher/studio/license names resolve.
  func browseVolumes(q: String?, tag: String?, page: Int) async throws -> BrowseResult<
    VolumeViewModel
  > {
    try await withSpan("sdk-browse-volumes") { _ in
      async let pageFetch: Page<VolumeAttributes> = fetchBrowsePage(
        path: "/volumes", q: q,
        exactFilters: ["tags.name": tag ?? ""], sortField: nil, descending: false, page: page)
      async let publishers = fetchNameMap(path: "/publishers")
      async let studios = fetchNameMap(path: "/studios")
      async let licenses = fetchNameMap(path: "/licenses")

      let (result, publisherNames, studioNames, licenseNames) =
        try await (pageFetch, publishers, studios, licenses)

      let items = result.resources.map { resource in
        decorateVolume(
          id: resource.id,
          attributes: resource.attributes,
          relationships: resource.relationships,
          publisherNames: publisherNames,
          studioNames: studioNames,
          licenseNames: licenseNames)
      }
      return BrowseResult(items: items, totalCount: result.totalCount)
    }
  }

  /// One page of the publishers browse list, filtered (`q` -> name substring), sorted, and
  /// paged by catalog-api. Replaces `fetchPublishers()` + client-side filter/sort/slice for
  /// the browse handler only.
  func browsePublishers(q: String?, descending: Bool, page: Int) async throws -> BrowseResult<
    PublisherViewModel
  > {
    try await withSpan("sdk-browse-publishers") { _ in
      let result: Page<PublisherAttributes> = try await fetchBrowsePage(
        path: "/publishers", q: q,
        sortField: "name", descending: descending, page: page)
      return BrowseResult(
        items: result.resources.map { PublisherViewModel(id: $0.id, attributes: $0.attributes) },
        totalCount: result.totalCount)
    }
  }

  /// One page of the studios browse list - see `browsePublishers`.
  func browseStudios(q: String?, descending: Bool, page: Int) async throws -> BrowseResult<
    StudioViewModel
  > {
    try await withSpan("sdk-browse-studios") { _ in
      let result: Page<StudioAttributes> = try await fetchBrowsePage(
        path: "/studios", q: q,
        sortField: "name", descending: descending, page: page)
      return BrowseResult(
        items: result.resources.map { StudioViewModel(id: $0.id, attributes: $0.attributes) },
        totalCount: result.totalCount)
    }
  }

  /// One page of the persons browse list - see `browsePublishers`.
  func browsePersons(q: String?, descending: Bool, page: Int) async throws -> BrowseResult<
    PersonViewModel
  > {
    try await withSpan("sdk-browse-persons") { _ in
      let result: Page<PersonAttributes> = try await fetchBrowsePage(
        path: "/persons", q: q,
        sortField: "name", descending: descending, page: page)
      return BrowseResult(
        items: result.resources.map { PersonViewModel(id: $0.id, attributes: $0.attributes) },
        totalCount: result.totalCount)
    }
  }

  /// One page of the licenses browse list - see `browsePublishers`. Search/sort field is
  /// `title`, not `name`.
  func browseLicenses(q: String?, descending: Bool, page: Int) async throws -> BrowseResult<
    LicenseViewModel
  > {
    try await withSpan("sdk-browse-licenses") { _ in
      let result: Page<LicenseAttributes> = try await fetchBrowsePage(
        path: "/licenses", q: q,
        sortField: "title", descending: descending, page: page)
      return BrowseResult(
        items: result.resources.map { LicenseViewModel(id: $0.id, attributes: $0.attributes) },
        totalCount: result.totalCount)
    }
  }

  /// Distinct volume tags for the landing page's tag cloud - most frequent first, capped at
  /// `limit` by catalog-api's aggregation, and cached 60s like every other catalog fetch. The
  /// limit travels to the query, not applied client-side, so the ordering cap stays a single
  /// `$sortByCount`/`$limit` in MongoDB instead of this app re-walking the collection.
  func fetchVolumeTags(limit: Int) async throws -> [String] {
    try await withSpan("sdk-fetch-volume-tags") { _ in
      try await getCached("catalog:volume-tags") { try await sdk.fetchVolumeTags(limit: limit) }
    }
  }

  /// Decorates a raw volume resource with resolved entity names/ids - shared between
  /// `fetchVolumes()`'s browse-wide fetch and `fetchVolume(id:)`'s single-record fetch.
  /// Takes the resource's parts rather than the resource itself because the list and
  /// single-document wrappers declare distinct (structurally identical) nested `Resource`
  /// types.
  private func decorateVolume(
    id: String,
    attributes: VolumeAttributes,
    relationships: [String: JSONAPIRelationship]?,
    publisherNames: [String: String],
    studioNames: [String: String],
    licenseNames: [String: String]
  ) -> VolumeViewModel {
    let rel = relationships ?? [:]
    func ids(_ key: String) -> [String] {
      rel[key]?.data?.ids ?? []
    }
    func names(_ key: String, from map: [String: String]) -> [String] {
      ids(key).compactMap { map[$0] }
    }
    func refs(_ key: String, from map: [String: String]) -> [EntityRef] {
      (rel[key]?.data?.ids ?? []).compactMap { id in
        map[id].map { EntityRef(id: id, name: $0) }
      }
    }
    // System names come from the volume's denormalized `systemTitles` (catalog-api captures
    // them at write time from game-systems-api), not a per-render `/systems` fetch. A missing
    // or empty stored title renders the system ID.
    let systemTitles = attributes.systemTitles ?? [:]
    func systemName(_ id: String) -> String {
      let t = systemTitles[id] ?? ""
      return t.isEmpty ? id : t
    }
    return VolumeViewModel(
      id: id,
      title: attributes.title ?? "Untitled",
      description: attributes.description ?? "",
      notes: attributes.notes ?? "",
      tags: (attributes.tags ?? []).map(\.displayName).filter { !$0.isEmpty },
      systemNames: ids("system").map(systemName),
      systemIds: ids("system"),
      publisherNames: names("publisher", from: publisherNames),
      publisherIds: ids("publisher"),
      studioNames: names("studio", from: studioNames),
      studioIds: ids("studio"),
      licenseNames: names("license", from: licenseNames),
      licenseIds: ids("license"),
      properties: (attributes.properties ?? []).map { ($0.name, $0.value, $0.kind) },
      format: attributes.format ?? "",
      sampleAssetIds: attributes.sampleAssetIds ?? [],
      systemRefs: ids("system").map { EntityRef(id: $0, name: systemName($0)) },
      publisherRefs: refs("publisher", from: publisherNames),
      studioRefs: refs("studio", from: studioNames),
      licenseRefs: refs("license", from: licenseNames)
    )
  }

  /// Fetches one volume's live record directly by id - one round trip, not a full-collection
  /// walk (`Get*ByID` stays unfiltered per design.md, so this reaches soft-deleted volumes
  /// too; callers gate deleted state separately via `fetchIsDeleted`). Same raw-`req.client`
  /// rationale as `fetchNamedById`: the SDK has no single-volume-by-id method today.
  func fetchVolume(id: String) async throws -> VolumeViewModel? {
    try await withSpan("sdk-fetch-volume") { _ -> VolumeViewModel? in
      let uri = URI(string: req.backendConfig.catalogAPIURL + "/volumes/\(id)")
      req.logger.debug(
        "fetchVolume: enter", metadata: ["volumeID": "\(id)", "path": "\(uri.path)"])
      let response = try await req.client.get(uri)
      guard response.status == .ok else {
        req.logger.warning(
          "fetchVolume: non-ok response",
          metadata: ["volumeID": "\(id)", "status": "\(response.status.code)"])
        return nil
      }
      let doc = try response.content.decode(JSONAPISingleDocument<VolumeAttributes>.self)
      var isDeleted = false
      do {
        isDeleted = try response.content.decode(
          JSONAPISingleDocument<DeletionAttributes>.self
        ).data.attributes.isDeleted
      } catch {
        req.logger.warning(
          "fetchVolume: couldn't read deleted_at",
          metadata: ["volumeID": "\(id)", "error": "\(error)"])
      }
      req.logger.debug("fetchVolume: done", metadata: ["volumeID": "\(id)"])
      async let publisherNames = (try? await fetchNameMap(path: "/publishers")) ?? [:]
      async let studioNames = (try? await fetchNameMap(path: "/studios")) ?? [:]
      async let licenseNames = (try? await fetchNameMap(path: "/licenses")) ?? [:]
      var volume = decorateVolume(
        id: doc.data.id,
        attributes: doc.data.attributes,
        relationships: doc.data.relationships,
        publisherNames: await publisherNames,
        studioNames: await studioNames,
        licenseNames: await licenseNames)
      volume.isDeleted = isDeleted
      return volume
    }
  }

  /// Every publisher, sorted by name - the full candidate list the edit page's publisher picker
  /// filters client-side (see design.md's decision: no search endpoint, just filtering the
  /// existing full-collection fetch).
  func fetchPublisherOptions() async throws -> [(id: String, name: String)] {
    try await withSpan("sdk-fetch-publisher-options") { _ in
      let resources = try await getCached("catalog:/publishers") {
        try await self.fetchAllPages(path: "/publishers")
          as [JSONAPIDocument<NamedAttributes>.Resource]
      }

      return resources.map { ($0.id, $0.attributes.displayName) }.sorted { $0.1 < $1.1 }
    }
  }

  /// Every license, sorted by title - same rationale as `fetchPublisherOptions`. Backs the
  /// new-volume page's license picker.
  func fetchLicenseOptions() async throws -> [(id: String, name: String)] {
    try await withSpan("sdk-fetch-license-options") { _ in
      let resources = try await getCached("catalog:/licenses") {
        try await self.fetchAllPages(path: "/licenses")
          as [JSONAPIDocument<LicenseAttributes>.Resource]
      }
      return resources.map { ($0.id, $0.attributes.title ?? "Untitled") }.sorted { $0.1 < $1.1 }
    }
  }

  /// Every studio, sorted by name - same rationale as `fetchPublisherOptions`.
  func fetchStudioOptions() async throws -> [(id: String, name: String)] {
    try await withSpan("sdk-fetch-studio-options") { _ in
      let resources = try await getCached("catalog:/studios") {
        try await self.fetchAllPages(path: "/studios")
          as [JSONAPIDocument<NamedAttributes>.Resource]
      }
      return resources.map { ($0.id, $0.attributes.displayName) }.sorted { $0.1 < $1.1 }
    }
  }

  /// Every game system, sorted by name - same rationale as `fetchPublisherOptions`. Backs the
  /// volume edit page's system picker (previously missing entirely - unlike publisher/studio,
  /// the volume edit form never wired one up despite catalog-api's Volume record already
  /// carrying a `Systems` relation).
  func fetchSystemOptions() async -> [(id: String, name: String)] {
    await withSpan("sdk-fetch-system-options") { _ in
      let fetch: () async throws -> [(id: String, name: String)] = {
        let resources = try await getCached("catalog:/systems") {
          try await self.fetchAllPages(path: "/systems")
            as [JSONAPIDocument<NamedAttributes>.Resource]
        }
        return resources.map { ($0.id, $0.attributes.displayName) }.sorted { $0.1 < $1.1 }
      }
      return (try? await fetch()) ?? []
    }
  }

  /// One volume's credits, fetched from catalog-api's volume-scoped
  /// `GET /volumes/:id/contributions` (sweetrpg/catalog-api#300) rather than pulling the whole
  /// `/contributions` collection and filtering here. Person display names still come from the
  /// shared `/persons` name map - the scoped response carries person as a relationship id only.
  func fetchCredits(volumeID: String) async throws -> [(
    personId: String, role: String, person: String
  )] {
    try await withSpan("sdk-fetch-credits") { _ in
      async let contributionsResources = getCached("catalog:contributions:\(volumeID)") {
        let doc: JSONAPIDocument<ContributionAttributes> = try await self.sdk.fetch(
          path: "/volumes/\(volumeID)/contributions")
        return doc.data
      }
      async let personNames = fetchPersonNameMap()

      let (resources, persons) = try await (contributionsResources, personNames)
      return resources.compactMap { resource -> (personId: String, role: String, person: String)? in
        guard let personID = resource.relationships?["person"]?.data?.ids.first else { return nil }
        let role = resource.attributes.role ?? "Contributor"
        return (personId: personID, role: role, person: persons[personID] ?? "Unknown")
      }
    }
  }

  /// Volume ID -> role for every contribution this person is credited on - `fetchPersonVolumes`
  /// already gives the volume list (id/title/cover) but catalog-api's own handler drops role
  /// when deduping contributions into that response, so the person detail page's "Contributed
  /// to" section needs this separate lookup to show what each credit was for.
  func fetchPersonContributionRoles(personID: String) async throws -> [String: String] {
    try await withSpan("sdk-fetch-person-contribution-roles") { _ in
      let resources = try await getCached("catalog:contributions") {
        try await self.fetchAllPages(path: "/contributions")
          as [JSONAPIDocument<ContributionAttributes>.Resource]
      }
      var roles: [String: String] = [:]
      for resource in resources {
        guard let pID = resource.relationships?["person"]?.data?.ids.first, pID == personID,
          let volID = resource.relationships?["volume"]?.data?.ids.first
        else { continue }
        roles[volID] = resource.attributes.role ?? "Contributor"
      }
      return roles
    }
  }

  /// Person ID -> distinct credited volume count - groups the same cached
  /// `catalog:contributions` payload `fetchCredits`/`fetchPersonContributionRoles` already use,
  /// so the persons browse page can badge every card without extra API calls. Records missing a
  /// person or volume relationship are skipped, mirroring the guards above.
  func fetchContributionCountsByPerson() async throws -> [String: Int] {
    try await withSpan("sdk-fetch-contribution-counts-by-person") { _ in
      let resources = try await getCached("catalog:contributions") {
        try await self.fetchAllPages(path: "/contributions")
          as [JSONAPIDocument<ContributionAttributes>.Resource]
      }
      var volumesByPerson: [String: Set<String>] = [:]
      for resource in resources {
        guard let personID = resource.relationships?["person"]?.data?.ids.first,
          let volID = resource.relationships?["volume"]?.data?.ids.first
        else { continue }
        volumesByPerson[personID, default: []].insert(volID)
      }
      return volumesByPerson.mapValues(\.count)
    }
  }

  /// One volume's reviews, from catalog-api's volume-scoped `GET /volumes/:id/reviews`
  /// (sweetrpg/catalog-api#300) rather than fetching every review and filtering here.
  func fetchReviews(volumeID: String) async throws -> [(author: String, rating: Int, text: String)]
  {
    try await withSpan("sdk-fetch-reviews") { _ in
      let doc: JSONAPIDocument<ReviewAttributes> = try await getCached(
        "catalog:reviews:\(volumeID)"
      ) {
        try await self.sdk.fetch(path: "/volumes/\(volumeID)/reviews")
      }
      return doc.data.map { resource in
        (
          author: resource.attributes.displayAuthor,
          rating: Int(resource.attributes.displayRating.rounded()),
          text: resource.attributes.displayText
        )
      }
    }
  }

  /// Edits a volume, or proposes an edit for review - catalog-api decides which based on the
  /// bearer token's verified roles. This app does no role logic of its own for the write
  /// itself, only for which UI to show (see `CatalogController.editForm`/`submitEdit`).
  func patchVolume(
    id: String, token: String, title: String?, description: String?, notes: String?
  ) async throws -> VolumePatchResult {
    try await withSpan("sdk-patch-volume") { _ in
      req.logger.debug("patchVolume: enter", metadata: ["volumeID": "\(id)"])
      let result = try await sdk.patchVolume(
        id: id, token: token, title: title, description: description, notes: notes)
      req.logger.debug("patchVolume: done", metadata: ["volumeID": "\(id)"])
      return result
    }
  }

  /// Finalizes the caller's in-flight durable edit session for a volume - see
  /// `CatalogController.submitEdit`.
  func finalizeSession(id: String, token: String) async throws -> VolumePatchResult {
    try await withSpan("sdk-finalize-session") { _ in
      req.logger.debug("finalizeSession: enter", metadata: ["volumeID": "\(id)"])
      let result = try await sdk.finalizeSession(id: id, token: token)
      req.logger.debug("finalizeSession: done", metadata: ["volumeID": "\(id)"])
      return result
    }
  }

  /// Accepts a submitted volume version in full (`fields: nil`) or in part. Editor/admin only,
  /// enforced by catalog-api.
  func acceptVolumeVersion(
    volumeID: String, version: Int, token: String, fields: [String]?
  ) async throws -> ReviewVersionResult {
    try await withSpan("sdk-accept-volume-version") { _ in
      req.logger.debug(
        "acceptVolumeVersion: enter",
        metadata: [
          "volumeID": "\(volumeID)",
          "version": "\(version)",
          "fieldCount": "\(fields?.count ?? -1)",
        ])
      let result = try await sdk.acceptVolumeVersion(
        id: volumeID, version: version, token: token, fields: fields)
      req.logger.debug(
        "acceptVolumeVersion: done", metadata: ["volumeID": "\(volumeID)", "version": "\(version)"])
      return result
    }
  }

  /// Rejects a submitted volume version in full, with an optional review note. Editor/admin
  /// only, enforced by catalog-api.
  func rejectVolumeVersion(
    volumeID: String, version: Int, token: String, note: String?
  ) async throws -> ReviewVersionResult {
    try await withSpan("sdk-reject-volume-version") { _ in
      req.logger.debug(
        "rejectVolumeVersion: enter",
        metadata: ["volumeID": "\(volumeID)", "version": "\(version)", "hasNote": "\(note != nil)"])
      let result = try await sdk.rejectVolumeVersion(
        id: volumeID, version: version, token: token, note: note)
      req.logger.debug(
        "rejectVolumeVersion: done", metadata: ["volumeID": "\(volumeID)", "version": "\(version)"])
      return result
    }
  }

  /// Lists a volume's version history, newest first.
  func fetchVolumeVersions(volumeID: String, token: String) async throws
    -> [VolumeVersionAttributes]
  {
    try await withSpan("sdk-fetch-volume-versions") { _ in
      try await sdk.fetchVolumeVersions(id: volumeID, token: token)
    }
  }

  /// Fetches one version's full field snapshot, regardless of whether it's current.
  func fetchVolumeVersion(volumeID: String, version: Int, token: String) async throws
    -> VolumeVersionAttributes
  {
    try await withSpan("sdk-fetch-volume-version") { _ in
      try await sdk.fetchVolumeVersion(id: volumeID, version: version, token: token)
    }
  }

  /// Rolls a volume back (or forward) to an arbitrary existing version - admin only, enforced by
  /// catalog-api.
  func setCurrentVolumeVersion(volumeID: String, version: Int, token: String) async throws
    -> VolumeVersionAttributes
  {
    try await withSpan("sdk-set-current-volume-version") { _ in
      req.logger.debug(
        "setCurrentVolumeVersion: enter",
        metadata: ["volumeID": "\(volumeID)", "version": "\(version)"])
      let result = try await sdk.setCurrentVolumeVersion(
        id: volumeID, version: version, token: token)
      req.logger.debug(
        "setCurrentVolumeVersion: done",
        metadata: ["volumeID": "\(volumeID)", "version": "\(version)"])
      return result
    }
  }

  /// Every person, sorted by name - the contributor dialog's person picker candidate list
  /// (task 8.1), same client-side-filtering rationale as `fetchPublisherOptions`.
  func fetchPersonOptions() async throws -> [(id: String, name: String)] {
    try await withSpan("sdk-fetch-persons") { _ in
      let resources = try await getCached("catalog:persons") {
        try await self.fetchAllPages(path: "/persons")
          as [JSONAPIDocument<PersonAttributes>.Resource]
      }
      return resources.map { ($0.id, $0.attributes.displayName) }.sorted { $0.1 < $1.1 }
    }
  }

  /// Lists a shared vocabulary's values (contribution-type/property-name/format).
  func fetchVocabulary(type: String, token: String) async throws -> [String] {
    try await withSpan("sdk-fetch-vocabulary") { _ in
      try await sdk.fetchVocabulary(type: type, token: token).values
    }
  }

  /// Adds a new value to a shared vocabulary - editor/admin only, enforced by catalog-api.
  /// Returns the vocabulary's full value list after the add.
  func addVocabularyValue(type: String, value: String, token: String) async throws -> [String] {
    try await withSpan("sdk-add-vocabulary-value") { _ in
      try await sdk.addVocabularyValue(type: type, value: value, token: token).values
    }
  }

  func fetchPublisher(id: String) async throws -> PublisherViewModel? {
    try await withSpan("sdk-fetch-publisher") { _ in
      let doc = try await sdk.fetchPublisher(id: id)
      return PublisherViewModel(id: doc.data.id, attributes: doc.data.attributes)
    }
  }

  func fetchPublisherVolumes(id: String) async throws -> [VolumeSummary] {
    try await withSpan("sdk-fetch-publisher-volumes") { _ in
      let doc = try await sdk.fetchPublisherVolumes(id: id)
      return doc.data.map { VolumeSummary(id: $0.id, title: $0.attributes.title ?? "Untitled") }
    }
  }

  func fetchStudio(id: String) async throws -> StudioViewModel? {
    try await withSpan("sdk-fetch-studio") { _ in
      let doc = try await sdk.fetchStudio(id: id)
      return StudioViewModel(id: doc.data.id, attributes: doc.data.attributes)
    }
  }

  func fetchStudioVolumes(id: String) async throws -> [VolumeSummary] {
    try await withSpan("sdk-fetch-studio-volumes") { _ in
      let doc = try await sdk.fetchStudioVolumes(id: id)
      return doc.data.map { VolumeSummary(id: $0.id, title: $0.attributes.title ?? "Untitled") }
    }
  }

  func fetchPerson(id: String) async throws -> PersonViewModel? {
    try await withSpan("sdk-fetch-person") { _ in
      let doc = try await sdk.fetchPerson(id: id)
      return PersonViewModel(id: doc.data.id, attributes: doc.data.attributes)
    }
  }

  func fetchPersonVolumes(id: String) async throws -> [VolumeSummary] {
    try await withSpan("sdk-fetch-person-volumes") { _ in
      let doc = try await sdk.fetchPersonVolumes(id: id)
      return doc.data.map { VolumeSummary(id: $0.id, title: $0.attributes.title ?? "Untitled") }
    }
  }

  func fetchLicense(id: String) async throws -> LicenseViewModel? {
    try await withSpan("sdk-fetch-license") { _ in
      let doc = try await sdk.fetchLicense(id: id)
      return LicenseViewModel(id: doc.data.id, attributes: doc.data.attributes)
    }
  }

  func fetchLicenseVolumes(id: String) async throws -> [VolumeSummary] {
    try await withSpan("sdk-fetch-license-volumes") { _ in
      let doc = try await sdk.fetchLicenseVolumes(id: id)
      return doc.data.map { VolumeSummary(id: $0.id, title: $0.attributes.title ?? "Untitled") }
    }
  }

  /// Outcome of a generic entity PATCH - the applied document's contents aren't used by any
  /// caller (the controller just redirects), so this discards them rather than threading a
  /// per-type `Attributes` generic parameter up through the controller layer.
  enum PatchOutcome {
    case applied
    case proposed(SubmittedVersionResponse)
  }

  /// Edits a publisher/studio/person/license, or proposes an edit for review - the generic
  /// counterpart of `patchVolume`. `path` is the resource's collection path (e.g.
  /// `/publishers`). Decodes the applied-case response as `NamedAttributes` regardless of the
  /// real entity type purely to satisfy the SDK call's generic parameter - its fields
  /// (`name`/`title`, both optional) decode successfully against any of the four types' actual
  /// response shapes without needing to match them, since the decoded value itself is unused.
  func patchEntity(path: String, id: String, token: String, fields: [String: String])
    async throws -> PatchOutcome
  {
    let result: EntityPatchResult<NamedAttributes> = try await sdk.patchEntity(
      path: path, id: id, token: token, fields: fields)
    switch result {
    case .applied: return .applied
    case .proposed(let submission): return .proposed(submission)
    }
  }

  /// Lists a publisher/studio/person/license's version history, newest first - the generic
  /// counterpart of `fetchVolumeVersions(volumeID:token:)`.
  func fetchEntityVersions<T: EntityVersionAttributes>(path: String, id: String, token: String)
    async throws -> [T]
  {
    try await withSpan("sdk-fetch-entity-versions") { _ in
      try await sdk.fetchEntityVersions(path: path, id: id, token: token)
    }
  }

  /// Accepts a publisher/studio/person/license submitted version, in full or in part - the
  /// generic counterpart of `acceptVolumeVersion`. Editor/admin only, enforced by catalog-api.
  func acceptEntityVersion(
    path: String, id: String, version: Int, token: String, fields: [String]?
  ) async throws -> ReviewVersionResult {
    try await withSpan("sdk-accept-entity-version") { _ in
      try await sdk.acceptEntityVersion(
        path: path, id: id, version: version, token: token, fields: fields)
    }
  }

  /// Rejects a publisher/studio/person/license submitted version - the generic counterpart of
  /// `rejectVolumeVersion`. Editor/admin only, enforced by catalog-api.
  func rejectEntityVersion(
    path: String, id: String, version: Int, token: String, note: String?
  ) async throws -> ReviewVersionResult {
    try await withSpan("sdk-reject-entity-version") { _ in
      try await sdk.rejectEntityVersion(
        path: path, id: id, version: version, token: token, note: note)
    }
  }

  /// Creates a publisher/studio/person/license - the generic counterpart of `patchEntity`, for
  /// catalog-api's `POST /:type` route (sweetrpg/catalog-api#220). Implemented as a raw
  /// `req.client` call rather than through `sdk` - the `catalog-api-client.swift` SDK (pinned
  /// pre-1.0) doesn't have a create method yet, and adding one there plus a version bump wasn't
  /// worth it for the one page (this create form) that needs it; revisit if a second consumer of
  /// entity creation shows up. `path` is the resource's collection path (e.g. `/publishers`).
  /// Returns the new record's id.
  func createEntity(
    path: String, token: String, fields: [String: String], acceptPending: Bool = false
  ) async throws -> String {
    try await withSpan("create-entity") { _ in
      let uri = URI(string: req.backendConfig.catalogAPIURL + path)
      let response = try await req.client.post(uri) { clientReq in
        clientReq.headers.bearerAuthorization = BearerAuthorization(token: token)
        try clientReq.content.encode(fields, as: .json)
      }
      switch response.status {
      case .created:
        return try response.content.decode(JSONAPISingleDocument<NamedAttributes>.self).data.id
      case .accepted where acceptPending:
        // A submitter's create waits for review; the body is a plain `{id, version, state}`.
        return try response.content.decode(AcceptedCreate.self).id
      default:
        throw Abort(response.status, reason: "catalog-api create failed")
      }
    }
  }

  private struct AcceptedCreate: Decodable { let id: String }

  /// Creates a volume (`POST /volumes`) with the caller's token and returns catalog-api's
  /// outcome. The response is read, not decoded, since a `201` is JSON:API and a `202` is not.
  /// A transport error propagates: the request may have been accepted, and the caller treats
  /// that as an unknown outcome. Same raw-`req.client` rationale as `createEntity` above.
  func createVolume(body: CreateVolumeBody, token: String) async throws -> CreateOutcome {
    try await withSpan("create-volume") { _ in
      let uri = URI(string: req.backendConfig.catalogAPIURL + "/volumes")
      let response = try await req.client.post(uri) { clientReq in
        clientReq.headers.bearerAuthorization = BearerAuthorization(token: token)
        try clientReq.content.encode(body, as: .json)
      }
      var buffer = response.body ?? ByteBuffer()
      let data = buffer.readData(length: buffer.readableBytes) ?? Data()
      return CreateOutcome.classify(status: response.status, headers: response.headers, body: data)
    }
  }

  /// One page of the review queue for `type` (`GET /review-queue/pending`). Editor and admin see
  /// every pending record. `type` must be one of `reviewQueueTypes`.
  func fetchPendingQueue(
    type: String, start: Int, limit: Int, token: String, ownOnly: Bool = false
  ) async throws -> PendingQueuePage {
    try await withSpan("fetch-pending-queue") { _ in
      guard reviewQueueTypes.contains(type) else { throw Abort(.badRequest) }
      let uri = URI(
        string: pendingQueueURL(
          base: req.backendConfig.catalogAPIURL, type: type, start: start, limit: limit,
          ownOnly: ownOnly))
      let response = try await req.client.get(uri) { clientReq in
        clientReq.headers.bearerAuthorization = BearerAuthorization(token: token)
      }
      guard response.status == .ok else {
        throw Abort(response.status, reason: "catalog-api pending queue failed")
      }
      return try response.content.decode(PendingQueuePage.self)
    }
  }

  /// The review totals for the header badge, without waiting: the cached answer if there is one,
  /// else the last known answer (or `nil` if there never was one, or it is over ten minutes old) now,
  /// and a refresh started in the background for the next page view. catalog-api
  /// takes 0.7 to 1.8 s per pending list, longer than a page may wait, so waiting here meant the
  /// badge never appeared.
  ///
  /// `spawn` starts the refresh; a test passes one that records the call, since a real refresh
  /// reads the app's HTTP client after the request, and a test's app may be shut down by then.
  func cachedReviewQueueTotals(
    reviewer: String, token: String,
    spawn: (@escaping @Sendable () async -> Void) -> Void = { work in Task { await work() } }
  ) async -> [String: Int]? {
    if let cached: [String: Int] = await cache.get(Self.totalsKey) { return cached }
    // Past the fresh window, the last known counts beat no badge: a page that is not the queue
    // never waits, so without this the badge showed only inside 60 s of a queue visit.
    let lastKnown: [String: Int]? = await cache.get(Self.lastKnownTotalsKey)
    spawn {
      _ = await fetchReviewQueueTotals(reviewer: reviewer, token: token, limit: .seconds(10))
    }
    return lastKnown
  }

  /// Drops the cached review totals after a review action changes them, so the next page view
  /// refreshes the badge instead of showing a count that is now wrong.
  /// `reviewer`'s failed-lookup marker goes too, so a lookup that failed just before the action
  /// does not keep the badge hidden afterward.
  func forgetReviewQueueTotals(reviewer: String) async {
    await cache.delete([Self.totalsKey, Self.lastKnownTotalsKey, Self.failedKey(reviewer)])
  }

  private static func failedKey(_ reviewer: String) -> String {
    "catalog:review-queue-totals-failed:\(reviewer)"
  }

  private static let totalsKey = "catalog:review-queue-totals"
  /// How long the last known counts may stand in for a lapsed fresh copy: past this, an outage is
  /// long enough that no badge is better than an old number.
  private static let lastKnownTotalsTTL = 600
  private static let lastKnownTotalsKey = "catalog:review-queue-totals-last-known"

  /// How many records await review, per type: each type's `total` from a one-row page. The answer
  /// is cached for 60s, a slow or failed lookup gives up after `limit` and returns `nil`, and that
  /// failure is cached for 30s for this `reviewer` only, so one reviewer's rejected token doesn't
  /// hide the badge for others. Concurrent lookups by one reviewer share one request. Page chrome
  /// uses `cachedReviewQueueTotals`, which never waits.
  func fetchReviewQueueTotals(reviewer: String, token: String, limit: Duration = .seconds(1)) async
    -> [String: Int]?
  {
    let totalsKey = Self.totalsKey
    let failedKey = Self.failedKey(reviewer)
    if let cached: [String: Int] = await cache.get(totalsKey) { return cached }
    if let _: Bool = await cache.get(failedKey) { return nil }

    let totals = await Self.totalsFlight.run(key: reviewer) {
      await withTimeout(limit) { try await self.fetchReviewQueueTotalsUncached(token: token) }
    }
    if let totals {
      await cache.set(totalsKey, value: totals, ttlSeconds: 60)
      await cache.set(Self.lastKnownTotalsKey, value: totals, ttlSeconds: Self.lastKnownTotalsTTL)
    } else {
      req.logger.warning("review-queue: totals unavailable within \(limit); badge hidden for 30s")
      await cache.set(failedKey, value: true, ttlSeconds: 30)
    }
    return totals
  }

  /// The combined plans waiting to be finished: none from a catalog-api without the list, and
  /// unknown (nil) when the read fails, so the tab shows no count rather than a low one.
  private func unfinishedCombinedTotal(token: String) async -> Int? {
    do {
      return try await fetchUnfinishedCombined(start: 0, limit: 1, token: token).total
    } catch let failure as Abort where failure.status == .notFound {
      return 0
    } catch {
      return nil
    }
  }

  private func fetchReviewQueueTotalsUncached(token: String) async throws -> [String: Int] {
    // The unfinished count rides along for the tab row; it is not a pending record, so a failure
    // here leaves it out instead of failing the totals.
    async let volumePlans = try? await fetchUnfinishedPlans(start: 0, limit: 1, token: token).total
    async let combinedPlans = unfinishedCombinedTotal(token: token)
    // One call counts new and edited records; a catalog-api without it is counted type by type
    // (new records only, since only the newer one reports edits). A failure is held until the
    // unfinished lookups above have finished: throwing first would cancel them mid-request, and a
    // cancelled request can hold up the next call on the shared client.
    var counted: [String: Int]?
    var failure: Error?
    do {
      counted = try await fetchPendingCountTotals(token: token)
      if counted == nil { counted = try await pendingTotalsByType(token: token) }
    } catch {
      failure = error
    }
    let combinedTotal = await combinedPlans
    let volumeTotal = await volumePlans
    if let failure { throw failure }
    var totals = counted ?? [:]
    totals[unfinishedTabType] = volumeTotal.flatMap { volumes in combinedTotal.map { volumes + $0 }
    }
    return totals
  }

  func pendingTotalsByType(token: String) async throws -> [String: Int] {
    async let volume = fetchPendingQueue(type: "volume", start: 0, limit: 1, token: token)
    async let publisher = fetchPendingQueue(type: "publisher", start: 0, limit: 1, token: token)
    async let studio = fetchPendingQueue(type: "studio", start: 0, limit: 1, token: token)
    async let person = fetchPendingQueue(type: "person", start: 0, limit: 1, token: token)
    async let license = fetchPendingQueue(type: "license", start: 0, limit: 1, token: token)
    return try await [
      "volume": volume.total, "publisher": publisher.total, "studio": studio.total,
      "person": person.total, "license": license.total,
    ]
  }

  /// One entry's outcome in a bulk-create response - success/id for a created record, or an
  /// error message, never both (matches catalog-api's bulkCreateResult).
  struct BulkCreateResult: Content {
    let success: Bool
    let id: String?
    let error: String?
  }

  private struct BulkCreateResponse: Content {
    let results: [BulkCreateResult]
  }

  /// Bulk-creates N persons from a single request (catalog-entity-bulk-add) - each entry
  /// succeeds or fails independently, so a caller gets back one result per input entry rather
  /// than an all-or-nothing outcome. Same raw-`req.client` rationale as `createEntity` above -
  /// no `catalog-api-client.swift` SDK method exists for this yet.
  func bulkCreatePersons(fields: [[String: String]], token: String) async throws
    -> [BulkCreateResult]
  {
    try await withSpan("bulk-create-persons") { _ in
      let uri = URI(string: req.backendConfig.catalogAPIURL + "/persons/bulk")
      let response = try await req.client.post(uri) { clientReq in
        clientReq.headers.bearerAuthorization = BearerAuthorization(token: token)
        try clientReq.content.encode(fields, as: .json)
      }
      guard response.status == .ok else {
        throw Abort(response.status, reason: "catalog-api bulk create failed")
      }
      return try response.content.decode(BulkCreateResponse.self).results
    }
  }

  /// Edits a license's string fields and (optionally) its `tags` array in one PATCH - the
  /// license-specific counterpart of `patchEntity`, which only encodes a `[String: String]` body
  /// and so can't carry `tags` (catalog-api's one array-valued entity field, sweetrpg/
  /// catalog-api#220's `arrayFields`). Combining both into a single request matters, not just for
  /// fewer round trips: catalog-api creates one new version per PATCH request, so calling
  /// `patchEntity` and a separate tags-only PATCH back to back would create two versions (two
  /// separate submitted proposals for a submitter) instead of one unified edit. Same raw-
  /// `req.client` rationale as `createEntity` above.
  func patchLicenseFields(id: String, token: String, fields: [String: String], tags: [String]?)
    async throws -> PatchOutcome
  {
    try await withSpan("patch-license-fields") { _ in
      let uri = URI(string: req.backendConfig.catalogAPIURL + "/licenses/\(id)")
      let response = try await req.client.patch(uri) { clientReq in
        clientReq.headers.bearerAuthorization = BearerAuthorization(token: token)
        var body: [String: Any] = fields
        if let tags {
          body["tags"] = tags
        }
        let data = try JSONSerialization.data(withJSONObject: body)
        clientReq.headers.contentType = .json
        clientReq.body = ByteBuffer(data: data)
      }
      switch response.status {
      case .ok:
        _ = try response.content.decode(JSONAPISingleDocument<NamedAttributes>.self)
        return .applied
      case .accepted:
        return .proposed(try response.content.decode(SubmittedVersionResponse.self))
      default:
        throw Abort(response.status, reason: "catalog-api license update failed")
      }
    }
  }

  /// Sets the full list of volumes an entity is associated with (full-replace) - catalog-api's
  /// `PATCH <path>/:id/volumes` (sweetrpg/catalog-api#220), editor/admin only. Generic over
  /// `path` (`/licenses`, `/studios`, ...) since the route shape and semantics are identical
  /// per entity type - only which volume field it writes differs, and that's catalog-api's
  /// concern, not this client's. Same raw-`req.client` rationale as `createEntity` above.
  func patchEntityVolumes(path: String, id: String, token: String, volumeIds: [String])
    async throws
  {
    try await withSpan("patch-entity-volumes") { _ in
      let uri = URI(string: req.backendConfig.catalogAPIURL + "\(path)/\(id)/volumes")
      let response = try await req.client.patch(uri) { clientReq in
        clientReq.headers.bearerAuthorization = BearerAuthorization(token: token)
        try clientReq.content.encode(["volumeIds": volumeIds], as: .json)
      }
      guard response.status == .ok else {
        throw Abort(response.status, reason: "catalog-api \(path) volumes update failed")
      }
    }
  }

  /// `deleted_at` is read as the raw RFC 3339 string rather than a `Date`, so a timestamp format
  /// difference (fractional seconds, offset) can't make a deleted record read as live.
  struct DeletionAttributes: Codable, Sendable {
    let deletedAt: String?
    enum CodingKeys: String, CodingKey {
      case deletedAt = "deleted_at"
    }

    var isDeleted: Bool { !(deletedAt ?? "").isEmpty }
  }

  /// Whether a publisher/studio/person/license/system/volume is currently soft-deleted - gates a
  /// detail page's Delete vs. Restore action (task 3.2). `path` is the resource's own path (e.g.
  /// `/publishers/abc123`). Same raw-`req.client` rationale as `fetchNamedById` - the SDK's
  /// attribute types don't decode `deletedAt`.
  func fetchIsDeleted(path: String) async -> Bool {
    (try? await withSpan("fetch-is-deleted") { _ -> Bool in
      let uri = URI(string: req.backendConfig.catalogAPIURL + path)
      let response = try await req.client.get(uri)
      guard response.status == .ok else { return false }
      let doc = try response.content.decode(JSONAPISingleDocument<DeletionAttributes>.self)
      return doc.data.attributes.isDeleted
    }) ?? false
  }

  /// What `GET /volumes/:id` says about a volume: one read of the volume alone, without the
  /// publisher, studio and license name maps `fetchVolume` adds.
  enum VolumeLiveness: Sendable, Equatable {
    case live
    /// `404`: never published (or gone).
    case absent
    case deleted
    /// Any other answer or a failed read.
    case unknown
  }

  func volumeLiveness(id: String) async -> VolumeLiveness {
    (try? await withSpan("volume-liveness") { _ -> VolumeLiveness in
      let response = try await req.client.get(
        URI(string: req.backendConfig.catalogAPIURL + "/volumes/\(id)"))
      if response.status == .notFound { return .absent }
      guard response.status == .ok else { return .unknown }
      let doc = try response.content.decode(JSONAPISingleDocument<DeletionAttributes>.self)
      return doc.data.attributes.isDeleted ? .deleted : .live
    }) ?? .unknown
  }

  /// The latest version of a volume that `owner` (canonical user ID) submitted and that is returned
  /// for revision, or `nil` when there is none or the read fails. catalog-api scopes the list to
  /// the caller only for submitters; editors and admins get every version, so filter here.
  func latestReturnedVersion(volumeID: String, owner: String, token: String) async -> Int? {
    try? await withSpan("latest-returned-version") { _ -> Int? in
      let response = try await req.client.get(
        URI(string: req.backendConfig.catalogAPIURL + "/volumes/\(volumeID)/versions"),
        headers: ["Authorization": "Bearer \(token)"])
      guard response.status == .ok else { return nil }
      struct Row: Decodable {
        let version: Int
        let state: String
        let submittedBy: String?
      }
      let rows = try response.content.decode([Row].self)
      return rows.filter { $0.state == "returned" && $0.submittedBy == owner }.map(\.version).max()
    }
  }

  /// Fetches one record's display name directly by id, bypassing the (deleted-record-excluding)
  /// list endpoints - `Get*ByID` stays unfiltered per design.md, so this reaches a soft-deleted
  /// record's name too. Returns `nil` on any error (not-found or otherwise) rather than
  /// throwing - callers use this as a best-effort fallback, not a required fetch. Same raw-
  /// `req.client` rationale as `createEntity`: the SDK has no single-record-by-arbitrary-path
  /// method today.
  private func fetchNamedById(path: String, id: String) async -> String? {
    try? await withSpan("fetch-named-by-id") { _ in
      let uri = URI(string: req.backendConfig.catalogAPIURL + path + "/\(id)")
      let response = try await req.client.get(uri)
      guard response.status == .ok else { return nil }
      let doc = try response.content.decode(JSONAPISingleDocument<NamedAttributes>.self)
      return doc.data.attributes.displayName
    }
  }

  /// Resolves any publisher/studio/license reference on a volume that's soft-deleted since the
  /// volume linked it, so its detail/edit page can label it "(deleted)" instead of silently
  /// dropping it (task 4.1) - a reference id present on the volume but missing from the live
  /// (non-deleted) name map is, by construction, a deleted record (the map is built from the
  /// same filtered `List*` calls that exclude deleted records - see design.md). Detail-page-
  /// only: called once per single-volume view, not from `fetchVolumes()`'s browse-wide fetch,
  /// since the extra per-deleted-reference round trip is fine for one volume, not every volume
  /// in a listing.
  ///
  /// Systems are not resolved here: a volume's `systemRefs`/`systemNames` come from its
  /// denormalized `systemTitles`, which keeps a deleted system's last-known title.
  func resolveDeletedReferences(_ volume: VolumeViewModel) async -> VolumeViewModel {
    var volume = volume
    volume.publisherRefs = await mergeDeletedRefs(
      allIds: volume.publisherIds, liveRefs: volume.publisherRefs, path: "/publishers")
    volume.studioRefs = await mergeDeletedRefs(
      allIds: volume.studioIds, liveRefs: volume.studioRefs, path: "/studios")
    volume.licenseRefs = await mergeDeletedRefs(
      allIds: volume.licenseIds, liveRefs: volume.licenseRefs, path: "/licenses")
    return volume
  }

  /// Reuses the live-name refs `fetchVolume` already resolved (from the same cached name maps),
  /// and only reaches out - per still-missing id, best-effort - for ids absent from that live
  /// set, which are by construction soft-deleted records. Preserves the volume's own reference
  /// order. No name-map fetch of its own: `fetchVolume` built `liveRefs` from those maps already.
  private func mergeDeletedRefs(allIds: [String], liveRefs: [EntityRef], path: String) async
    -> [EntityRef]
  {
    let liveByID = Dictionary(liveRefs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    var result: [EntityRef] = []
    for id in allIds {
      if let live = liveByID[id] {
        result.append(live)
      } else if let name = await fetchNamedById(path: path, id: id) {
        result.append(EntityRef(id: id, name: name, isDeleted: true))
      }
    }
    return result
  }

  /// Evicts every cache key that could still be serving this entity type's now-stale list -
  /// called after a delete/restore (task 3.4) so the change is reflected in browse/pickers
  /// immediately, not after the normal 60s TTL. `path` is the resource's collection path (e.g.
  /// `/publishers`) - every cache key any `fetch*`/`fetchNameMap` call site above uses for that
  /// type, kept in sync with them by hand since they're plain string literals, not derived from
  /// one shared source.
  func invalidateListCache(path: String) async {
    let keysByPath: [String: [String]] = [
      "/publishers": ["catalog:publishers", "catalog:/publishers", "catalog:stats"],
      "/studios": ["catalog:studios", "catalog:/studios", "catalog:stats"],
      "/persons": ["catalog:persons", "catalog:persons-list", "catalog:stats"],
      "/licenses": ["catalog:licenses-list", "catalog:/licenses", "catalog:stats"],
      "/systems": ["catalog:/systems", "catalog:stats"],
      "/volumes": ["catalog:volumes", "catalog:stats"],
    ]
    await cache.delete(keysByPath[path] ?? [])
  }

  /// Soft-deletes a publisher/studio/person/license/system/volume - catalog-api's
  /// `DELETE /<type>/:id` (sweetrpg/catalog-api#228), admin only. `path` is the resource's own
  /// path (e.g. `/publishers/abc123`), not its collection path.
  func deleteEntity(path: String, token: String) async throws {
    try await withSpan("delete-entity") { _ in
      req.logger.debug("deleteEntity: enter", metadata: ["path": "\(path)"])
      let uri = URI(string: req.backendConfig.catalogAPIURL + path)
      let response = try await req.client.delete(uri) { clientReq in
        clientReq.headers.bearerAuthorization = BearerAuthorization(token: token)
      }
      guard response.status == .noContent else {
        req.logger.warning(
          "deleteEntity: non-2xx response",
          metadata: ["path": "\(path)", "status": "\(response.status.code)"])
        throw Abort(response.status, reason: "catalog-api delete failed")
      }
      req.logger.debug("deleteEntity: done", metadata: ["path": "\(path)"])
    }
  }

  /// Restores a soft-deleted entity - catalog-api's `POST /<type>/:id/restore`, admin only.
  /// `path` is the resource's own path (e.g. `/publishers/abc123`).
  func restoreEntity(path: String, token: String) async throws {
    try await withSpan("restore-entity") { _ in
      req.logger.debug("restoreEntity: enter", metadata: ["path": "\(path)"])
      let uri = URI(string: req.backendConfig.catalogAPIURL + path + "/restore")
      let response = try await req.client.post(uri) { clientReq in
        clientReq.headers.bearerAuthorization = BearerAuthorization(token: token)
      }
      guard response.status == .ok else {
        req.logger.warning(
          "restoreEntity: non-2xx response",
          metadata: ["path": "\(path)", "status": "\(response.status.code)"])
        throw Abort(response.status, reason: "catalog-api restore failed")
      }
      req.logger.debug("restoreEntity: done", metadata: ["path": "\(path)"])
    }
  }

  private func fetchNameMap(path: String) async throws -> [String: String] {
    try await withSpan("sdk-fetch-named") { _ in
      let resources = try await getCached("catalog:\(path)") {
        try await self.fetchAllPages(path: path) as [JSONAPIDocument<NamedAttributes>.Resource]
      }
      return Dictionary(uniqueKeysWithValues: resources.map { ($0.id, $0.attributes.displayName) })
    }
  }

  private func fetchPersonNameMap() async throws -> [String: String] {
    try await withSpan("sdk-fetch-persons") { _ in
      let resources = try await getCached("catalog:persons") {
        try await self.fetchAllPages(path: "/persons")
          as [JSONAPIDocument<PersonAttributes>.Resource]
      }
      return Dictionary(uniqueKeysWithValues: resources.map { ($0.id, $0.attributes.displayName) })
    }
  }

  /// Catalog-wide summary (total volume count, most recent update) for the landing page - one
  /// call instead of counting whatever page a paginated volume list happened to return.
  func fetchCatalogStats() async throws -> CatalogStats {
    try await withSpan("sdk-fetch-catalog-stats") { _ in
      try await getCached("catalog:stats") { try await sdk.fetchCatalogStats() }
    }
  }

  /// Whether submitter creates wait for review (`GET /submission-settings`): "on", "off", or
  /// "unavailable". Cached with the other short-lived lookups; any failure reads as nil so the
  /// page keeps its plain wording.
  func submissionGating() async -> String? {
    struct Settings: Codable, Sendable { let gating: String }
    let settings: Settings? = try? await getCached("catalog:submission-settings") {
      let response = try await req.client.get(
        URI(string: req.backendConfig.catalogAPIURL + "/submission-settings"))
      guard response.status == .ok else { throw Abort(response.status) }
      return try response.content.decode(Settings.self)
    }
    return settings?.gating
  }

  private func getCached<T: Codable & Sendable>(
    _ cacheKey: String, fetch: @Sendable () async throws -> T
  ) async throws -> T {
    try await withSpan("sdk-cache-get-or-set") { _ in
      try await cache.getOrSet(cacheKey, ttlSeconds: 60, fetch: fetch)
    }
  }

  /// Every cache key that can hold a list/name-map of the entity type at `path` - not a fully
  /// consistent naming scheme (some keys carry the leading slash, some don't, "persons" also has
  /// a "-list" variant), so this enumerates the actual keys in use rather than deriving them.
  /// Called after create/edit so a newly added or renamed publisher/studio/person shows up in
  /// pickers immediately instead of waiting out the 60s TTL - see submitCreate/submitEdit.
  private static let entityListCacheKeys: [String: [String]] = [
    "/persons": ["catalog:persons", "catalog:persons-list"],
    "/publishers": ["catalog:publishers", "catalog:/publishers"],
    "/studios": ["catalog:studios", "catalog:/studios"],
    "/licenses": ["catalog:licenses-list"],
    "/volumes": ["catalog:volumes"],
  ]

  func invalidateEntityListCache(path: String) async {
    await cache.delete(Self.entityListCacheKeys[path] ?? [])
  }

  /// Evicts the whole-`/contributions`-payload cache `fetchCredits`,
  /// `fetchPersonContributionRoles`, and `fetchContributionCountsByPerson` share, plus the
  /// persons-list keys that carry each person's credit-count badge. Called after a finalize that
  /// applied credit changes - catalog-api mutates contribution documents immediately (no version
  /// gating), so without this the volume's Credits section and the persons browse badges keep
  /// serving the pre-edit list until the 60s TTL lapses.
  func invalidateContributionsCache() async {
    await cache.delete(["catalog:contributions"] + (Self.entityListCacheKeys["/persons"] ?? []))
  }
}

extension Request {
  var catalogAPI: CatalogAPIClientService { CatalogAPIClientService(request: self) }
}

/// The pending-queue request URL. `owner=me` limits an editor's or admin's list (and its total) to
/// their own submissions; a submitter's list is already their own.
func pendingQueueURL(base: String, type: String, start: Int, limit: Int, ownOnly: Bool) -> String {
  "\(base)/review-queue/pending?type=\(type)&start=\(start)&limit=\(limit)"
    + (ownOnly ? "&owner=me" : "")
}
