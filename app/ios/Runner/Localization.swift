import Foundation

/// Resolve the app's bundled strings even when a VoIP push arrives before Flutter starts.
/// Arguments are strings so the catalog can reorder them using positional %@ placeholders.
func localized(_ key: String, _ arguments: String...) -> String {
  let text = Bundle.main.localizedString(forKey: key, value: nil, table: nil)
  return arguments.isEmpty ? text : String(format: text, arguments: arguments)
}
