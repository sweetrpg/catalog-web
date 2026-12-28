
## 0.67.1 - 2026-12-28

### Fixed
- Serve title, alt, aria-label and placeholder text from the locale table
- Match attribute names with a lookbehind in the string gate
- Section headings and property select name on volume edit



## 0.67.0 - 2026-12-27

### Added
- List the other pending volumes that use an entry on the combined review
- Mark a pending entry no volume uses as unused and offer to withdraw it


### Changed
- Load the edit page's field editor and Enter guard from shared-web
- Load the entity-create popup from shared-web
- Load the staged-cover reclaim from shared-web


### Fixed
- Give the guard and the field editor separate roots and localize the controls
- Remove the duplicate edit_* locale keys
- Name the avatar trigger and property select, add h1 on new volume
- Section headings on new volume go from h3 to h2



## 0.66.0 - 2026-12-27

### Added
- Open the editor after pulling back an edit of a live volume
- Restore a pulled-back never-published volume on the new-volume page
- Warn about exact name matches before creating a record
- Warn before withdrawing an entry that pending volumes use
- Send a held never-published session from its edit link to the restore page


### Changed
- Take the file-input and placement CSS from shared-web edit.css
- Match duplicate names with shared-web's entity-duplicates module


### Fixed
- Bound and slim the live-volume check after a pull-back
- Bound the pull-back liveness read with its own timeout
- Derive the resubmit version when a draft link carries none
- Answer refused pull-back resubmits with 422 and cover timeout and cross-user cases
- Derive the resubmit version from the caller's own returned versions



## 0.65.1 - 2026-12-26

### Fixed
- Keep a queue page's own error in the entry-users warning
- Build the page-read result without an async Result initializer



## 0.65.0 - 2026-12-26

### Added
- Mark additions and summarize changes on the edit review
- Revise a returned entry and resubmit it with changes
- List the other submissions using each entry on accept and reject
- Handle 202, caps and failures on the four /new pages


### Fixed
- Count only real additions and removals on the edit review
- Limit revise to the owner and bound its reads
- Compare the version owner to the canonical user ID
- Bound and batch the shared-entry lookup, count users correctly
- Give each queue page its own time budget in the shared-entry lookup
- Classify cap as 400, 500 as unknown outcome, 401 as re-login
- Keep the cover and sample file inputs keyboard focusable
- Put the new-volume form before the cover column in DOM order



## 0.64.0 - 2026-12-26

### Added
- License picker and submitter "Create new" on the edit page
- List the caller's own pending records in the pickers
- Create new license popup on the new-volume and edit pages


### Fixed
- Fetch own pending records alongside the published lists
- Escape < > & in JSON printed into script elements



## 0.63.0 - 2026-12-25

### Added
- Say when a saved draft was lost instead of showing an empty form
- Count edited records in the header badge and tab counts


### Fixed
- Bound the edit-session PING and remember an outage
- Finish the unfinished lookups before a totals failure is thrown
- Check the down flag before reading the session



## 0.62.0 - 2026-12-24

### Added
- List published records with edits waiting on the review queue
- Warn a submitter before a draft expires, and say after it has


### Fixed
- Bound the edits list, sign in on 401, and count and format it correctly
- Return draft notice buttons to a page that exists, and tighten its tests



## 0.61.0 - 2026-12-24

### Added
- Preview a combined review before applying it
- Reserve a draft slot before a submitter's session or uploads
- Renew drafts on save, release on discard, limit field sizes
- Show what a review did with a decided submission
- Use catalog-api's needs_mode instead of guessing which submissions need one


### Changed
- Split the combined review submit into steps


### Fixed
- Keep a partly missing preview readable, and split the tests
- Let a returned version keep its slot, and read the draft TTL once
- Say plainly when no combined review decided a submission
- Link the result page to its record and limit the row link
- Renew drafts off the request, count scalars, and limit the edit submit
- Register a draft renewal before it can finish, and prune the throttle



## 0.60.0 - 2026-12-24

### Added
- Read-only combined review page for all five record types
- Label the cover and sample slots by catalog-api's field names
- Name the credits and images a new volume could not attach
- List, resume, and cancel unfinished combined reviews
- Decide a record's combined review in one form
- Require a mode for a submission that ends with nothing applied
- Label the live and partly accepted entry states
- Name a missing return or remove choice when catalog-api refuses


### Fixed
- Tolerate null lists in the combined review response
- Bind the created notice to its creator and cap its contents
- Drop the edit session after a volume resubmit and tighten tests
- Do not hide a failed combined list behind the empty state
- Keep a failed record read from becoming a generic error page
- Send a concurrent submit's loser to the queue, not a 422



