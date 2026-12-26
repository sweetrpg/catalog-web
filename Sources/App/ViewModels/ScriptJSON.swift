import Foundation

/// JSON for a `<script type="application/json">` block or an inline script, printed with
/// `#unsafeHTML`. `<`, `>`, and `&` become `<`, `>`, and `&`, so no name can hold
/// `</script>` or `<!--<script>`: the second one puts the HTML tokenizer in its double-escaped
/// state, where the closing `</script>` is swallowed and the rest of the page is script text.
/// `JSON.parse` reads the escapes back as the original characters. An encode failure gives `[]`.
func jsonForScript<T: Encodable>(_ value: T) -> String {
  guard let data = try? JSONEncoder().encode(value), let json = String(data: data, encoding: .utf8)
  else { return "[]" }
  return
    json
    .replacingOccurrences(of: "<", with: "\\u003c")
    .replacingOccurrences(of: ">", with: "\\u003e")
    .replacingOccurrences(of: "&", with: "\\u0026")
}
