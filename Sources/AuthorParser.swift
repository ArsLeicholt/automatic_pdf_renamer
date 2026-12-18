import Foundation

enum AuthorParser {
    private static let particles: Set<String> = [
        "van", "von", "de", "da", "del", "della", "der", "den", "di", "du",
        "la", "le", "lo", "mac", "mc", "san", "santa", "st", "ten", "ter", "y", "el", "al", "bin", "ibn"
    ]

    private static let authorSeparators = [" and ", " & ", "; "]

    static func firstAuthorLastName(from authorString: String) -> String? {
        let cleaned = authorString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }

        var chunk = cleaned
        for sep in authorSeparators {
            if let range = chunk.range(of: sep, options: .caseInsensitive) {
                chunk = String(chunk[..<range.lowerBound])
            }
        }

        if let commaIdx = chunk.firstIndex(of: ",") {
            let before = String(chunk[..<commaIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
            let afterStart = chunk.index(after: commaIdx)
            let after = afterStart < chunk.endIndex
                ? String(chunk[afterStart...]).trimmingCharacters(in: .whitespacesAndNewlines)
                : ""

            if looksLikeGivenName(after), !before.isEmpty {
                return lastName(from: before)
            }
            chunk = String(chunk[..<commaIdx])
        }

        return lastName(from: chunk)
    }

    private static func looksLikeGivenName(_ s: String) -> Bool {
        guard !s.isEmpty, s.count <= 40 else { return false }
        let words = s.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
        guard words.count <= 4 else { return false }
        for w in words {
            let stripped = w.replacingOccurrences(of: ".", with: "")
            if stripped.count <= 2 { continue }
            if let first = stripped.first, first.isUppercase { continue }
            return false
        }
        return true
    }

    private static func lastName(from name: String) -> String {
        let words = name.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
        guard let last = words.last else { return name }
        guard words.count > 1 else { return last }

        var collected: [String] = [last]
        var idx = words.count - 2
        while idx >= 0 {
            let w = words[idx].lowercased()
            if particles.contains(w) {
                collected.insert(words[idx], at: 0)
                idx -= 1
            } else {
                break
            }
        }
        return collected.joined(separator: " ")
    }
}
