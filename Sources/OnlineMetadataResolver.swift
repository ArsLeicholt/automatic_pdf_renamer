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

    static func findDOI(in text: String) -> String? {
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = doiRegex.firstMatch(in: text, options: [], range: nsRange),
              let r = Range(match.range, in: text) else { return nil }
        var doi = String(text[r])
        let trailing = CharacterSet(charactersIn: ".,;:)]}")
        while let last = doi.unicodeScalars.last, trailing.contains(last) {
            doi.removeLast()
        }
        return doi
    }

    static func findArxivID(in text: String) -> String? {
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = arxivRegex.firstMatch(in: text, options: [], range: nsRange),
              match.numberOfRanges > 1,
              let r = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[r])
    }

    func resolveDOI(_ doi: String) -> OnlineMetadata? {
        guard let encoded = doi.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "https://api.crossref.org/works/\(encoded)") else {
            return nil
        }
        var request = URLRequest(url: url)
        request.setValue("AutomaticPDFRenamer/1.1 (https://github.com/ArsLeicholt/automatic_pdf_renamer)",
                         forHTTPHeaderField: "User-Agent")

        guard let data = synchronousData(for: request),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let message = json["message"] as? [String: Any] else {
            return nil
        }

        let title = (message["title"] as? [String])?.first
        let author = formatCrossrefAuthors(message["author"] as? [[String: Any]])
        let journal = (message["container-title"] as? [String])?.first
            ?? (message["short-container-title"] as? [String])?.first
        let year = crossrefDate(from: message)

        return OnlineMetadata(title: title, author: author, journal: journal, year: year)
    }

    func resolveArxiv(_ arxivID: String) -> OnlineMetadata? {
        guard let url = URL(string: "https://export.arxiv.org/api/query?id_list=\(arxivID)") else {
            return nil
        }
        let request = URLRequest(url: url)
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

        let title = firstXMLValue(in: entry, tag: "title")?
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "  ", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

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
        let candidates = ["published-print", "published-online", "issued", "created"]
        for key in candidates {
            if let dict = message[key] as? [String: Any],
               let parts = (dict["date-parts"] as? [[Int]])?.first,
               let y = parts.first {
                var comps = DateComponents()
                comps.year = y
                comps.month = parts.count > 1 ? parts[1] : 1
                comps.day = parts.count > 2 ? parts[2] : 1
                if let d = Calendar.current.date(from: comps) {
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
