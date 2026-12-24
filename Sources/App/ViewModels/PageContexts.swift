import CatalogAPIClient
import Crypto
import Foundation
import Vapor

// MARK: - Leaf page contexts

/// Concrete, per-page Encodable structs - not `[String: Encodable]` dictionaries. Swift's
/// `Dictionary` only conditionally conforms to `Encodable` when its `Value` is *concretely*
/// `Encodable`; `any Encodable` as the value type doesn't satisfy that, so a dictionary typed
/// `[String: Encodable]` does not itself conform to `Encodable` and can't be passed to
/// `req.view.render`, which requires a real `Encodable` context type.

struct HomeContext: Content {
  let statCards: [LeafTypeStatsCard]
  let tagCloud: [LeafTag]
  let user: LeafUser?
  let meta: PageMeta
}

/// One entity type's landing-page-summary card (catalog-landing-page-summary): total count plus
/// a link to the most recently added/updated entity, or an empty-state when the type has zero
/// records - see spec's "degrades gracefully for an empty entity type" requirement.
///
/// `detailPathPrefix` is `nil` for a type with no catalog-web detail page of its own (systems -
/// relations onto a volume only, no `/systems/:id` route exists, matching this app's existing
/// "systems have no dedicated pages" scoping elsewhere) - `hasDetailLink` gates the template
/// between a link and plain text for "most recent" so this doesn't render a dead link.
struct LeafTypeStatsCard: Content {
  let label: String
  let count: Int
  let countLabel: String
  let hasDetailLink: Bool
  let detailPathPrefix: String
  let hasMostRecent: Bool
  let mostRecentID: String
  let mostRecentName: String
  let lastUpdatedLabel: String
  /// The type's own browse page (e.g. "/publishers") - the whole card links here via a
  /// stretched-link overlay, distinct from detailPathPrefix (the "most recent" item's own
  /// link). `nil` for a type with no browse page (systems).
  let hasBrowseLink: Bool
  let browsePath: String

  init(
    label: String, detailPathPrefix: String?, browsePath: String?, stats: TypeStats, locale: Locale
  ) {
    self.label = label
    self.count = stats.count
    self.countLabel = formatCount(stats.count, locale: locale)
    self.hasDetailLink = detailPathPrefix != nil
    self.detailPathPrefix = detailPathPrefix ?? ""
    self.hasMostRecent = stats.mostRecent != nil
    self.mostRecentID = stats.mostRecent?.id ?? ""
    self.mostRecentName = stats.mostRecent?.name ?? ""
    self.lastUpdatedLabel = stats.lastUpdated.map(formatDateShort) ?? ""
    self.hasBrowseLink = browsePath != nil
    self.browsePath = browsePath ?? ""
  }
}

func formatDateShort(_ date: Date) -> String {
  let formatter = DateFormatter()
  formatter.dateStyle = .medium
  formatter.timeStyle = .none
  return formatter.string(from: date)
}

/// Locale-appropriate grouping separator for user-facing counts (e.g. "1,234" for en, "1.234"
/// for de) - view models resolve the locale once per request via `I18n.numberLocale(for:)` and
/// pass it in. See openspec/changes/format-number-counts. A fresh formatter per call is fine at
/// these call volumes and avoids sharing the non-thread-safe NumberFormatter across requests.
func formatCount(_ count: Int, locale: Locale) -> String {
  let formatter = NumberFormatter()
  formatter.numberStyle = .decimal
  formatter.locale = locale
  return formatter.string(from: NSNumber(value: count)) ?? String(count)
}

struct BrowseContext: Content {
  let query: String
  let noActiveTag: Bool
  let tagCloud: [LeafTag]
  let volumes: [LeafVolumeCard]
  let noResults: Bool
  /// Shows "Add volume" - `true` for a signed-in submitter, editor, or admin.
  let canAdd: Bool
  let pagination: LeafPagination
  let user: LeafUser?
  let meta: PageMeta
}

