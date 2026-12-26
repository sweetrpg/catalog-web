import Foundation
import Tracing
import Vapor

/// The field list of each entry type a submitter can revise.
let reviseFieldSpecs: [String: [EntityFieldSpec]] = [
  "publisher": publisherFields, "studio": studioFields, "person": personFields,
  "license": licenseFields,
]

struct ReviseContext: Content {
  let typeLabel: String
  let versionLabel: String
  let feedback: String
  let hasFeedback: Bool
  let fields: [LeafEntityFieldInput]
  let actionURL: String
  let backURL: String
  let errorMessage: String
  let hasError: Bool
  /// False when the version could not be read, so there is nothing to revise.
  let hasForm: Bool
  let user: LeafUser
  let meta: PageMeta
}

extension MySubmissionsController {
  /// The form that revises a returned entry and resubmits it with only the fields that changed.
  /// A refusal shows the form again as 422 with the submitter's values kept.
  func revise(_ req: Request, submitting: Bool) async throws -> Response {
    try await withSpan("my-submissions-revise") { _ in
      let meta = await PageMeta.make(req)
      guard let user = await resolveUser(req) else { return req.redirect(to: meta.loginURL) }
      guard canEdit(user.roles) else { throw Abort(.forbidden) }
      guard let type = req.parameters.get("type"), let specs = reviseFieldSpecs[type],
        let recordID = req.parameters.get("recordID"), isValidRecordID(recordID),
        let version = req.parameters.get("version", as: Int.self)
      else { throw Abort(.notFound) }
      let token = user.accessToken
      let limit = req.application.entityReviseTimeout
      let client = req.catalogAPI
      let table = I18n.table(for: req)
      var loadFailed = false
      var snapshot: EntityVersionSnapshot?
      if let read = await withTimeout(
        limit,
        {
          try await client.fetchEntityVersionValues(
            type: type, id: recordID, version: version, token: token)
        })
      {
        snapshot = read
      } else {
        loadFailed = true
      }
      // Reviewers can read every version, so the page is the owner's alone; anything else is
      // as missing as an absent version.
      if !loadFailed {
        // `submittedBy` is the canonical user ID, not the Auth0 subject.
        let owner = await req.canonicalUserID(for: user)
        guard let found = snapshot, found.submittedBy == owner, found.state == "returned"
        else { throw Abort(.notFound) }
      }
      let current = snapshot?.values ?? [:]

      var values = current
      var failure: WithdrawFailure? = loadFailed ? .outcomeUnknown : nil
      if submitting, !loadFailed {
        guard let form = try? req.content.decode([String: String].self) else {
          return try await renderRevise(
            req, context: (type, specs, recordID, version), values: current,
            failure: .invalidRequest,
            comment: "", user: user, meta: meta, table: table, loadFailed: false)
        }
        let known = Set(specs.map(\.key))
        values = current.merging(form.filter { known.contains($0.key) }) { $1 }
        let changes = values.filter { current[$0.key] != $0.value }
        let outcome =
          await withTimeout(withdrawTimeout) {
            try await client.submissionAction(
              .resubmit, type: type, recordID: recordID, version: version, token: token,
              changes: changes)
          } ?? .failed(.outcomeUnknown)
        switch outcome {
        case .signInRequired: return req.redirect(to: meta.loginURL)
        case .done:
          await client.forgetReviewQueueTotals(reviewer: user.sub)
          return req.redirect(to: "\(req.basePath)/my-submissions?type=\(type)")
        case .failed(let reason):
          failure = reason == .stateChanged ? .alreadyResubmitted : reason
        }
      }

      var comment = ""
      if !loadFailed,
        case .outcome(let result)? = await withTimeout(
          limit,
          {
            try await client.loadSubmissionOutcome(
              type: type, recordID: recordID, version: version, token: token)
          })
      {
        comment = result.comment ?? ""
      }
      return try await renderRevise(
        req, context: (type, specs, recordID, version), values: values, failure: failure,
        comment: comment, user: user, meta: meta, table: table, loadFailed: loadFailed)
    }
  }

  private func renderRevise(
    _ req: Request, context ids: (type: String, specs: [EntityFieldSpec], id: String, version: Int),
    values: [String: String], failure: WithdrawFailure?, comment: String, user: SessionUser,
    meta: PageMeta, table: [String: String], loadFailed: Bool
  ) async throws -> Response {
    let edit = makeEditContext(
      id: ids.id, basePath: "", fields: ids.specs, values: values, user: user, meta: meta)
    let context = ReviseContext(
      typeLabel: table["review_queue.type_\(ids.type)"] ?? ids.type,
      versionLabel: filled(
        table["combined_review.version_label"] ?? "Version {version}",
        ["version": "\(ids.version)"]),
      feedback: comment, hasFeedback: !comment.isEmpty,
      fields: keepingStoredChoices(edit.fields),
      actionURL: "\(req.basePath)/my-submissions/\(ids.type)/\(ids.id)/\(ids.version)/revise",
      backURL: "\(req.basePath)/my-submissions?type=\(ids.type)",
      errorMessage: failure.flatMap { table[$0.messageKey] } ?? "", hasError: failure != nil,
      hasForm: !loadFailed, user: LeafUser(user), meta: meta)
    let response = try await req.view.render("my-submission-revise", context)
      .encodeResponse(for: req)
    response.status = failure?.httpStatus ?? .ok
    return response
  }
}

/// A select whose stored value is not among its options would show the first option, and the
/// submit would then send a change the submitter never made. The stored value is added and kept.
func keepingStoredChoices(_ fields: [LeafEntityFieldInput]) -> [LeafEntityFieldInput] {
  fields.map { field in
    guard field.isSelect, !field.selectOptions.contains(where: { $0.isSelected }) else {
      return field
    }
    return LeafEntityFieldInput(
      key: field.key, label: field.label, value: field.value, isTextarea: false, isSelect: true,
      selectOptions: [LeafSelectOption(value: field.value, isSelected: true)]
        + field.selectOptions)
  }
}

private struct EntityReviseTimeoutKey: StorageKey {
  typealias Value = Duration
}

extension Application {
  /// How long the revise page waits to read a version or its outcome. A test raises it so a slow
  /// runner doesn't flip the result.
  var entityReviseTimeout: Duration {
    get { storage[EntityReviseTimeoutKey.self] ?? .seconds(5) }
    set { storage[EntityReviseTimeoutKey.self] = newValue }
  }
}