## 0.59.0 - 2026-12-23

### Added
- Withdraw a waiting or returned submission
- Pull back a waiting submission
- Resubmit a returned entity submission unchanged
- Edit and resubmit a returned volume


### Fixed
- Harden withdraw and test the real route
- Lock the locale tables and drop badge counts after an action
- Word the dialogs for both gating modes and report a rate limit
- Refuse volume resubmit and give resubmit its own 409 wording
- Neutral wording for a refused resubmit



## 0.58.1 - 2026-12-23

### Fixed
- Add reject Cancel, destructive styling, unfinished tab, and a badge on every page
- Drop the cached badge counts after an accept, reject, resume or cancel
- Cap the last-known badge, fetch totals in parallel, fold the unfinished count into them
- Clear the reviewer's failed-lookup marker with the cached counts



## 0.58.0 - 2026-12-22

### Added
- List unfinished reviews with resume and cancel
- Add volume rejection screen with mode and entry choices
- Add My submissions page
- Add upload progress markup for cover and samples


### Changed
- Ask catalog-api for the caller's own pending records


### Fixed
- Explain "return" when gating is off and confirm the rejection
- List only the caller's own pending records
- Bound the own-pending read and drop the inexact total
- Open every pending volume in its review screen with Approve and Reject
- Show the pending badge from cache and refresh in the background
- Only a 404 means a volume was never published



## 0.57.0 - 2026-12-19

### Added
- Add the review queue page and a header link with a pending count
- Add volume review screen with per-entry decisions


### Changed
- Run the edit page's pickers and tags on the hosted scripts
- Run the edit page's contributors and properties on the hosted scripts
- Move edit page cover and samples onto hosted scripts


### Fixed
- Never let the header badge hold a page up
- Cancel the badge timer, key the failure marker per reviewer, share one lookup
- Single-flight per reviewer, drop the unpinned timer test
- Answer form and popup errors with 422 so the ingress keeps them
- Key entry decisions by entry, keep choices on failure
- Re-render failures with 422 so the ingress keeps the form



## 0.56.0 - 2026-12-18

### Added
- Confirm before discarding a draft or removing an upload


### Fixed
- Keep the discard redirect on this site
- Show the duplicate-credit message in the credits dialog
- Roll out without dropping traffic



## 0.55.2 - 2026-12-16

### Fixed
- Route the new-volume page's session calls



## 0.55.1 - 2026-12-15

### Fixed
- Lay the new-volume page out like the edit page



## 0.55.0 - 2026-12-13

### Added
- Let the new-volume session take associations, credits and properties
- Add system, publisher, studio and license pickers to the new-volume page
- Add tags, credits and properties editors to the new-volume page
- Submit the new-volume form to catalog-api
- Add cover and sample uploads to the new-volume page
- Tell an editor what a new volume could not attach


### Documentation
- Say who sees the created-volume notice


### Fixed
- Treat a 504 on create as an unknown outcome



## 0.54.0 - 2026-12-13

### Added
- Add Add volume link and gated new-volume page
- Keep new-volume entries in the edit session


### Changed
- Move sameSitePath above the basePath doc comment


### Fixed
- Start the new-volume session on first autosave
- Report an unreachable session store on the new-volume page
- Restrict discard-session redirect to same-site paths



## 0.53.1 - 2026-11-29

### Documentation
- Add the feature work checkpoint pointer


### Fixed
- Tidy staged upload ids and discard cleanup
- Filter volumes by tags.name and escape query values
- Keep property kind when editing properties
- Handle versions without submitter or reviewer details



## 0.53.0 - 2026-11-24

### Added
- Pick the contributor role first, then add several people at once


### Fixed
- Read deleted_at as a string and log decode failures
- Say which cover upload step failed and its HTTP status



## 0.52.0 - 2026-11-23

### Added
- Show Game Room summary on the My Library tab


### Changed
- Remove My Shelves page and link nav to Game Room


### Fixed
- Key game-room-api calls by the canonical user id



## 0.51.0 - 2026-11-04

### Added
- Wire up volume detail page's Library tab to game-room-api
- Use the standard three-line footer



## 0.50.0 - 2026-10-08

### Added
- Embed shared feedback widget in avatar menu



## 0.49.3 - 2026-09-09

### Performance
- Push catalog browse filter/sort/page to catalog-api



## 0.49.2 - 2026-09-09

### Performance
- Parallelize volume detail fetches and drop duplicate calls
- Fetch volume credits and reviews from scoped catalog-api routes



## 0.49.1 - 2026-09-08

### Fixed
- Evict contributions cache after applied volume edit



