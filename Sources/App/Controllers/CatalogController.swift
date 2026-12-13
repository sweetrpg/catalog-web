import CatalogAPIClient
import Crypto
import Foundation
import Tracing
import Vapor

/// Home, Browse, and Volume Detail - the three catalog-browsing pages, all backed by
/// catalog-api. Grouped in one controller since they share the same volume-fetching path.
struct CatalogController: RouteCollection {
  func boot(routes: RoutesBuilder) throws {
    routes.get(use: home)
    routes.get("browse", use: browse)
  }

  @Sendable
  func home(req: Request) async throws -> View {
    try await withSpan("home") { _ in
      let tagCloud = try await req.catalogAPI.fetchVolumeTags(
        limit: req.backendConfig.volumeTagsLimit)
      let stats = try await req.catalogAPI.fetchCatalogStats()
      let numberLocale = I18n.numberLocale(for: req)

      let statCards = [
        LeafTypeStatsCard(
          label: "Volumes", detailPathPrefix: "/volumes", browsePath: "/browse",
          stats: stats.volumes, locale: numberLocale),
        LeafTypeStatsCard(
          label: "Publishers", detailPathPrefix: "/publishers", browsePath: "/publishers",
          stats: stats.publishers, locale: numberLocale),
        LeafTypeStatsCard(
          label: "Studios", detailPathPrefix: "/studios", browsePath: "/studios",
          stats: stats.studios, locale: numberLocale),
        LeafTypeStatsCard(
          label: "Persons", detailPathPrefix: "/persons", browsePath: "/persons",
          stats: stats.persons, locale: numberLocale),
        LeafTypeStatsCard(
          label: "Licenses", detailPathPrefix: "/licenses", browsePath: "/licenses",
          stats: stats.licenses, locale: numberLocale),
        // No /systems/:id page or /systems browse page exists in catalog-web today - nil
        // renders both as plain text instead of a dead link.
        LeafTypeStatsCard(
          label: "Systems", detailPathPrefix: nil, browsePath: nil, stats: stats.systems,
          locale: numberLocale),
      ]

      return try await req.view.render(
        "home",
        HomeContext(
          statCards: statCards,
          tagCloud: tagCloud.map { LeafTag(name: $0) },
          user: (await req.currentUser).map(LeafUser.init),
          meta: await PageMeta.make(req)
        ))
    }
  }

  @Sendable
  func browse(req: Request) async throws -> View {
    try await withSpan("browse") { _ in
      struct Query: Content {
        let q: String?
        let tag: String?
        let page: Int?
      }
      let query = try req.query.decode(Query.self)
      let requestedPage = query.page ?? 1
      async let tagCloudFetch = req.catalogAPI.fetchVolumeTags(
        limit: req.backendConfig.volumeTagsLimit)
      async let volumesFetch = req.catalogAPI.browseVolumes(
        q: query.q, tag: query.tag, page: requestedPage)
      let tagCloud = try await tagCloudFetch
      let result = try await volumesFetch

      let pagination = makePagination(
        totalCount: result.totalCount, page: requestedPage, basePath: req.basePath,
        path: "/browse", query: ["q": query.q ?? "", "tag": query.tag ?? ""])

      return try await req.view.render(
        "volumes/browse",
        BrowseContext(
          query: query.q ?? "",
          noActiveTag: query.tag == nil || query.tag!.isEmpty,
          tagCloud: tagCloud.map { LeafTag(name: $0, isActive: $0 == query.tag) },
          volumes: result.items.map(LeafVolumeCard.init),
          noResults: result.totalCount == 0,
          canAdd: canEdit((await req.currentUser)?.roles ?? []),
          pagination: pagination,
          user: (await req.currentUser).map(LeafUser.init),
          meta: await PageMeta.make(req)
        ))
    }
  }
}
