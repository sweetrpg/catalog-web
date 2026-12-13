import Testing

@testable import App

@Suite("Same-site redirect target")
struct SameSitePathTests {
  private let fallback = "/catalog/volumes/v1"

  @Test(
    "accepts same-site paths",
    arguments: ["/catalog/volumes/v1/edit", "/volumes/v1", "/a?b=c#d"])
  func accepts(path: String) {
    #expect(sameSitePath(path, fallback: fallback) == path)
  }

  @Test(
    "falls back for anything that can leave the site",
    arguments: [
      "https://evil.example/", "http://evil.example", "//evil.example", "/\\evil.example",
      "javascript:alert(1)", "evil.example", "", "/ok\r\nLocation: https://evil.example",
      "/tab\there",
    ])
  func rejects(path: String) {
    #expect(sameSitePath(path, fallback: fallback) == fallback)
  }
}
