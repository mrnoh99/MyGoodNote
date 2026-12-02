import PDFKit
import SwiftUI
import UIKit
import Vision

/// 필기 글자 인식 색인: the pages that have handwriting are read by the system's text recognition once, and the words are kept (by note and page),
/// so that the search finds what was written by hand. Built on demand from the search screen; only changed notes are read again.
final class OCRIndex: ObservableObject {
    struct Entry: Codable { var modified: Double; var pages: [Int: String] }
    @Published var progress: String?
    @Published private(set) var version = 0
    private var entries: [String: Entry] = [:]
    private var cancelled = false

    private static var file: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("handwriting-index.json")
    }

    init() {
        if let d = try? Data(contentsOf: OCRIndex.file), let e = try? JSONDecoder().decode([String: Entry].self, from: d) { entries = e }
    }

    var noteCount: Int { entries.count }
    func cancel() { cancelled = true }

    /// the notes and pages whose recognized words hold the query
    func hits(_ query: String) -> [(rel: String, page: Int, text: String)] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return [] }
        var out: [(String, Int, String)] = []
        for (rel, e) in entries {
            for (p, t) in e.pages.sorted(by: { $0.key < $1.key }) where t.localizedCaseInsensitiveContains(q) {
                out.append((rel, p, OCRIndex.snippet(t, q)))
            }
        }
        return out.sorted { ($0.0, $0.1) < ($1.0, $1.1) }
    }

    private static func snippet(_ t: String, _ q: String) -> String {
        guard let r = t.range(of: q, options: [.caseInsensitive]) else { return String(t.prefix(40)) }
        let lo = t.index(r.lowerBound, offsetBy: -12, limitedBy: t.startIndex) ?? t.startIndex
        let hi = t.index(r.upperBound, offsetBy: 24, limitedBy: t.endIndex) ?? t.endIndex
        return String(t[lo..<hi]).replacingOccurrences(of: "\n", with: " ")
    }

    func build(_ notes: [NoteItem]) {
        guard progress == nil else { return }
        cancelled = false
        progress = "준비 중…"
        let known = entries
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var result = known
            let alive = Set(notes.map { $0.rel })
            for k in result.keys where !alive.contains(k) { result[k] = nil }
            let todo = notes.filter { result[$0.rel]?.modified != $0.modified.timeIntervalSince1970 }
            for (n, note) in todo.enumerated() {
                if self?.cancelled == true { break }
                DispatchQueue.main.async { self?.progress = "\(n + 1)/\(todo.count) · \(note.title)" }
                autoreleasepool {
                    var pages: [Int: String] = [:]
                    if let doc = PDFDocument(url: note.url) {
                        for i in 0..<doc.pageCount {
                            if self?.cancelled == true { break }
                            guard let page = doc.page(at: i), page.annotations.contains(where: { ($0.type ?? "").lowercased().contains("ink") }) else { continue }
                            if let text = OCRIndex.read(page), !text.isEmpty { pages[i] = text }
                        }
                    }
                    result[note.rel] = Entry(modified: note.modified.timeIntervalSince1970, pages: pages)
                }
            }
            if let d = try? JSONEncoder().encode(result) { try? d.write(to: OCRIndex.file, options: .atomic) }
            DispatchQueue.main.async {
                self?.entries = result
                self?.version += 1
                self?.progress = nil
            }
        }
    }

    private static func read(_ page: PDFPage) -> String? {
        let b = page.bounds(for: .mediaBox)
        guard b.width > 0 else { return nil }
        let size = CGSize(width: 1400, height: 1400 * b.height / b.width)
        let img = page.thumbnail(of: size, for: .mediaBox)
        guard let cg = img.cgImage else { return nil }
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection = true
        if let langs = try? req.supportedRecognitionLanguages() {
            let want = ["ko-KR", "en-US"].filter { langs.contains($0) }
            if !want.isEmpty { req.recognitionLanguages = want }
        }
        try? VNImageRequestHandler(cgImage: cg, options: [:]).perform([req])
        let lines = (req.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        return lines.joined(separator: "\n")
    }
}