struct DetailContext: Content {
  let volume: LeafVolumeDetail
  /// `true` when the signed-in session's roles include submitter/editor/admin - gates the
  /// "Edit" action. `false` (including for an anonymous visitor) hides it entirely.
  let canEdit: Bool
  /// `true` only for admin - gates the "Delete"/"Restore" actions (task 3.1/3.2).
  let canDelete: Bool
  /// `true` when this volume is currently soft-deleted - swaps the "Delete" action for
  /// "Restore" and shows a deleted-state indicator.
  let isDeleted: Bool
  /// `true` right after a submitter's edit was stored as a proposed change rather than applied
  /// (the `?proposed=1` redirect query param) - shows a "pending review" banner instead of the
  /// change appearing to silently have no effect.
  let justProposed: Bool
  /// Credits catalog-api could not save when this volume was just created (the
  /// `?missingCredits=` redirect query param), and staged cover or sample files it could not
  /// attach (`?unattached=`). Shown to anyone `canEdit` allows (a submitter's create returns `202`
  /// and never redirects here with them); zero hides the notice.
  var missingCredits = 0
  var unattachedAssets = 0
  /// The same, by name, when the one-time notice was still stored; the counts above are the
  /// fallback.
  var missingCreditLines: [String] = []
  var unattachedAssetLines: [String] = []
  var hasMissingCreditLines = false
  var hasUnattachedAssetLines = false
  /// Present only for an editor/admin viewer when at least one submitted version is pending -
  /// nil hides the entire review section, including for a submitter who has no review rights.
  let review: LeafVersionReview?
  /// Field names catalog-api flagged as conflicting on the most recent accept action (via the
  /// `?conflicts=` redirect query param) - the live record changed since the proposal was
  /// submitted, so that field wasn't applied. Empty outside of that redirect.
  let conflicts: [String]
  /// `true` only when `conflicts` is non-empty - Leaf's `#if` treats an empty array as truthy,
  /// so the template branches on this instead of `conflicts` directly (same reason
  /// `LeafVolumeDetail` exposes `hasSystemNames` etc. alongside each array).
  let hasConflicts: Bool
  /// Whether this volume is in the signed-in visitor's game-room-api library - absent (not an
  /// error state) for an anonymous visitor, who never triggers the underlying fetch at all;
  /// the template gates on `user` first and only reads this for a signed-in one.
  let libraryStatus: LeafLibraryStatus
  let user: LeafUser?
  let meta: PageMeta
}

/// Leaf-friendly rendering of `LibraryMembership` - a trio of booleans rather than a string
/// Leaf would need an equality tag to branch on, matching this app's `hasX`/`isDeleted`
/// boolean-flag convention elsewhere.
struct LeafLibraryLink: Content {
  let name: String
  let path: String
}

struct LeafLibraryStatus: Content {
  let isPresent: Bool
  let isAbsent: Bool
  let isUnavailable: Bool
  /// Read-only Game Room summary below the add/remove action. `summaryUnavailable` covers a
  /// failed or not-yet-deployed summary endpoint, kept apart from "nothing to show".
  let summaryUnavailable: Bool
  let hasWishlist: Bool
  let wishlist: LeafLibraryLink?
  let tables: [LeafLibraryLink]
  let hasTables: Bool
  let hasLoan: Bool
  let loanBorrower: String

  init(
    _ membership: LibraryMembership,
    summary: GameRoomAPIClient.VolumeSummary? = nil,
    summaryUnavailable: Bool = false
  ) {
    self.summaryUnavailable = summaryUnavailable
    hasWishlist = summary?.wishlist != nil
    wishlist = summary?.wishlist.map { LeafLibraryLink(name: $0.name, path: "/game-room/wishlist") }
    let tableLinks = (summary?.tables ?? []).map {
      LeafLibraryLink(name: $0.name, path: "/game-room/tables/\($0.id)")
    }
    tables = tableLinks
    hasTables = !tableLinks.isEmpty
    hasLoan = summary?.loan != nil
    loanBorrower = summary?.loan?.borrowerName ?? ""
    isPresent = membership == .present
    isAbsent = membership == .absent
    isUnavailable = membership == .unavailable
  }
}

