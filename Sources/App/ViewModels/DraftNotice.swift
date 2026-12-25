import Foundation
import Vapor

/// The expiry notice for a submitter's volume draft (add-web-volume-submission, task 3.4e). It
/// shows when a live draft has 7 days or fewer left (stronger at 1 day or fewer), and for 30
/// days after one has expired.
struct LeafDraftNotice: Content {
  let message: String
  /// `warning` for a live draft close to expiring, `info` for one that already expired.
  let level: String
  let expired: Bool
  /// The draft's saved content is gone: the buttons are Start again and Discard, not Continue.
  var lost = false
  let continueURL: String
  let keepURL: String
  let keepLabel: String
  let discardURL: String
  let discardLabel: String
  let dialogID: String
  /// Where the buttons return to: the page the notice was shown on.
  let returnTo: String
}

enum DraftNoticeRules {
  /// A live draft shows a notice when it has this many days left or fewer.
  static let warnDays = 7
  /// Whole days or fewer left is the stronger wording.
  static let urgentDays = 1

  /// `expiresAt` as RFC 3339, with or without fractional seconds.
  static func date(_ raw: String) -> Date? {
    let plain = ISO8601DateFormatter()
    let fractional = ISO8601DateFormatter()
    fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return plain.date(from: raw) ?? fractional.date(from: raw)
  }

  /// UTC calendar date, since no time zone is stored for the user.
  static func dayLabel(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "UTC")
    formatter.dateFormat = "yyyy-MM-dd"
    return formatter.string(from: date) + " UTC"
  }

  /// Whole days left, rounded up: 0 when expired, 1 for anything under a day.
  static func daysLeft(until expires: Date, now: Date) -> Int {
    max(0, Int(((expires.timeIntervalSince(now)) / 86_400).rounded(.up)))
  }
}

/// The notice for a draft list, or `nil` when nothing is due: a live draft that is due wins over
/// an expired one, and a draft with plenty of time left shows nothing. Opening the page never
/// extends anything.
func buildDraftNotice(
  drafts: [VolumeDraft], now: Date, table: [String: String], basePath: String, returnTo: String,
  keepDays: Int, lost: Set<String> = []
) -> LeafDraftNotice? {
  func text(_ key: String, _ fallback: String, _ values: [String: String] = [:]) -> String {
    filled(table["draft_notice.\(key)"] ?? fallback, values)
  }
  func notice(for draft: VolumeDraft, expires: Date, expired: Bool, message: String)
    -> LeafDraftNotice
  {
    let id = draft.id
    return LeafDraftNotice(
      message: message, level: expired ? "info" : "warning", expired: expired,
      continueURL: draft.recordId == newVolumeRecordID
        ? "\(basePath)/volumes/new" : "\(basePath)/volumes/\(draft.recordId)/edit",
      keepURL: "\(basePath)/my-submissions/drafts/\(id)/keep",
      keepLabel: text("keep", "Keep for {days} more days", ["days": "\(keepDays)"]),
      discardURL: "\(basePath)/my-submissions/drafts/\(id)/discard",
      discardLabel: expired ? text("dismiss", "Dismiss") : text("discard", "Discard draft"),
      dialogID: "draft-notice-\(id)", returnTo: returnTo)
  }
  if let gone = drafts.first(where: { lost.contains($0.id) }) {
    var lostNotice = notice(
      for: gone, expires: DraftNoticeRules.date(gone.expiresAt) ?? now, expired: false,
      message: text("lost", "Your draft was lost. Its saved changes are gone."))
    lostNotice.lost = true
    return lostNotice
  }
  let dated = drafts.compactMap { draft in
    DraftNoticeRules.date(draft.expiresAt).map { (draft: draft, expires: $0) }
  }
  let live =
    dated.filter { !$0.draft.expired && $0.expires > now }
    .sorted { $0.expires < $1.expires }
  if let soonest = live.first {
    let days = DraftNoticeRules.daysLeft(until: soonest.expires, now: now)
    if days <= DraftNoticeRules.warnDays {
      let key = days <= DraftNoticeRules.urgentDays ? "expires_soon" : "expires"
      let message = text(
        key,
        days <= DraftNoticeRules.urgentDays
          ? "Your draft expires within a day, on {date}. Keep it or it will be lost."
          : "Your draft expires in {days} days, on {date}.",
        ["days": "\(days)", "date": DraftNoticeRules.dayLabel(soonest.expires)])
      return notice(for: soonest.draft, expires: soonest.expires, expired: false, message: message)
    }
  }
  let expired =
    dated.filter { $0.draft.expired || $0.expires <= now }
    .sorted { $0.expires > $1.expires }
  if let latest = expired.first {
    let message = text(
      "expired", "Your draft expired on {date}. Its saved changes are gone.",
      ["date": DraftNoticeRules.dayLabel(latest.expires)])
    return notice(for: latest.draft, expires: latest.expires, expired: true, message: message)
  }
  return nil
}
