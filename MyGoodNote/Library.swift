import PDFKit
import SwiftUI

/// a note (a PDF) or a folder in the app's Documents folder (shown in the Files app too)
struct NoteItem: Identifiable, Hashable {
    let url: URL
    let modified: Date
    let size: Int
    var isFolder = false
    /// made by 새 노트: shown with a notebook cover, as GoodNotes does
    var isNotebook = false
    var id: URL { url }
    var title: String { isFolder ? url.lastPathComponent : url.deletingPathExtension().lastPathComponent }
    /// the path below the Documents folder: how favorites and recents remember it
    var rel: String { Library.rel(url) }
}

final class Library: ObservableObject {
    @Published var favorites: Set<String> = []
    @Published var recents: [String] = []
    /// bumped when the files change, so the views read the folder again
    @Published var version = 0
    private let thumbs = NSCache<NSURL, UIImage>()
    private let defaults = UserDefaults.standard
    private var notebooks: Set<String> = []

    static var localFolder: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    /// iCloud 'MyGoodNotes > 자료' once it is there, else the app's own Documents folder
    static var cloudRoot: URL?
    static var folder: URL { cloudRoot ?? localFolder }
    static let cloudFolderName = "자료"
    @Published var iCloudReady = false

    /// the app's iCloud container: its Documents/자료 folder is made and becomes the library. Asked off the main thread
    /// (the first call can take a while). Notes already in the local folder are moved over once.
    func connectICloud() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let fm = FileManager.default
            guard let container = fm.url(forUbiquityContainerIdentifier: nil) else { return }
            let root = container.appendingPathComponent("Documents").appendingPathComponent(Library.cloudFolderName)
            do { try fm.createDirectory(at: root, withIntermediateDirectories: true) } catch { return }
            if !UserDefaults.standard.bool(forKey: "migratedToICloud") {
                let skip: Set<String> = ["Inbox", ".Trash"]
                for u in (try? fm.contentsOfDirectory(at: Library.localFolder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [] where !skip.contains(u.lastPathComponent) {
                    let dest = root.appendingPathComponent(u.lastPathComponent)
                    if !fm.fileExists(atPath: dest.path) { try? fm.moveItem(at: u, to: dest) }
                }
                UserDefaults.standard.set(true, forKey: "migratedToICloud")
            }
            DispatchQueue.main.async {
                Library.cloudRoot = root
                self?.iCloudReady = true
                self?.reload()
            }
        }
    }

    static func rel(_ url: URL) -> String {
        let base = folder.standardizedFileURL.path
        let p = url.standardizedFileURL.path
        return p.hasPrefix(base + "/") ? String(p.dropFirst(base.count + 1)) : url.lastPathComponent
    }

    init() {
        favorites = Set(defaults.stringArray(forKey: "favorites") ?? [])
        recents = defaults.stringArray(forKey: "recents") ?? []
        notebooks = Set(defaults.stringArray(forKey: "notebooks") ?? [])
    }

    private func save() {
        defaults.set(Array(favorites), forKey: "favorites")
        defaults.set(recents, forKey: "recents")
        defaults.set(Array(notebooks), forKey: "notebooks")
    }

    func reload() { version += 1 }

