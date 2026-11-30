import PDFKit
import SwiftUI

/// the notes: the PDF files in the app's Documents folder (shown in the Files app too)
struct NoteItem: Identifiable, Hashable {
    let url: URL
    let modified: Date
    let size: Int
    var id: URL { url }
    var title: String { url.deletingPathExtension().lastPathComponent }
}

final class Library: ObservableObject {
    @Published var items: [NoteItem] = []
    private let thumbs = NSCache<NSURL, UIImage>()

    static var folder: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    init() { reload() }

    func reload() {
        let fm = FileManager.default
        let urls = (try? fm.contentsOfDirectory(at: Library.folder, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey])) ?? []
        items = urls.filter { $0.pathExtension.lowercased() == "pdf" }.map { u in
            let v = try? u.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            return NoteItem(url: u, modified: v?.contentModificationDate ?? .distantPast, size: v?.fileSize ?? 0)
        }.sorted { $0.modified > $1.modified }
    }

    /// a free name in the folder: "name.pdf", "name 2.pdf", …
    private func freeURL(_ name: String) -> URL {
        let fm = FileManager.default
        var u = Library.folder.appendingPathComponent(name + ".pdf")
        var n = 2
        while fm.fileExists(atPath: u.path) { u = Library.folder.appendingPathComponent("\(name) \(n).pdf"); n += 1 }
        return u
    }

    func newNotebook(paper: Paper, landscape: Bool) -> NoteItem? {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH.mm"
        let u = freeURL("필기 노트 " + f.string(from: Date()))
        do { try Notebook.make(paper: paper, landscape: landscape).write(to: u) } catch { return nil }
        reload()
        return items.first { $0.url == u }
    }

    /// a picked or shared PDF copied into the folder
    func importPDF(_ url: URL) -> NoteItem? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        if url.deletingLastPathComponent().standardizedFileURL == Library.folder.standardizedFileURL { reload(); return items.first { $0.url.standardizedFileURL == url.standardizedFileURL } }
        let dest = freeURL(url.deletingPathExtension().lastPathComponent)
        do { try FileManager.default.copyItem(at: url, to: dest) } catch { return nil }
        reload()
        return items.first { $0.url == dest }
    }

    func delete(_ item: NoteItem) {
        try? FileManager.default.removeItem(at: item.url)
        thumbs.removeObject(forKey: item.url as NSURL)
        reload()
    }

    func rename(_ item: NoteItem, to name: String) {
        let clean = name.replacingOccurrences(of: "/", with: "-").trimmingCharacters(in: .whitespaces)
        guard !clean.isEmpty else { return }
        let dest = Library.folder.appendingPathComponent(clean + ".pdf")
        guard dest != item.url, !FileManager.default.fileExists(atPath: dest.path) else { return }
        try? FileManager.default.moveItem(at: item.url, to: dest)
        reload()
    }

    func thumbnail(_ item: NoteItem) -> UIImage? {
        if let t = thumbs.object(forKey: item.url as NSURL) { return t }
        guard let doc = PDFDocument(url: item.url), let page = doc.page(at: 0) else { return nil }
        let t = page.thumbnail(of: CGSize(width: 300, height: 400), for: .cropBox)
        thumbs.setObject(t, forKey: item.url as NSURL)
        return t
    }
}
