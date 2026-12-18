import Foundation

struct OnlineMetadata {
    let title: String?
    let author: String?
    let journal: String?
    let year: Date?
}

final class OnlineMetadataResolver {
    static let shared = OnlineMetadataResolver()

    private let session: URLSession

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5.0
        config.timeoutIntervalForResource = 8.0
        config.waitsForConnectivity = false
        self.session = URLSession(configuration: config)
    }

    private static let doiRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: "10\\.\\d{4,9}/[-._;()/:a-zA-Z0-9]+", options: [])
    }()

    private static let arxivRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: "(?:arXiv:|arxiv\\.org/(?:abs|pdf)/)\\s*([0-9]{4}\\.[0-9]{4,5})(?:v\\d+)?",
            options: .caseInsensitive
        )
    }()

    private static let userAgent: String = {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
        return "AutomaticPDFRenamer/\(version) (https://github.com/ArsLeicholt/automatic_pdf_renamer)"
    }()

    /// All distinct DOIs in `text`, in order of appearance.
    static func findDOIs(in text: String) -> [String] {
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        let trailing = CharacterSet(charactersIn: ".,;:)]}")
        var seen = Set<String>()
        var result: [String] = []
        for match in doiRegex.matches(in: text, options: [], range: nsRange) {
            guard let r = Range(match.range, in: text) else { continue }
            var doi = String(text[r])
            while let last = doi.unicodeScalars.last, trailing.contains(last) {
                doi.removeLast()
            }
            if seen.insert(doi.lowercased()).inserted { result.append(doi) }
        }
        return result
    }

    /// All distinct new-style arXiv IDs (without version suffix) in `text`, in order of appearance.
    static func findArxivIDs(in text: String) -> [String] {
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        var seen = Set<String>()
        var result: [String] = []
        for match in arxivRegex.matches(in: text, options: [], range: nsRange) {
            guard match.numberOfRanges > 1, let r = Range(match.range(at: 1), in: text) else { continue }
            let id = String(text[r])
            if seen.insert(id).inserted { result.append(id) }
        }
        return result
    }

    /// arXiv DOIs (10.48550/arXiv.2401.12345) are registered with DataCite, not Crossref:
    /// look them up as arXiv IDs instead.
    static func arxivID(fromDOI doi: String) -> String? {
        let prefix = "10.48550/arxiv."
        guard doi.lowercased().hasPrefix(prefix) else { return nil }
        let rest = String(doi.dropFirst(prefix.count))
        guard let r = rest.range(of: "^[0-9]{4}\\.[0-9]{4,5}", options: .regularExpression) else { return nil }
        return String(rest[r])
    }

    /// Crossref titles carry JATS/HTML markup (e.g. <i>Escherichia coli</i>); keep the plain text.
    /// Only real tags are removed (a letter after "<" or "</"), so "pH <5 and >7" survives.
    static func plainText(_ markup: String) -> String {
        var s = markup.replacingOccurrences(
            of: "</?[A-Za-z][A-Za-z0-9:_.-]*(\\s[^<>]*)?/?>", with: "", options: .regularExpression)
        // Numeric entities, then named ones with &amp; last, so "&amp;lt;" decodes once to "&lt;".
        s = decodeNumericEntities(s)
        for (entity, char) in [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&apos;", "'"),
                               ("&nbsp;", " "), ("&amp;", "&")] {
            s = s.replacingOccurrences(of: entity, with: char)
        }
        return s.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func decodeNumericEntities(_ s: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: "&#(x[0-9A-Fa-f]+|[0-9]+);") else { return s }
        var result = s
        let matches = regex.matches(in: s, range: NSRange(s.startIndex..<s.endIndex, in: s))
        for match in matches.reversed() {
            guard let whole = Range(match.range, in: result),
                  let num = Range(match.range(at: 1), in: result) else { continue }
            let body = result[num]
            let value = body.hasPrefix("x") ? UInt32(body.dropFirst(), radix: 16) : UInt32(body)
            if let value, let scalar = Unicode.Scalar(value) {
                result.replaceSubrange(whole, with: String(Character(scalar)))
            }
        }
        return result
    }

    func resolveDOI(_ doi: String) -> OnlineMetadata? {
        guard let encoded = doi.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "https://api.crossref.org/works/\(encoded)") else {
            return nil
        }
        var request = URLRequest(url: url)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")

        guard let data = synchronousData(for: request),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let message = json["message"] as? [String: Any] else {
            return nil
        }
        return parseCrossrefMessage(message)
    }

    func parseCrossrefMessage(_ message: [String: Any]) -> OnlineMetadata {
        let title = ((message["title"] as? [String])?.first).map(Self.plainText)
        let author = formatCrossrefAuthors(message["author"] as? [[String: Any]])
        let journal = ((message["container-title"] as? [String])?.first
            ?? (message["short-container-title"] as? [String])?.first).map(Self.plainText)
        let year = crossrefDate(from: message)

        return OnlineMetadata(title: title?.nilIfEmpty, author: author, journal: journal?.nilIfEmpty, year: year)
    }

    func resolveArxiv(_ arxivID: String) -> OnlineMetadata? {
        guard let url = URL(string: "https://export.arxiv.org/api/query?id_list=\(arxivID)") else {
            return nil
        }
        var request = URLRequest(url: url)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        guard let data = synchronousData(for: request),
              let xml = String(data: data, encoding: .utf8) else {
            return nil
        }

        let entryRange = xml.range(of: "<entry>")
        guard let start = entryRange?.upperBound,
              let endRange = xml.range(of: "</entry>", range: start..<xml.endIndex) else {
            return nil
        }
        let entry = String(xml[start..<endRange.lowerBound])

        let title = firstXMLValue(in: entry, tag: "title").map(Self.plainText)

        var authors: [String] = []
        var searchStart = entry.startIndex
        while let aStart = entry.range(of: "<author>", range: searchStart..<entry.endIndex),
              let aEnd = entry.range(of: "</author>", range: aStart.upperBound..<entry.endIndex) {
            let block = String(entry[aStart.upperBound..<aEnd.lowerBound])
            if let name = firstXMLValue(in: block, tag: "name")?.trimmingCharacters(in: .whitespacesAndNewlines) {
                authors.append(name)
            }
            searchStart = aEnd.upperBound
        }
        let author = authors.isEmpty ? nil : authors.joined(separator: ", ")

        var year: Date? = nil
        if let published = firstXMLValue(in: entry, tag: "published") {
            let formatter = ISO8601DateFormatter()
            year = formatter.date(from: published)
        }

        return OnlineMetadata(title: title, author: author, journal: "arXiv", year: year)
    }

    private func synchronousData(for request: URLRequest) -> Data? {
        let semaphore = DispatchSemaphore(value: 0)
        var result: Data?
        let task = session.dataTask(with: request) { data, response, _ in
            if let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                result = data
            }
            semaphore.signal()
        }
        task.resume()
        _ = semaphore.wait(timeout: .now() + 8.0)
        return result
    }

    private func formatCrossrefAuthors(_ array: [[String: Any]]?) -> String? {
        guard let array = array, !array.isEmpty else { return nil }
        let names: [String] = array.compactMap { entry in
            let family = entry["family"] as? String
            let given = entry["given"] as? String
            if let family = family {
                return given.map { "\($0) \(family)" } ?? family
            }
            return entry["name"] as? String
        }
        return names.isEmpty ? nil : names.joined(separator: ", ")
    }

    private func crossrefDate(from message: [String: Any]) -> Date? {
        // Build the date in UTC: PDFMetadata.year formats in UTC, and a local-midnight
        // 1 January east of UTC would otherwise print as the previous year.
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let candidates = ["published-print", "published-online", "issued", "created"]
        for key in candidates {
            if let dict = message[key] as? [String: Any],
               let parts = (dict["date-parts"] as? [[Int]])?.first,
               let y = parts.first {
                var comps = DateComponents()
                comps.year = y
                comps.month = parts.count > 1 ? parts[1] : 1
                comps.day = parts.count > 2 ? parts[2] : 1
                if let d = utc.date(from: comps) {
                    return d
                }
            }
        }
        return nil
    }

    private func firstXMLValue(in text: String, tag: String) -> String? {
        guard let openRange = text.range(of: "<\(tag)>") else { return nil }
        guard let closeRange = text.range(of: "</\(tag)>", range: openRange.upperBound..<text.endIndex) else { return nil }
        return String(text[openRange.upperBound..<closeRange.lowerBound])
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
