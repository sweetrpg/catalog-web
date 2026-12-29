import Foundation
import Testing
import VaporTesting

@testable import App

@Suite("Submitter wording")
struct SubmitterWordingTests {
  @Test("a _submitter entry replaces its base key and the base keys stay otherwise")
  func overlay() {
    let table = [
      "volumes.add": "Add volume", "volumes.add_submitter": "Submit volume",
      "volumes.title": "Volumes",
    ]
    let result = I18n.withSubmitterWording(table)
    #expect(result["volumes.add"] == "Submit volume")
    #expect(result["volumes.title"] == "Volumes")
  }

  @Test("every _submitter key in en.json has a base key it replaces")
  func submitterKeysHaveBases() throws {
    I18n.ensureLoaded()
    let table = I18n.tables["en"] ?? [:]
    let submitterKeys = table.keys.filter { $0.hasSuffix("_submitter") }
    #expect(submitterKeys.count >= 8)
    for key in submitterKeys {
      #expect(table[String(key.dropLast("_submitter".count))] != nil, "\(key) has no base key")
    }
  }

  @Test("the volume add wording becomes Submit volume for a submitter and stays for a reviewer")
  func volumeWording() {
    I18n.ensureLoaded()
    let table = I18n.tables["en"] ?? [:]
    #expect(I18n.withSubmitterWording(table)["volumes.add"] == "Submit volume")
    #expect(I18n.withSubmitterWording(table)["volume_new.heading"] == "Submit volume")
    #expect(I18n.withSubmitterWording(table)["volume_new.submit"] == "Submit volume")
    #expect(table["volumes.add"] == "Add volume")
  }
}
