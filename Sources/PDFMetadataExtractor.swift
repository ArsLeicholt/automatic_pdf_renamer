import Foundation
import PDFKit

struct PDFMetadata {
    let title: String?
    let author: String?
    let subject: String?
    let creator: String?
    let producer: String?
    let creationDate: Date?
    let modificationDate: Date?
    let keywords: [String]
    /// Publication date from a verified Crossref / arXiv record, if any.
    var publicationDate: Date? = nil

    var firstAuthor: String? {
        guard let author = author else { return nil }
        return AuthorParser.firstAuthorLastName(from: author)
    }

    /// Publication year when known; otherwise the year the PDF file was created.
    var year: String? {
        guard let date = publicationDate ?? creationDate else { return nil }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy"
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.string(from: date)
    }
}

final class PDFMetadataExtractor {
    private let onlineResolver: OnlineMetadataResolver?
    /// Upper bound on Crossref / arXiv requests per PDF.
    private static let maxLookupsPerFile = 3

    init(onlineResolver: OnlineMetadataResolver? = OnlineMetadataResolver.shared) {
        self.onlineResolver = onlineResolver
    }

    func extractMetadata(from fileURL: URL) throws -> PDFMetadata {
        guard let pdfDocument = PDFDocument(url: fileURL) else {
            throw PDFMetadataError.unableToOpenPDF
        }

        let attrs = pdfDocument.documentAttributes

        var title = (attrs?[PDFDocumentAttribute.titleAttribute] as? String)?.nilIfBlank
        var author = (attrs?[PDFDocumentAttribute.authorAttribute] as? String)?.nilIfBlank
        var subject = (attrs?[PDFDocumentAttribute.subjectAttribute] as? String)?.nilIfBlank
        let creator = (attrs?[PDFDocumentAttribute.creatorAttribute] as? String)?.nilIfBlank
        let producer = (attrs?[PDFDocumentAttribute.producerAttribute] as? String)?.nilIfBlank
        let creationDate = attrs?[PDFDocumentAttribute.creationDateAttribute] as? Date
        let modDate = attrs?[PDFDocumentAttribute.modificationDateAttribute] as? Date

        var keywords: [String] = []
        if let kw = attrs?[PDFDocumentAttribute.keywordsAttribute] as? String {
            keywords = kw.components(separatedBy: CharacterSet(charactersIn: ",;"))
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }

        let embeddedIncomplete = title == nil || author == nil || subject == nil || creationDate == nil
        let needsLocal = title == nil || author == nil
        let needsOnline = onlineResolver != nil && embeddedIncomplete
        let pageTexts = (needsLocal || needsOnline) ? extractPageTexts(from: pdfDocument, pageLimit: 2) : []
        let firstPagesText = pageTexts.joined(separator: "\n")

        // Order of trust: embedded metadata, then a Crossref / arXiv record whose title is
        // printed on page 1 (so it describes this PDF, not a cited paper), then text guesses.
        var publicationDate: Date? = nil
        if needsOnline, let online = verifiedOnlineMetadata(pageTexts: pageTexts, embeddedTitle: title) {
            title = title ?? online.title
            author = author ?? online.author
            subject = subject ?? online.journal
            publicationDate = online.year
        }

        if title == nil { title = extractTitleFromText(firstPagesText) }
        if author == nil { author = extractAuthorFromText(firstPagesText) }

        return PDFMetadata(
            title: title,
            author: author,
            subject: subject,
            creator: creator,
            producer: producer,
            creationDate: creationDate,
            modificationDate: modDate,
            keywords: keywords,
            publicationDate: publicationDate
        )
    }

    /// Looks up DOIs and arXiv IDs from page 1, then page 2, and returns the first record whose
    /// title appears on page 1 or matches the embedded title. At most `maxLookupsPerFile` requests.
    private func verifiedOnlineMetadata(pageTexts: [String], embeddedTitle: String?) -> OnlineMetadata? {
        guard let resolver = onlineResolver else { return nil }
        let firstPage = pageTexts.first ?? ""

        var candidates: [(isDOI: Bool, id: String)] = []
        var seen = Set<String>()
        for page in pageTexts {
            for doi in OnlineMetadataResolver.findDOIs(in: page) {
                if let arxiv = OnlineMetadataResolver.arxivID(fromDOI: doi) {
                    if seen.insert("arxiv:" + arxiv).inserted { candidates.append((false, arxiv)) }
                } else if seen.insert("doi:" + doi.lowercased()).inserted {
                    candidates.append((true, doi))
                }
            }
            for arxiv in OnlineMetadataResolver.findArxivIDs(in: page) where seen.insert("arxiv:" + arxiv).inserted {
                candidates.append((false, arxiv))
            }
        }

        for candidate in candidates.prefix(Self.maxLookupsPerFile) {
            let record = candidate.isDOI ? resolver.resolveDOI(candidate.id) : resolver.resolveArxiv(candidate.id)
            guard let online = record, let onlineTitle = online.title else { continue }
            let onPageOne = TitleMatcher.isPrinted(onlineTitle, on: firstPage)
            let matchesEmbedded = embeddedTitle.map { TitleMatcher.isSameTitle(onlineTitle, $0) } ?? false
            if onPageOne || matchesEmbedded {
                return online
            }
        }
        return nil
    }

