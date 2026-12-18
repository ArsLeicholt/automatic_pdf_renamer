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

    var firstAuthor: String? {
        guard let author = author else { return nil }
        return AuthorParser.firstAuthorLastName(from: author)
    }

    var year: String? {
        guard let date = creationDate else { return nil }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy"
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.string(from: date)
    }
}

final class PDFMetadataExtractor {
    private let onlineResolver: OnlineMetadataResolver?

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
        var creationDate = attrs?[PDFDocumentAttribute.creationDateAttribute] as? Date
        let modDate = attrs?[PDFDocumentAttribute.modificationDateAttribute] as? Date

        var keywords: [String] = []
        if let kw = attrs?[PDFDocumentAttribute.keywordsAttribute] as? String {
            keywords = kw.components(separatedBy: CharacterSet(charactersIn: ",;"))
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }

        let needsLocal = title == nil || author == nil
        let needsOnline = onlineResolver != nil && (title == nil || author == nil || subject == nil || creationDate == nil)
        let firstPagesText = (needsLocal || needsOnline) ? extractText(from: pdfDocument, pageLimit: 2) : ""

        if title == nil { title = extractTitleFromText(firstPagesText) }
        if author == nil { author = extractAuthorFromText(firstPagesText) }

        if let resolver = onlineResolver,
           title == nil || author == nil || subject == nil || creationDate == nil {
            if let doi = OnlineMetadataResolver.findDOI(in: firstPagesText),
               let online = resolver.resolveDOI(doi) {
                title = title ?? online.title
                author = author ?? online.author
                subject = subject ?? online.journal
                creationDate = creationDate ?? online.year
            } else if let arxiv = OnlineMetadataResolver.findArxivID(in: firstPagesText),
                      let online = resolver.resolveArxiv(arxiv) {
                title = title ?? online.title
                author = author ?? online.author
                subject = subject ?? online.journal
                creationDate = creationDate ?? online.year
            }
        }

        return PDFMetadata(
            title: title,
            author: author,
            subject: subject,
            creator: creator,
            producer: producer,
            creationDate: creationDate,
            modificationDate: modDate,
            keywords: keywords
        )
    }

    private func extractText(from pdfDocument: PDFDocument, pageLimit: Int) -> String {
        var extracted = ""
        let maxPages = min(pageLimit, pdfDocument.pageCount)
        for i in 0..<maxPages {
            if let page = pdfDocument.page(at: i), let s = page.string {
                extracted += s + "\n"
            }
        }
        return extracted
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
