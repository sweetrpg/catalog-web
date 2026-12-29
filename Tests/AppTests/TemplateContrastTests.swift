import Foundation
import Testing

@Suite("Template contrast")
struct TemplateContrastTests {
  @Test("no template mutes text with an opacity below 0.7, which falls under 4.5:1")
  func noLowOpacityText() throws {
    let views = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("Resources/Views")
    let files = try #require(
      FileManager.default.enumerator(at: views, includingPropertiesForKeys: nil))
    let low = try Regex(#"opacity:\s*0?\.[0-6]\d*"#)
    var offenders: [String] = []
    for case let url as URL in files where url.pathExtension == "leaf" {
      let text = try String(contentsOf: url, encoding: .utf8)
      if text.contains(low) { offenders.append(url.lastPathComponent) }
    }
    #expect(offenders.isEmpty, "low-opacity text in \(offenders)")
  }
}
