import Foundation

/// Strips wrapping the model sometimes adds around an otherwise correct answer:
/// the `<<<`/`>>>` markers from the request, or quotes around the whole text.
///
/// Only wrapping that the source did not have is removed, so a text that really
/// starts with a quote keeps it.
enum ResponseCleanup {

    static func clean(_ response: String, source: String) -> String {
        var text = response
        let sourceTrimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)

        if !sourceTrimmed.hasPrefix("<<<") {
            text = dropLeadingLine(text, equalTo: "<<<")
        }
        if !sourceTrimmed.hasSuffix(">>>") {
            text = dropTrailingLine(text, equalTo: ">>>")
        }

        for (open, close) in [("\"", "\""), ("„", "“"), ("“", "”"), ("«", "»"), ("»", "«")] {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 2, trimmed.hasPrefix(open), trimmed.hasSuffix(close),
                  !sourceTrimmed.hasPrefix(open), !sourceTrimmed.hasSuffix(close) else { continue }
            text = String(trimmed.dropFirst(open.count).dropLast(close.count))
            break
        }
        return text
    }

    private static func dropLeadingLine(_ text: String, equalTo marker: String) -> String {
        let trimmed = text.drop(while: { $0.isWhitespace })
        guard trimmed.hasPrefix(marker) else { return text }
        let rest = trimmed.dropFirst(marker.count)
        guard rest.isEmpty || rest.first == "\n" else { return text }
        return String(rest.dropFirst())
    }

    private static func dropTrailingLine(_ text: String, equalTo marker: String) -> String {
        let trimmed = text.trimmingTrailingWhitespace()
        guard trimmed.hasSuffix(marker) else { return text }
        let rest = trimmed.dropLast(marker.count)
        guard rest.isEmpty || rest.last == "\n" else { return text }
        return String(rest.dropLast())
    }
}