## 0.49.0 - 2026-09-08

### Added
- Link volume detail System entries to game-systems-web



## 0.48.0 - 2026-09-06

### Added
- Locale-aware grouping for user-facing counts
- Wire tag cloud to catalog-api volume-tags endpoint


### Fixed
- Tag cloud via volume-tags endpoint and server-side filter params



## 0.47.3 - 2026-09-05

### Fixed
- Bump ExternalSecret refreshInterval to 12h to cut Akeyless auth pressure
- Stop fetching every volume for the landing page tag cloud



## 0.47.2 - 2026-09-04

### Fixed
- Human-friendly labels for DTRPG-imported property keys



## 0.47.1 - 2026-09-04

### Fixed
- Hide entity-create popups until opened



## 0.47.0 - 2026-09-02

### Added
- Render system names from denormalized systemTitles



## 0.46.0 - 2026-09-02

### Added
- Rich tooltips for soft-delete and version-state controls (#207)


## 0.45.0 - 2026-09-01

### Added
- Group volume detail credits by person (#202)



## 0.44.3 - 2026-08-29


## 0.44.3 - 2026-08-29

### Fixed
- Drop redundant onload hack, reveal avatar fallback on image error



## 0.44.2 - 2026-08-28

### Changed
- Update game-systems-api URL and env var


### Fixed
- Locale strings for shelf/library/game-room
- Update name
- Align app-switcher destinations with the shared spec



## 0.44.1 - 2026-08-28

### Fixed
- Point Profile link at users-web's real profile route



## 0.44.0 - 2026-08-27

### Added
- Add inline entity creation popup to volume edit page


### Changed
- Rename shelf-api references to game-room-api


### Fixed
- Use icon buttons for publisher edit/delete actions



## 0.43.0 - 2026-08-24

### Added
- Add tag cloud display and refactor tab labels
- Link credit persons to their records and flow credits into columns



## 0.42.0 - 2026-08-24

### Added
- Add tabbed content area to volume detail page


### Fixed
- Keep side-by-side association layout for header system/license sections



## 0.41.0 - 2026-08-24

### Added
- Show contribution count on person browse cards


### Fixed
- Lay out system/publisher/studio/license sections horizontally
- Render volumes/browse after the template path move



## 0.40.0 - 2026-08-23

### Added
- Add tag editing to the volume edit page



## 0.39.0 - 2026-08-23

### Added
- Extract user-facing strings into locale resources


### Fixed
- Use singular role attribute from SDK



## 0.38.0 - 2026-08-23

### Added
- Structured entry/exit and decision-point logging across volume edit flow


### Fixed
- Fetch volume detail by id instead of walking the full collection



## 0.37.2 - 2026-08-22

### Fixed
- Deduplicate volume tests left in both AppTests.swift and VolumesTests.swift
- Add error reason for missing volume ID
- Add some logging
- Log and Sentry-report swallowed finalize-session failures
- Show a human-friendly banner when finalize fails


## 0.37.1 - 2026-08-21

### Fixed
- Recolor delete/restore icons via CSS mask, not filter
- Update template names for volumes/ leaf path rename
- Leaf paths in tests



## 0.37.0 - 2026-08-21

### Added
- Add real pagination controls, fix the underlying page-cap bug



## 0.36.0 - 2026-08-21

### Added
- Fall back to a placeholder image, not text, when a volume has no cover


### Fixed
- Edit/Delete as icon buttons in the header, not stacked text buttons
- Correct icon paths, add destructive styling to Delete/Restore
- Fix broken delete/restore icons, add destructive styling
- Contributor dialog - plus icon for Add, move Close to panel header



## 0.35.1 - 2026-08-21

### Fixed
- Fail open when /systems is unavailable



## 0.35.0 - 2026-08-21

### Added
- Add deed/legal-code preview toggle, default deed open


### Fixed
- Add missing catalog-web-health-token Password generator
- Fix cpu resource limit quantity that never matched ArgoCD's applied manifest
- Remove implicit whitespace above the Deed/Legal code toggle



## 0.34.0 - 2026-08-20

### Added
- Make each summary tile clickable to its browse page
- Add web-misc secret to deployment and dev overlay
- Rename Volumes to Contributed to, show role per volume
- Add Volumes picker to the edit page


### Fixed
- Align title with cover top, Properties Add buttons as icons
- Volumes sits beside form fields, not below them
- Back links say where they go, not generic 'Back'



## 0.33.0 - 2026-08-20

### Added
- Admin-only delete/restore UI, reference-degradation labeling



## 0.32.0 - 2026-08-20

### Added
- Tags autocomplete picker, wider edit form
- Add volume-association picker to studio edit page
- Add game system association to volume edit page
- Bulk-add persons page and API client, gated to editor/admin
- Wire bulk-add button and post-submit result banner


### Fixed
- Prefix tag-cloud links with basePath
- Show credit person name before contribution type
- Render submitter/reviewer sub as a readable label
- Open Deed by default, only divider Deed from Legal code
- Put Add-X button on the same row as search/sort
- Invalidate entity list-cache on create/edit
- Update license-edit and version-detail tests for prior commits
- Contributor dialog layout, icon buttons, and type pre-fill
- Invalidate the volumes list cache after a live edit
- Merge browse links into hero row, 3-col responsive stat grid
- Rename bulk_created/bulk_failed/bulk_errors query fields to camelCase



## 0.31.0 - 2026-08-19

### Added
- Per-entity-type summary cards, replacing the volumes grid



## 0.30.0 - 2026-08-19

### Added
- Add app switcher grid next to avatar menu



## 0.29.0 - 2026-08-19


## 0.29.0 - 2026-08-19

### Added
- Add create-new forms for publisher/studio/license/person
- Edit tags and associated volumes from the license edit page



## 0.28.0 - 2026-08-19

### Added
- Wire up the real catalog stats endpoint
- Render volume description as Markdown, bound its height, restyle header actions


### Fixed
- Remove extra blank space above/below license text
- Raise body-size limit past 16kb, route 413 to the branded error page
- Route 409 Conflict to the branded error page too



## 0.27.0 - 2026-08-19

### Added
- Store format as a property, normalize keys, localize/humanize display



## 0.26.1 - 2026-08-19

### Fixed
- Lingo localizationsDir path, sample button layout, form actions, contributor add-flow
- Properties row layout, section spacing dividers
- Move notes field to the bottom, above save/discard
- Tint field edit-trigger buttons in the accent color



## 0.26.0 - 2026-08-18

### Added
- Add publisher volume-count label, share Lingo helper across browse pages


### Fixed
- Cover image, title field, tag pickers, chip remove, styling
- Version history was silently swallowing fetch failures as empty
- Show deed/legal_code, textarea + select field kinds, lowercase footer
- Shorten license edit test name to satisfy swift-format line length



## 0.25.0 - 2026-08-18


## 0.25.0 - 2026-08-18

### Added
- Add name sort order control next to search



## 0.24.0 - 2026-08-18

### Added
- Redesign license detail page layout



## 0.23.1 - 2026-08-18

### Fixed
- Volume typeahead broken by HTML-escaped JSON; redesign edit page controls



## 0.23.0 - 2026-08-18

### Added
- Version-history UI and review rewire for all entity types, remove proposed_changes
- Version-history UI and review rewire for all entity types


### Fixed
- Bump catalog-api-client.swift constraint to from: 0.1.0
- Wire up Vapor's TracingMiddleware



## 0.22.0 - 2026-08-17

### Added
- Add logging to EditSessionStore operations


### Changed
- Move log inside span for better tracing



## 0.21.0 - 2026-08-16

### Added
- Add volume title as alt text for cover images and remove svg extension from cover asset path



## 0.20.1 - 2026-08-16

### Fixed
- Update Swift version in release workflow


## 0.20.0 - 2026-08-16

### Added
- Add spans to volume controller endpoints
- Add distributed tracing spans to catalog controllers
- Add tracing everywhere
- More tracing
- Add tracing to SDK
- Add tracing to middlewares


### Changed
- Move AppPaths to Miscellaneous directory
- Reorder imports to follow convention


### Fixed
- Remove unnecessary try
- Try to make the build work, update Swift version
- Put the candle back



## 0.19.0 - 2026-08-15

### Added
- Add logging and mark volume fetch as TODO


### Fixed
- Use sharedURL for theme.css path



## 0.18.0 - 2026-08-15

### Added
- Add assetsURL for catalog assets and update sharedURL comment
- Add lastUpdated display to home page


### Changed
- Split shared assets URL into shared and assets URLs
- Split CatalogEntitiesController into per-entity controllers and view models
- More reorganization



## 0.17.0 - 2026-08-14

### Added
- Route generic error status codes to shared-web


### Fixed
- Decode the shared session's expiry as RFC 3339



## 0.16.0 - 2026-08-14

### Added
- Add volume version-history and single-version views



## 0.15.0 - 2026-08-13

### Added
- Fluid inline editing for title/description/notes/cover
- Session-backed volume editing (durable-volume-editing)
- Publisher/studio linking on the volume edit page
- Contributor linking on the volume edit page
- Properties table on the volume detail and edit pages
- Format selector on the volume edit page
- Sample pages on the volume detail and edit pages


### Fixed
- Drop live-Redis round-trip tests, CI has no Redis service



## 0.14.0 - 2026-08-12

### Added
- Add browse/detail/edit pages for publishers, studios, persons, licenses



## 0.13.0 - 2026-08-12

### Added
- Report build version on /status/ping



## 0.12.1 - 2026-08-12

### Fixed
- Stop conflicts banner from showing with no conflicts
- Pass return_to on logout link



## 0.12.0 - 2026-08-12

### Added
- Add cover-upload control to the volume detail page


### Fixed
- Fail open when fetching pending proposed changes



## 0.11.0 - 2026-08-11

### Added
- Add cover-upload control to the volume detail page



## 0.10.0 - 2026-08-11

### Added
- Honor shared session expiry field



## 0.9.0 - 2026-08-11

### Added
- Add edit action and proposed-change review UI


### Fixed
- Match avatar badge accent color to main-web



## 0.8.1 - 2026-08-09

### Fixed
- Update shared static asset paths for assets-web's css/img/js reorg



## 0.8.0 - 2026-08-08

### Added
- Always show avatar menu with theme selector in catalog-web
- Color Log Out with the danger/critical color
- Render volume covers and structured detail metadata


### Fixed
- Hide the fallback letter once the Gravatar image loads
- Hide the fallback text once a cover image loads



## 0.7.0 - 2026-08-08

### Added
- Render a Gravatar image in the avatar circle



## 0.6.0 - 2026-08-05

### Added
- Swap nav logo for theme-aware SVGs


### Fixed
- Respect the shared dark theme
- Bump builder image to swift:6.2-jammy



## 0.5.0 - 2026-08-04

### Added
- Adopt admin-api-client.swift for maintenance mode
- Replace plain-text user identity with the shared avatar menu


### Changed
- Adopt catalog-api-client.swift SDK, drop in-tree JSON:API client


### Fixed
- Await the EventLoopFuture from encodeResponse correctly
- Authenticate to the shared session Redis



## 0.4.3 - 2026-08-01


## 0.4.2 - 2026-08-01

### Fixed
- Drop dead COPY of removed Public/ directory (#33)



## 0.4.1 - 2026-08-01

### Fixed
- Point shared session Redis at the correct host/DB (#31)



## 0.4.0 - 2026-08-01

### Added
- Add AdminClient for banner message integration (#25)
- Add overlays/local for the shared Tailscale front door (#26)
- Add build hash display in footer (#28)
- Migrate to auth-web's shared session


### Documentation
- Update Branding assets section for shared static assets (#14)
- Add full badge row to README (CI, coverage, and the rest) (#23)
- Fix coverage badge URL to point at GitHub Pages (#24)


### Fixed
- Application name
- Remove HPA and PDB from dev overlay
- Remove ExternalDNS annotations from dev Ingress (#20)



## Unreleased

### Changed
- Migrated to the platform's shared suite-wide login: removed this app's own Auth0
  Authorization Code flow (`AuthController`, `Auth0Config`, `ResilientRedisSessionDriver`, the
  `/login` page) and its unverified local ID-token decode. `auth-web` is now the sole login
  owner; this app only reads the shared session it establishes (read-only Redis connection,
  fails open on any error).

## 0.3.0 - 2026-07-26

### Added
- Reference shared static assets from assets-web (#10)


### Fixed
- Point OTLP tracing endpoint at Tempo, not dead jaeger-collector



## 0.2.0 - 2026-07-25

### Added
- Point nav logo at the SweetRPG root site, not this app's home


### Fixed
- Auth info



## 0.1.3 - 2026-07-25

### Fixed
- Double v prefix in footer version, port Broadsheet's Source Serif 4



## 0.1.2 - 2026-07-25

### Fixed
- Drop erroneous /0 prefix from in-cluster catalog-api URL
- Serve Public/ static assets via FileMiddleware



## 0.1.1 - 2026-07-25

### Fixed
- Path to cache secrets
- Degrade gracefully when Redis is unavailable



## 0.1.0 - 2026-07-25

### Added
- Scaffold Vapor server-rendered frontend for the Catalog domain
- Add Prometheus metrics, JSON logging, tracing, and Sentry reporting


## Unreleased

### Added
- Initial scaffold: Vapor/Leaf server-rendered frontend for the Catalog domain (Home, Browse, Volume Detail, My Shelves), Auth0 login flow, Redis-backed caching and sessions, CORS/rate-limit middleware, Docker image build, and Kubernetes manifests.