struct VersionHistoryContext: Content {
  let volumeID: String
  let volumeTitle: String
  let versions: [LeafVersionSummary]
  // Leaf's #if(versions) is true for a non-nil array regardless of emptiness, so the
  // "no history" branch was dead code for an empty (but non-nil) versions array - explicit flag
  // instead, matching the volume.hasDescription/.hasStagedCover convention used elsewhere.
  // Stored, not computed - Content's synthesized Encodable conformance only encodes stored
  // properties, so a computed one silently never reaches the Leaf template.
  let hasVersions: Bool
  // Distinguishes "the fetch failed" from "this volume genuinely has no version history" - both
  // used to render as the same empty table, giving no signal that something went wrong.
  let fetchFailed: Bool
  // A column shows only if the API returned that value for at least one row.
  let showSubmittedBy: Bool
  let showReviewedBy: Bool
  let showNote: Bool
  let canRollback: Bool
  let user: LeafUser?
  let meta: PageMeta

  init(
    volumeID: String, volumeTitle: String, versions: [LeafVersionSummary], fetchFailed: Bool,
    canRollback: Bool, user: LeafUser?, meta: PageMeta
  ) {
    self.volumeID = volumeID
    self.volumeTitle = volumeTitle
    self.versions = versions
    self.showSubmittedBy = versions.contains { $0.hasSubmittedBy }
    self.showReviewedBy = versions.contains { $0.hasReviewedBy }
    self.showNote = versions.contains { $0.hasReviewNote }
    self.hasVersions = !versions.isEmpty
    self.fetchFailed = fetchFailed
    self.canRollback = canRollback
    self.user = user
    self.meta = meta
  }
}

struct VersionDetailContext: Content {
  let volumeID: String
  let version: LeafVersionDetail
  let canRollback: Bool
  /// Where the back link goes: `history` (the volume is published and has a history page),
  /// `queue` (a reviewer on a never-published volume), or `mine` (its submitter).
  var backKind: String = "history"
  let user: LeafUser?
  let meta: PageMeta
}

/// One row in a volume's version-history list.
struct LeafVersionSummary: Content {
  let version: Int
  let state: String
  let isLive: Bool
  let isArchived: Bool
  let submittedBy: String
  let hasSubmittedBy: Bool
  let submittedAtLabel: String
  let reviewedBy: String
  let hasReviewedBy: Bool
  let reviewNote: String
  let hasReviewNote: Bool

  init(_ attributes: VolumeVersionAttributes) {
    self.version = attributes.version
    self.state = attributes.state
    self.isLive = attributes.state == "live"
    self.isArchived = attributes.state == "archived"
    self.submittedBy = submitterLabel(attributes.submittedBy)
    self.hasSubmittedBy = !self.submittedBy.isEmpty
    self.submittedAtLabel = LeafVersionSummary.format(attributes.submittedAt)
    self.reviewedBy = submitterLabel(attributes.reviewedBy)
    self.hasReviewedBy = !self.reviewedBy.isEmpty
    self.reviewNote = attributes.reviewNote ?? ""
    self.hasReviewNote = !self.reviewNote.isEmpty
  }

  private static func format(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.dateStyle = .medium
    formatter.timeStyle = .short
    return formatter.string(from: date)
  }
}

/// One version's full field snapshot, for the single-version inspection view.
struct LeafVersionDetail: Content {
  let version: Int
  let state: String
  let isLive: Bool
  let isArchived: Bool
  let title: String
  let description: String
  let hasDescription: Bool
  let notes: String
  let hasNotes: Bool
  let format: String
  let submittedBy: String
  let hasSubmittedBy: Bool
  let submittedAtLabel: String
  let reviewedBy: String
  let hasReviewedBy: Bool
  let reviewNote: String
  let hasReviewNote: Bool

  init(_ attributes: VolumeVersionAttributes) {
    self.version = attributes.version
    self.state = attributes.state
    self.isLive = attributes.state == "live"
    self.isArchived = attributes.state == "archived"
    self.title = attributes.title
    self.description = attributes.description
    self.hasDescription = !attributes.description.isEmpty
    self.notes = attributes.notes
    self.hasNotes = !attributes.notes.isEmpty
    self.format = attributes.format
    self.submittedBy = submitterLabel(attributes.submittedBy)
    self.hasSubmittedBy = !self.submittedBy.isEmpty
    self.submittedAtLabel = LeafVersionDetail.format(attributes.submittedAt)
    self.reviewedBy = submitterLabel(attributes.reviewedBy)
    self.hasReviewedBy = !self.reviewedBy.isEmpty
    self.reviewNote = attributes.reviewNote ?? ""
    self.hasReviewNote = !self.reviewNote.isEmpty
  }

