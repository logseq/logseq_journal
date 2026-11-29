import Foundation
import JavaScriptCore
import SwiftUI

/// Runs the bundled grammars off the main actor and returns native text.
actor JournalCodeHighlight {
  static let shared = JournalCodeHighlight()

  struct Request: Hashable {
    let code: String
    let language: String
    let dark: Bool
  }

  private lazy var context: JSContext? = {
    guard let resources = Bundle.main.resourceURL, let context = JSContext() else { return nil }
    // SwiftPM nests these resources in its own bundle. The Xcode target copies them directly.
    let direct = resources.appendingPathComponent("HighlightJS", isDirectory: true)
    let directory = FileManager.default.fileExists(atPath: direct.path) ? direct :
      resources.appendingPathComponent("JournalApp_JournalApp.bundle", isDirectory: true)
        .appendingPathComponent("HighlightJS", isDirectory: true)
    for name in ["highlight.min", "clojure.min", "ocaml.min"] {
      let url = directory.appendingPathComponent(name).appendingPathExtension("js")
      guard let script = try? String(contentsOf: url, encoding: .utf8) else { return nil }
      context.evaluateScript(script, withSourceURL: url)
      guard context.exception == nil else { return nil }
    }
    return context
  }()

  func highlight(_ request: Request) -> AttributedString? {
    // Keep a single very large block from delaying other cards' highlighting.
    guard !Task.isCancelled, request.code.utf8.count <= 128 * 1024 else { return nil }
    let language = Self.grammar(for: request.language)
    guard !language.isEmpty, let highlighter = context?.objectForKeyedSubscript("hljs"),
          highlighter.invokeMethod("getLanguage", withArguments: [language])?.isObject == true,
          let html = highlighter.invokeMethod(
            "highlight", withArguments: [request.code, ["language": language]]
          )?.objectForKeyedSubscript("value"),
          html.isString, let markup = html.toString() else { return nil }

    // Highlight.js escapes source text and emits spans. Map their scopes to Color attributes.
    let parser = XMLParser(data: Data("<code>\(markup)</code>".utf8))
    let spans = HighlightSpans(dark: request.dark)
    parser.delegate = spans
    guard parser.parse(), String(spans.text.characters).utf8.elementsEqual(request.code.utf8) else {
      return nil
    }
    return spans.text
  }

  private static func grammar(for language: String) -> String {
    switch language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case "clojurescript", "cljs", "cljc", "edn": "clojure"
    case "github flavored markdown": "markdown"
    case "json-ld": "json"
    case "mariadb sql", "ms sql", "mysql", "plsql", "postgresql", "sqlite": "sql"
    case "objective-c": "objectivec"
    case "shell": "bash"
    case "typescript-jsx", "tsx": "typescript"
    case "vb.net": "vbnet"
    case "webassembly": "wasm"
    case let language: language
    }
  }
}

private final class HighlightSpans: NSObject, XMLParserDelegate {
  private let dark: Bool
  private var colors: [Color?] = []
  private(set) var text = AttributedString()

  init(dark: Bool) {
    self.dark = dark
  }

  func parser(_ parser: XMLParser, didStartElement elementName: String,
              namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
    let scope = attributes["class"]?.split(separator: " ").first
    colors.append(color(for: scope) ?? colors.last ?? nil)
  }

  func parser(_ parser: XMLParser, didEndElement elementName: String,
              namespaceURI: String?, qualifiedName: String?) {
    colors.removeLast()
  }

  func parser(_ parser: XMLParser, foundCharacters string: String) {
    var fragment = AttributedString(string)
    fragment.foregroundColor = colors.last ?? nil
    text.append(fragment)
  }

  private func color(for scope: Substring?) -> Color? {
    let rgb: UInt32
    switch scope {
    case "hljs-comment", "hljs-quote":
      rgb = dark ? 0xA0A7B4 : 0x526173
    case "hljs-keyword", "hljs-selector-tag", "hljs-meta":
      rgb = dark ? 0xDBA8F0 : 0x8B1874
    case "hljs-string", "hljs-regexp", "hljs-symbol":
      rgb = dark ? 0xFFAB93 : 0x9D2424
    case "hljs-number", "hljs-literal":
      rgb = dark ? 0xB8BAFF : 0x4336A2
    case "hljs-title", "hljs-type", "hljs-built_in", "hljs-name", "hljs-attr", "hljs-attribute":
      rgb = dark ? 0x83D6D0 : 0x006561
    default:
      return nil
    }
    return Color(
      red: Double((rgb >> 16) & 0xFF) / 255,
      green: Double((rgb >> 8) & 0xFF) / 255,
      blue: Double(rgb & 0xFF) / 255
    )
  }
}
