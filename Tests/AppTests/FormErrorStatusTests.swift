import Testing

@testable import App

@Suite("Form error status")
struct FormErrorStatusTests {
  @Test("the status for re-rendered forms and script-readable errors passes the ingress")
  func statusPassesTheIngress() {
    #expect(!ingressInterceptedStatuses.contains(formErrorStatus.code))
  }
}
