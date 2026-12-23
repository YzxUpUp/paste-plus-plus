import Foundation

struct PreviewMatches: Sendable {
    let ranges: [NSRange]

    init(_ text: String, tokens: [String]) {
        let string = text as NSString
        var hits = [NSRange]()
        for token in Set(tokens) where !token.isEmpty {
            var start = 0
            while start < string.length && !Task.isCancelled {
                let range = string.range(of: token, options: .caseInsensitive,
                    range: NSRange(location: start, length: string.length - start))
                guard range.length > 0 else { break }
                hits.append(range)
                start = NSMaxRange(range)
            }
        }
        if tokens.count > 1 {
            hits.sort { $0.location == $1.location ? $0.length > $1.length : $0.location < $1.location }
        }
        ranges = hits
    }

    func excerpt(_ text: String, index: Int, limit: Int) -> (String, NSRange?) {
        let match = ranges.indices.contains(index) ? ranges[index] : nil
        let string = text as NSString
        guard string.length > limit else { return (text, match) }
        let length = max(limit, match?.length ?? 0)
        let start = min(string.length - length, max(0, (match?.location ?? 0) - (length - (match?.length ?? 0)) / 3))
        let range = string.rangeOfComposedCharacterSequences(for: NSRange(location: start, length: length))
        let prefix = range.location == 0 ? "" : "…\n"
        let suffix = NSMaxRange(range) == string.length ? "" : "\n…"
        let local = match.map { NSRange(location: $0.location - range.location + prefix.utf16.count, length: $0.length) }
        return (prefix + string.substring(with: range) + suffix, local)
    }
}