    private func extractPageTexts(from pdfDocument: PDFDocument, pageLimit: Int) -> [String] {
        var pages: [String] = []
        let maxPages = min(pageLimit, pdfDocument.pageCount)
        for i in 0..<maxPages {
            pages.append(pdfDocument.page(at: i)?.string ?? "")
        }
        return pages
    }

    private func extractTitleFromText(_ text: String) -> String? {
        let lines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        for line in lines.prefix(10) {
            if line.count > 10 && line.count < 200 && !line.contains("@") && !line.contains("http") {
                let cleaned = line
                    .replacingOccurrences(of: "^\\d+\\s*", with: "", options: .regularExpression)
                    .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if cleaned.count > 10 {
                    return cleaned
                }
            }
        }
        return nil
    }

    private func extractAuthorFromText(_ text: String) -> String? {
        let lines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        for (index, line) in lines.enumerated() {
            if line.count < 5 || line.count > 100 { continue }
            let hasName = line.range(of: "^[A-Z][a-z]+ [A-Z][a-z]+", options: .regularExpression) != nil
                || line.range(of: "^[A-Z]\\. [A-Z][a-z]+", options: .regularExpression) != nil
                || line.range(of: "\\band\\b", options: .caseInsensitive) != nil
            if hasName, index > 0, index < 15 {
                return line
            }
        }
        return nil
    }
}

/// Decides whether an online record's title belongs to this PDF. Comparisons ignore case,
/// accents, ligatures, punctuation and line-end hyphenation; "compact" means all letters and
/// digits of the title run together (PDFKit can drop spaces in tightly set lines).
enum TitleMatcher {
    /// Shorter titles ("Deep learning") are common words; they count only as whole lines.
    static let minimumWordsForLooseMatch = 6
    /// A one-word title must have at least this many letters to count, even as a whole line
    /// (labels such as "Editorial" or "Introduction" are printed on many first pages).
    static let minimumSingleWordLength = 15
    static let pairThreshold = 0.7

    static func tokens(_ text: String) -> [String] {
        let folded = dehyphenate(text).precomposedStringWithCompatibilityMapping
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        return folded.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    /// True if the title is printed on the page: it fills one or more whole consecutive lines,
    /// or (titles of 6+ words only) it occurs in compact form anywhere, or 70 % of its
    /// consecutive word pairs occur as consecutive words.
    static func isPrinted(_ title: String, on page: String) -> Bool {
        let t = tokens(title)
        guard !t.isEmpty else { return false }
        let compactTitle = t.joined()
        if t.count >= 2 || compactTitle.count >= minimumSingleWordLength,
           fillsWholeLines(compactTitle, of: page) {
            return true
        }
        guard t.count >= minimumWordsForLooseMatch else { return false }
        let p = tokens(page)
        if p.joined().contains(compactTitle) { return true }
        return pairCoverage(of: t, in: p) >= pairThreshold
    }

    /// True if two titles are the same title: identical in compact form, or (3+ words each)
    /// 70 % of word pairs shared in BOTH directions, so "Deep learning" is not the same
    /// title as "Deep learning in neural networks: an overview".
    static func isSameTitle(_ a: String, _ b: String) -> Bool {
        let ta = tokens(a), tb = tokens(b)
        guard !ta.isEmpty, !tb.isEmpty else { return false }
        if ta.joined() == tb.joined() { return true }
        guard ta.count >= 3, tb.count >= 3 else { return false }
        return pairCoverage(of: ta, in: tb) >= pairThreshold && pairCoverage(of: tb, in: ta) >= pairThreshold
    }

    private static func dehyphenate(_ text: String) -> String {
        text.replacingOccurrences(of: "-[ \\t]*[\\r\\n]+[ \\t]*", with: "", options: .regularExpression)
    }

    private static func fillsWholeLines(_ compactTitle: String, of page: String) -> Bool {
        let lines = dehyphenate(page).components(separatedBy: .newlines)
            .map { tokens($0).joined() }
            .filter { !$0.isEmpty }
        for start in lines.indices {
            var joined = ""
            for line in lines[start...] {
                joined += line
                if joined == compactTitle { return true }
                if joined.count >= compactTitle.count || !compactTitle.hasPrefix(joined) { break }
            }
        }
        return false
    }

    private static func pairCoverage(of needle: [String], in haystack: [String]) -> Double {
        guard needle.count >= 2, haystack.count >= 2 else { return 0 }
        var pairs = Set<String>()
        for i in 0..<(haystack.count - 1) { pairs.insert(haystack[i] + " " + haystack[i + 1]) }
        var hits = 0
        for i in 0..<(needle.count - 1) where pairs.contains(needle[i] + " " + needle[i + 1]) { hits += 1 }
        return Double(hits) / Double(needle.count - 1)
    }
}

enum PDFMetadataError: LocalizedError {
    case unableToOpenPDF
    case noMetadataFound

    var errorDescription: String? {
        switch self {
        case .unableToOpenPDF: return "Unable to open PDF file"
        case .noMetadataFound: return "No metadata found in PDF"
        }
    }
}

private extension String {
    var nilIfBlank: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
