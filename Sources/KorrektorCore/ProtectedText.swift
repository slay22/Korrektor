import Foundation

/// Spans the model must never edit — URLs, e-mail addresses, inline and fenced
/// code — are swapped for numbered tokens before a section is sent and put back
/// afterwards.
///
/// The prompt alone does not hold: the model "fixed" `git comit` and
/// exmaple.com/teh-page although it is told to leave code and URLs alone. In
/// editorial text a silently changed address is a factual error, so these spans
/// never reach the model at all.
enum ProtectedText {

    struct Protected: Equatable {
        var segments: [Segment]
        /// Original text of token n is `originals[n - 1]`.
        var originals: [String]
    }

    static func token(_ number: Int) -> String { "⟦\(number)⟧" }

    /// Numbers tokens across the whole chunk so one restore covers the answer.
    static func protect(_ segments: [Segment]) -> Protected {
        // A text that already contains the token brackets would be ambiguous on
        // the way back; such (rare) texts are sent unprotected.
        guard !segments.contains(where: { $0.body.contains("⟦") || $0.body.contains("⟧") }) else {
            return Protected(segments: segments, originals: [])
        }

        var originals: [String] = []
        let protected = segments.map { segment in
            var body = ""
            var cursor = segment.body.startIndex
            for range in spans(in: segment.body) {
                body += segment.body[cursor..<range.lowerBound]
                originals.append(String(segment.body[range]))
                body += token(originals.count)
                cursor = range.upperBound
            }
            body += segment.body[cursor...]
            return Segment(body: body, separator: segment.separator)
        }
        return Protected(segments: protected, originals: originals)
    }

    /// Puts the originals back. Returns nil when the model lost, duplicated or
    /// invented a token — the caller then must not trust this answer.
    static func restore(_ text: String, originals: [String]) -> String? {
        guard !originals.isEmpty else { return text }

        var result = text
        for (index, original) in originals.enumerated() {
            let token = token(index + 1)
            guard result.components(separatedBy: token).count == 2 else { return nil }
            result = result.replacingOccurrences(of: token, with: original)
        }
        // Originals never contain the brackets (see `protect`), so anything left
        // is a token the model made up.
        guard !result.contains("⟦"), !result.contains("⟧") else { return nil }
        return result
    }

    /// Non-overlapping ranges to protect, in order.
    static func spans(in text: String) -> [Range<String.Index>] {
        var candidates: [Range<String.Index>] = []

        // Fenced blocks first so their backticks are not read as inline code.
        for pattern in [#"```[\s\S]*?```"#, #"`[^`\n]+`"#] {
            if let regex = try? Regex(pattern) {
                candidates += text.ranges(of: regex)
            }
        }

        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            let nsRange = NSRange(text.startIndex..., in: text)
            for match in detector.matches(in: text, range: nsRange) {
                guard let range = Range(match.range, in: text) else { continue }
                if isUnambiguousLink(String(text[range]), url: match.url) {
                    candidates.append(range)
                }
            }
        }

        var result: [Range<String.Index>] = []
        for range in candidates.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = result.last, range.lowerBound < last.upperBound { continue }
            result.append(range)
        }
        return result
    }

    /// The link detector also accepts bare "word.tld", which in running text is
    /// often a missing space after a full stop ("geht.Es"). Only spans that are
    /// clearly addresses are protected, so those typos still get fixed.
    private static func isUnambiguousLink(_ text: String, url: URL?) -> Bool {
        if url?.scheme == "mailto" { return text.contains("@") }
        let lowered = text.lowercased()
        return lowered.contains("://") || lowered.hasPrefix("www.") || text.contains("/")
    }
}