    private func item(_ u: URL) -> NoteItem? {
        let v = try? u.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isDirectoryKey])
        let dir = v?.isDirectory ?? false
        guard dir || u.pathExtension.lowercased() == "pdf" else { return nil }
        return NoteItem(url: u, modified: v?.contentModificationDate ?? .distantPast, size: v?.fileSize ?? 0, isFolder: dir,
                        isNotebook: !dir && notebooks.contains(Library.rel(u)))
    }

    /// what is in a folder (the Documents folder when nil)
    func contents(of dir: URL? = nil) -> [NoteItem] {
        let d = dir ?? Library.folder
        let urls = (try? FileManager.default.contentsOfDirectory(at: d, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isDirectoryKey],
                                                                  options: [])) ?? []
        var out: [NoteItem] = []
        for u in urls {
            let n = u.lastPathComponent
            // a file iCloud has not downloaded yet is a hidden ".name.icloud" stub: ask for it, it shows when it is there
            if n.hasPrefix("."), n.hasSuffix(".icloud") {
                let real = d.appendingPathComponent(String(n.dropFirst().dropLast(".icloud".count)))
                try? FileManager.default.startDownloadingUbiquitousItem(at: real)
                continue
            }
            if n.hasPrefix(".") { continue }
            if let i = item(u) { out.append(i) }
        }
        return out
    }

    /// every note, folders below folders included
    func allNotes() -> [NoteItem] {
        var out: [NoteItem] = []
        func walk(_ d: URL) { for i in contents(of: d) { if i.isFolder { walk(i.url) } else { out.append(i) } } }
        walk(Library.folder)
        return out
    }

    func note(rel: String) -> NoteItem? {
        let u = Library.folder.appendingPathComponent(rel)
        return FileManager.default.fileExists(atPath: u.path) ? item(u) : nil
    }

    var favoriteItems: [NoteItem] { favorites.compactMap(note(rel:)).sorted { $0.modified > $1.modified } }
    var recentItems: [NoteItem] { recents.compactMap(note(rel:)) }

    func opened(_ n: NoteItem) {
        recents.removeAll { $0 == n.rel }
        recents.insert(n.rel, at: 0)
        if recents.count > 20 { recents.removeLast(recents.count - 20) }
        save()
    }

    func clearRecents() { recents = []; save() }

    func toggleFavorite(_ n: NoteItem) {
        if favorites.contains(n.rel) { favorites.remove(n.rel) } else { favorites.insert(n.rel) }
        save()
    }

    /// a free name in the folder: "name.pdf", "name 2.pdf", …
    private func freeURL(_ name: String, in dir: URL, ext: String = "pdf") -> URL {
        let fm = FileManager.default
        func make(_ n: String) -> URL { ext.isEmpty ? dir.appendingPathComponent(n) : dir.appendingPathComponent(n + "." + ext) }
        var u = make(name)
        var k = 2
        while fm.fileExists(atPath: u.path) { u = make("\(name) \(k)"); k += 1 }
        return u
    }

    func newFolder(_ name: String, in dir: URL) {
        let clean = name.replacingOccurrences(of: "/", with: "-").trimmingCharacters(in: .whitespaces)
        guard !clean.isEmpty else { return }
        try? FileManager.default.createDirectory(at: freeURL(clean, in: dir, ext: ""), withIntermediateDirectories: false)
        reload()
    }

    func newNotebook(paper: Paper, landscape: Bool, in dir: URL, name: String? = nil, tint: PaperTint = .white) -> NoteItem? {
        let u = freeURL(name?.isEmpty == false ? name! : "Untitled Notebook", in: dir)
        do { try Notebook.make(paper: paper, landscape: landscape, tint: tint).write(to: u) } catch { return nil }
        notebooks.insert(Library.rel(u)); save()
        reload()
        return item(u)
    }

    /// a picked or shared PDF copied into the folder
    func importPDF(_ url: URL, into dir: URL? = nil) -> NoteItem? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let target = dir ?? Library.folder
        let inside = url.standardizedFileURL.path.hasPrefix(Library.folder.standardizedFileURL.path + "/")
        if inside { reload(); return item(url) }
        let dest = freeURL(url.deletingPathExtension().lastPathComponent, in: target)
        do { try FileManager.default.copyItem(at: url, to: dest) } catch { return nil }
        reload()
        return item(dest)
    }

    // MARK: 휴지통: a deleted note goes into the hidden ".Trash" folder (with where it came from) until it is restored or the trash is emptied

    /// on the device (the iCloud folder does not keep hidden folders reliably)
    static var trashFolder: URL { Library.localFolder.appendingPathComponent(".Trash") }
    private var trashOrigins: [String: String] {
        get { (defaults.dictionary(forKey: "trashOrigins") as? [String: String]) ?? [:] }
        set { defaults.set(newValue, forKey: "trashOrigins") }
    }

    func trashItems() -> [NoteItem] {
        _ = version
        return contents(of: Library.trashFolder)
    }

    /// into the trash; false (and nothing deleted) if it could not be moved there
    @discardableResult
    func delete(_ n: NoteItem) -> Bool {
        let fm = FileManager.default
        do { try fm.createDirectory(at: Library.trashFolder, withIntermediateDirectories: true) } catch { return false }
        let dest = freeURL(n.title, in: Library.trashFolder, ext: n.isFolder ? "" : "pdf")
        do {
            try fm.moveItem(at: n.url, to: dest)
        } catch {
            // across the iCloud folder and the device: copy, then take the original away
            do { try fm.copyItem(at: n.url, to: dest); try fm.removeItem(at: n.url) } catch { try? fm.removeItem(at: dest); return false }
        }
        var o = trashOrigins
        o[dest.lastPathComponent] = n.rel
        trashOrigins = o
        forgetNote(n)
        return true
    }

    private func forgetNote(_ n: NoteItem) {
        thumbs.removeObject(forKey: n.url as NSURL)
        favorites = favorites.filter { $0 != n.rel && !$0.hasPrefix(n.rel + "/") }
        recents.removeAll { $0 == n.rel || $0.hasPrefix(n.rel + "/") }
        notebooks.remove(n.rel)
        save(); reload()
    }

    /// back to the folder it came from (the Documents folder if that is gone)
    func restore(_ n: NoteItem) {
        let fm = FileManager.default
        let rel = trashOrigins[n.url.lastPathComponent]
        var dir = Library.folder
        if let rel {
            let parent = Library.folder.appendingPathComponent((rel as NSString).deletingLastPathComponent)
            try? fm.createDirectory(at: parent, withIntermediateDirectories: true)
            dir = parent
        }
        let dest = freeURL(n.title, in: dir, ext: n.isFolder ? "" : "pdf")
        try? fm.moveItem(at: n.url, to: dest)
        var o = trashOrigins; o[n.url.lastPathComponent] = nil; trashOrigins = o
        reload()
    }

    func deleteForever(_ n: NoteItem) {
        try? FileManager.default.removeItem(at: n.url)
        var o = trashOrigins; o[n.url.lastPathComponent] = nil; trashOrigins = o
        thumbs.removeObject(forKey: n.url as NSURL)
        reload()
    }

    func emptyTrash() {
        for n in trashItems() { try? FileManager.default.removeItem(at: n.url) }
        trashOrigins = [:]
        reload()
    }

    func rename(_ n: NoteItem, to name: String) {
        let clean = name.replacingOccurrences(of: "/", with: "-").trimmingCharacters(in: .whitespaces)
        guard !clean.isEmpty else { return }
        let dest = n.url.deletingLastPathComponent().appendingPathComponent(n.isFolder ? clean : clean + ".pdf")
        guard dest != n.url, !FileManager.default.fileExists(atPath: dest.path) else { return }
        try? FileManager.default.moveItem(at: n.url, to: dest)
        let old = n.rel, new = Library.rel(dest)
        func swap(_ s: String) -> String { s == old ? new : (s.hasPrefix(old + "/") ? new + s.dropFirst(old.count) : s) }
        favorites = Set(favorites.map(swap)); recents = recents.map(swap); notebooks = Set(notebooks.map(swap))
        save(); reload()
    }

    /// a copy next to it ("… 복사본")
    @discardableResult
    func duplicate(_ n: NoteItem) -> NoteItem? {
        let dest = freeURL(n.title + " 복사본", in: n.url.deletingLastPathComponent(), ext: n.isFolder ? "" : "pdf")
        do { try FileManager.default.copyItem(at: n.url, to: dest) } catch { return nil }
        if notebooks.contains(n.rel) { notebooks.insert(Library.rel(dest)); save() }
        reload()
        return item(dest)
    }

    /// a note moved into a folder (nil: the Documents folder itself)
    func move(_ n: NoteItem, to dir: URL?) {
        let target = dir ?? Library.folder
        guard target.standardizedFileURL != n.url.deletingLastPathComponent().standardizedFileURL, target.standardizedFileURL != n.url.standardizedFileURL, !(n.isFolder && (target.standardizedFileURL.path + "/").hasPrefix(n.url.standardizedFileURL.path + "/")) else { return }
        let dest = freeURL(n.title, in: target, ext: n.isFolder ? "" : "pdf")
        try? FileManager.default.moveItem(at: n.url, to: dest)
        let old = n.rel, new = Library.rel(dest)
        func swap(_ s: String) -> String { s == old ? new : (s.hasPrefix(old + "/") ? new + s.dropFirst(old.count) : s) }
        favorites = Set(favorites.map(swap)); recents = recents.map(swap); notebooks = Set(notebooks.map(swap))
        save(); reload()
    }

    func thumbnail(_ item: NoteItem) -> UIImage? {
        if let t = thumbs.object(forKey: item.url as NSURL) { return t }
        // the light reader (not PDFKit, which reads a big file whole and can bring the app down): only the first page is drawn
        guard let doc = CGPDFDocument(item.url as CFURL), let page = doc.page(at: 1) else { return nil }
        var box = page.getBoxRect(.cropBox)
        let rot = page.rotationAngle
        if rot % 180 != 0 { box = CGRect(x: 0, y: 0, width: box.height, height: box.width) }
        guard box.width > 0, box.height > 0 else { return nil }
        let k = min(300 / box.width, 400 / box.height)
        let size = CGSize(width: box.width * k, height: box.height * k)
        let t = UIGraphicsImageRenderer(size: size).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            let g = ctx.cgContext
            g.translateBy(x: 0, y: size.height)
            g.scaleBy(x: 1, y: -1)
            g.concatenate(page.getDrawingTransform(.cropBox, rect: CGRect(origin: .zero, size: size), rotate: 0, preserveAspectRatio: true))
            g.drawPDFPage(page)
        }
        thumbs.setObject(t, forKey: item.url as NSURL)
        return t
    }

    func forgetThumbnail(_ item: NoteItem) { thumbs.removeObject(forKey: item.url as NSURL) }

    /// 파일이 바뀐 뒤(다시 변환해 덮어쓴 뒤) 표지 그림을 새로 만들게 함
    func clearThumbnails() { thumbs.removeAllObjects() }
}