  private static func format(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.dateStyle = .medium
    formatter.timeStyle = .short
    return formatter.string(from: date)
  }
}

struct EditContext: Content {
  let volume: LeafVolumeEditForm
  /// `true` when the signed-in session's roles include editor/admin - gates the cover-upload
  /// control. Every viewer of this page already passed `canEdit` (enforced in `editForm`), but
  /// cover upload is editor/admin-only, same as on the detail page before it moved here.
  let canUploadCover: Bool
  /// Set only when `submitEdit` re-renders this page after a failed finalize (e.g. the
  /// unapproved-submission cap) - shown as an inline banner rather than a generic error page,
  /// task 6.5. `nil` on a normal page load.
  let submitError: String?
  /// A *stored* property, not computed from `submitError` - Swift's synthesized `Encodable`
  /// (which `Content` relies on) only encodes stored properties, so a computed `hasX` here
  /// would silently vanish from what Leaf actually sees and always render as false. Set once,
  /// in the initializer.
  let hasSubmitError: Bool
  /// The returned version this edit resubmits; `nil` for a normal edit.
  let resubmitVersion: Int?
  let hasResubmit: Bool
  let user: LeafUser?
  let meta: PageMeta

  init(
    volume: LeafVolumeEditForm, canUploadCover: Bool, submitError: String?,
    resubmitVersion: Int? = nil, user: LeafUser?, meta: PageMeta
  ) {
    self.resubmitVersion = resubmitVersion
    self.hasResubmit = resubmitVersion != nil
    self.volume = volume
    self.canUploadCover = canUploadCover
    self.submitError = submitError
    self.hasSubmitError = submitError != nil
    self.user = user
    self.meta = meta
  }
}

/// Shown instead of the edit form when the caller already has an in-flight session for a
/// *different* volume (task 6.2) - a same-type conflict, distinct from having a session for a
/// different record type, which never triggers this at all.
struct EditSessionConflictContext: Content {
  let volumeID: String
  let volumeTitle: String
  let otherVolumeID: String
  let otherVolumeTitle: String
  /// The other session's staged cover path (`asset/cover-staged/<id>`) - lets the "discard and
  /// edit this instead" action reclaim it client-side before discarding, same as `edit.leaf`'s
  /// own discard handler. Empty when the other session has no staged cover.
  let otherStagedCoverPath: String
  /// A *stored* property (see `EditContext.hasSubmitError`'s comment on why this can't be
  /// computed from `otherStagedCoverPath` and still reach Leaf).
  let hasOtherStagedCover: Bool
  let user: LeafUser?
  let meta: PageMeta

  init(
    volumeID: String, volumeTitle: String, otherVolumeID: String, otherVolumeTitle: String,
    otherStagedCoverPath: String, user: LeafUser?, meta: PageMeta
  ) {
    self.volumeID = volumeID
    self.volumeTitle = volumeTitle
    self.otherVolumeID = otherVolumeID
    self.otherVolumeTitle = otherVolumeTitle
    self.otherStagedCoverPath = otherStagedCoverPath
    self.hasOtherStagedCover = !otherStagedCoverPath.isEmpty
    self.user = user
    self.meta = meta
  }
}

// MARK: - Leaf page contexts

struct EntityBrowseContext<Item: Content>: Content {
  let query: String
  let items: [Item]
  let noResults: Bool
  let orderIsAsc: Bool
  let orderIsDesc: Bool
  let canEdit: Bool
  let pagination: LeafPagination
  let user: LeafUser?
  let meta: PageMeta
}

