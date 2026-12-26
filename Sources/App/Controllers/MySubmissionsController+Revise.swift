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
      guard
        let current = try await req.catalogAPI.fetchEntityVersionValues(
          type: type, id: recordID, version: version, token: token)
      else { throw Abort(.notFound) }

      var values = current
      var failure: WithdrawFailure?
      if submitting {
        let form = (try? req.content.decode([String: String].self)) ?? [:]
        let known = Set(specs.map(\.key))
        values = current.merging(form.filter { known.contains($0.key) }) { $1 }
        let changes = values.filter { current[$0.key] != $0.value }
        let outcome =
          await withTimeout(withdrawTimeout) {
            try await req.catalogAPI.submissionAction(
              .resubmit, type: type, recordID: recordID, version: version, token: token,
              changes: changes)
          } ?? .failed(.outcomeUnknown)
        switch outcome {
        case .signInRequired: return req.redirect(to: meta.loginURL)
        case .done:
          await req.catalogAPI.forgetReviewQueueTotals(reviewer: user.sub)
          return req.redirect(to: "\(req.basePath)/my-submissions?type=\(type)")
        case .failed(let reason):
          failure = reason == .stateChanged ? .alreadyResubmitted : reason
        }
      }

      let table = I18n.table(for: req)
      var comment = ""
      if case .outcome(let result)? = try? await req.catalogAPI.loadSubmissionOutcome(
        type: type, recordID: recordID, version: version, token: token)
      {
        comment = result.comment ?? ""
      }
      let edit = makeEditContext(
        id: recordID, basePath: "", fields: specs, values: values, user: user, meta: meta)
      let context = ReviseContext(
        typeLabel: table["review_queue.type_\(type)"] ?? type,
        versionLabel: filled(
          table["combined_review.version_label"] ?? "Version {version}",
          ["version": "\(version)"]),
        feedback: comment, hasFeedback: !comment.isEmpty, fields: edit.fields,
        actionURL: "\(req.basePath)/my-submissions/\(type)/\(recordID)/\(version)/revise",
        backURL: "\(req.basePath)/my-submissions?type=\(type)",
        errorMessage: failure.flatMap { table[$0.messageKey] } ?? "", hasError: failure != nil,
        user: LeafUser(user), meta: meta)
      let response = try await req.view.render("my-submission-revise", context)
        .encodeResponse(for: req)
      response.status = failure?.httpStatus ?? .ok
      return response
    }
  }
}
