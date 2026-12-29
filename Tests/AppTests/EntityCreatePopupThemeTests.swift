import Foundation
import Testing

@Suite("Entity-create popup theme")
struct EntityCreatePopupThemeTests {
  private func partial(_ name: String) throws -> String {
    let url = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("Resources/Views/partials/\(name).leaf")
    return try String(contentsOf: url, encoding: .utf8)
  }

  @Test("the popup takes its surface, overlay and buttons from the shared theme classes")
  func usesSharedClasses() throws {
    let markup = try partial("entity-create-popup")
    for name in [
      #"class="dialog-backdrop""#, #"class="dialog entity-create-dialog""#,
      #"class="dialog-title""#, #"class="dialog-actions""#, #"class="btn btn-secondary""#,
    ] {
      #expect(markup.contains(name), "missing \(name)")
    }
  }

  // The danger text pair has no shared token; every other color must come from the theme.
  @Test("the popup styles hardcode no color except the danger text pair")
  func noHardcodedColors() throws {
    let styles = try partial("entity-create-popup-styles")
    let color = try Regex(#"#[0-9a-fA-F]{3,8}\b|rgba?\(|hsla?\(|\bwhite\b|\bblack\b"#)
    let found = Set(styles.matches(of: color).map { String(styles[$0.range]) })
    #expect(found == ["#f5a3a3"], "hardcoded colors: \(found)")
  }

  @Test("no text in the popup styles is muted with opacity")
  func noOpacity() throws {
    #expect(!(try partial("entity-create-popup-styles")).contains("opacity"))
  }
}