/// One context type covering all four detail pages - only the field matching the page being
/// rendered is non-nil, since each type's template only reads its own field.
struct EntityDetailContext: Content {
  var publisher: LeafPublisherDetail?
  var studio: LeafStudioDetail?
  var person: LeafPersonDetail?
  var license: LeafLicenseDetail?
  let canEdit: Bool
  /// `true` only for admin - gates the "Delete"/"Restore" actions (task 3.1/3.2).
  let canDelete: Bool
  /// `true` when this record is currently soft-deleted - swaps the "Delete" action for
  /// "Restore" and shows a deleted-state indicator.
  let isDeleted: Bool
  let justProposed: Bool
  let review: LeafEntityVersionReview?
  let conflicts: [String]
  let user: LeafUser?
  let meta: PageMeta

  init(
    publisher: LeafPublisherDetail? = nil, studio: LeafStudioDetail? = nil,
    person: LeafPersonDetail? = nil, license: LeafLicenseDetail? = nil,
    canEdit: Bool, canDelete: Bool, isDeleted: Bool, justProposed: Bool,
    review: LeafEntityVersionReview?, conflicts: [String],
    user: LeafUser?, meta: PageMeta
  ) {
    self.publisher = publisher
    self.studio = studio
    self.person = person
    self.license = license
    self.canEdit = canEdit
    self.canDelete = canDelete
    self.isDeleted = isDeleted
    self.justProposed = justProposed
    self.review = review
    self.conflicts = conflicts
    self.user = user
    self.meta = meta
  }
}

/// Version-model replacement for the old `LeafEntityProposalReview`/`LeafEntityProposalOption` -
/// see `LeafVersionReview` (Editing.swift) for volume's non-generic counterpart. An
/// `EntityVersionAttributes` carries no explicit old/new diff map, so the diff is computed here
/// against the record's current live values via the caller-supplied `versionFieldValues`
/// extractor (needed since Swift generics can't call an overloaded free function generically
/// without it).
struct LeafEntityVersionReview: Content {
  let recordID: String
  let pendingCount: Int
  let pendingCountLabel: String
  let hasMultiplePending: Bool
  let options: [LeafEntityVersionOption]
  let selectedVersion: Int
  let submittedBy: String
  let hasSubmittedBy: Bool
  let submittedAtLabel: String
  let fields: [LeafEntityFieldDiff]

  init<T: EntityVersionAttributes>(
    recordID: String, currentValues: [String: String], pending: [T], selected: T,
    fieldSpecs: [EntityFieldSpec], versionFieldValues: (T) -> [String: String], locale: Locale
  ) {
    self.recordID = recordID
    self.pendingCount = pending.count
    self.pendingCountLabel = formatCount(pending.count, locale: locale)
    self.hasMultiplePending = pending.count > 1
    self.options = pending.map { version in
      LeafEntityVersionOption(
        version: version.version,
        submittedBy: submitterLabel(version.submittedBy),
        hasSubmittedBy: !submitterLabel(version.submittedBy).isEmpty,
        submittedAtLabel: Self.format(version.submittedAt),
        isSelected: version.version == selected.version
      )
    }
    self.selectedVersion = selected.version
    self.submittedBy = submitterLabel(selected.submittedBy)
    self.hasSubmittedBy = !self.submittedBy.isEmpty
    self.submittedAtLabel = Self.format(selected.submittedAt)
    let submittedValues = versionFieldValues(selected)
    self.fields = fieldSpecs.compactMap { field in
      let oldValue = currentValues[field.key] ?? ""
      guard let newValue = submittedValues[field.key], oldValue != newValue else { return nil }
      return LeafEntityFieldDiff(
        key: field.key, label: field.label, oldValue: oldValue, newValue: newValue)
    }
  }

  private static func format(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.dateStyle = .medium
    formatter.timeStyle = .short
    return formatter.string(from: date)
  }
}

/// A count from a redirect query param, kept to a plain small number: absent, negative or
/// non-numeric values are zero, and a huge one is capped so the notice stays readable.
func noticeCount(_ raw: Int?) -> Int {
  min(max(raw ?? 0, 0), 99)
}

/// Where a version page's back link goes. `published` is nil when catalog-api could not say, which
/// keeps the history link: it is right for a published volume, and an outage is the rarer case.
func versionBackKind(published: Bool?, isReviewer: Bool) -> String {
  if published != false { return "history" }
  return isReviewer ? "queue" : "mine"
}
