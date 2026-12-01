import CryptoKit
import Foundation
import PDFKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import ZIPFoundation

/// 이름은 같은데 내용이 다른 두 파일: 같은 문서를 GoodNotes에서 다시 내보낸 것일 수 있어 사람이 고릅니다
struct DupePair: Identifiable {
    let id = UUID()
    let title: String
    let new: URL
    let existing: URL
    let newPages: Int
    let existingPages: Int
    let newSize: Int
    let existingSize: Int
}

/// GoodNotes 4·5 에서 PDF로 내보낸 파일·폴더를 라이브러리로 가져옵니다.
/// 폴더 구조는 그대로 두고, 내용이 완전히 같은 파일(SHA-256)은 한 벌만 남깁니다.
/// 원본 파일은 지우지 않습니다. 완전히 같은 중복은 "복사하지 않는 것"으로만 처리합니다.
final class ImportModel: ObservableObject {
    @Published var running = false
    @Published var finished = false
    @Published var status = ""
    @Published var found = 0
    /// 가져올 문서의 전체 개수 (폴더를 고른 경우에만 미리 압니다. 0이면 모름)
    @Published var total = 0
    @Published var skipped = 0
    @Published var copied = 0
    @Published var duplicates = 0
    @Published var failed = 0
    /// 이름은 같지만 내용이 다른 파일 쌍: 사람이 확인해야 합니다
    @Published var pairs: [DupePair] = []
    /// 압축 파일 안의 구성과 오류 (왜 안 됐는지 보이도록)
    @Published var messages: [String] = []

    static let folderName = "GoodNotes 가져옴"

    /// 가져올 파일 하나를 넘겨주는 함수: (파일, 가져온 뒤의 상대 경로, 이 앱이 만든 임시 파일인지)
    typealias Emit = (_ url: URL, _ rel: String, _ owned: Bool) -> Void

    /// 압축 처리 중 모아 두는 숫자와 문제들 (압축 안의 압축까지 합쳐서 한 번에 보고하려고)
    final class ZipStats {
        var seen = 0, converted = 0, strokes = 0, archives = 0
        var problems: [String] = []
        var others: [String: Int] = [:]
        func other(_ ext: String) { others[ext, default: 0] += 1 }
    }

    /// 폴더: 안의 PDF · GoodNotes 문서(.goodnotes) · 압축 파일(.zip, 보통 "이름.goodnotes.zip")을 폴더 구조 그대로.
    /// 압축을 풀어 둔 트리를 고르는 것이 이 경우입니다. 이미 가져와 같은 자리에 있는 문서는 건너뛰므로 이어서 갑니다.
    func run(folder: URL, library: Library) {
        let scoped = folder.startAccessingSecurityScopedResource()
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("gn-\(UUID().uuidString)")
        start(library: library, release: {
            if scoped { folder.stopAccessingSecurityScopedResource() }
            try? FileManager.default.removeItem(at: work)
        }) { [weak self] emit in
            guard let self else { return }
            self.say("폴더를 훑는 중…")
            let base = folder.resolvingSymlinksInPath().path
            func rel(_ u: URL) -> String {
                let p = u.resolvingSymlinksInPath().path
                return p.hasPrefix(base + "/") ? String(p.dropFirst(base.count + 1)) : u.lastPathComponent
            }
            // 1) 전체 목록 (한 번만 훑음)
            var pdfs: [(url: URL, rel: String)] = [], docs: [(url: URL, rel: String)] = [], zips: [(url: URL, rel: String)] = []
            var others: [String: Int] = [:]
            var seen = Set<String>()
            if let e = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: []) {
                for case let u as URL in e {
                    var real = u
                    let name = u.lastPathComponent
                    if u.pathComponents.contains("__MACOSX") { continue }
                    if name.hasPrefix("."), name.hasSuffix(".icloud") {
                        // 아직 내려받지 않은 파일: 실제 이름으로 셉니다(읽을 때 내려받음)
                        real = u.deletingLastPathComponent().appendingPathComponent(String(name.dropFirst().dropLast(".icloud".count)))
                    } else if name.hasPrefix(".") { continue }
                    let isDir = (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                    let ext = real.pathExtension.lowercased()
                    let r = rel(real)
                    guard seen.insert(r).inserted else { continue }
                    if ext == "goodnotes" { e.skipDescendants(); docs.append((real, r)) }
                    else if isDir { continue }
                    else if ext == "pdf" { pdfs.append((real, r)) }
                    else if ext == "zip" { zips.append((real, r)) }
                    else { others[ext, default: 0] += 1 }
                }
            }
            func sorted(_ a: [(url: URL, rel: String)]) -> [(url: URL, rel: String)] { a.sorted { $0.rel.localizedStandardCompare($1.rel) == .orderedAscending } }
            pdfs = sorted(pdfs); docs = sorted(docs); zips = sorted(zips)
            let all = pdfs.count + docs.count + zips.count
            DispatchQueue.main.async { self.total = all }
            if all == 0 {
                let o = others.sorted { $0.value > $1.value }.prefix(6).map { "\($0.key.isEmpty ? "확장자 없음" : "." + $0.key) \($0.value)개" }.joined(separator: ", ")
                self.note("선택한 폴더에서 PDF · GoodNotes 문서 · 압축 파일(zip)을 찾지 못했습니다." + (o.isEmpty ? "" : " (들어 있는 파일: \(o))"))
                return
            }
            // 2) 하나씩
            var n = 0
            let stats = ZipStats()
            for f in pdfs { n += 1; self.say("\(n) / \(all)  \(f.rel)"); emit(f.url, f.rel, false) }
            for d in docs {
                n += 1
                let relPDF = ((d.rel as NSString).deletingPathExtension) + ".pdf"
                if ImportModel.alreadyImported(relPDF) { DispatchQueue.main.async { self.skipped += 1 }; continue }
                self.say("\(n) / \(all)  \(d.rel)")
                autoreleasepool { self.convertCopy(of: d.url, rel: d.rel, work: work, emit: emit) }
            }
            for z in zips {
                n += 1
                let parent = ImportModel.safeParts(z.rel).dropLast()
                // "이름.goodnotes.zip"은 한 문서: 이미 가져왔으면 압축을 열지 않고 건너뜁니다
                let lower = z.url.lastPathComponent.lowercased()
                if lower.hasSuffix(".goodnotes.zip") {
                    let title = String(z.url.lastPathComponent.dropLast(".goodnotes.zip".count))
                    let relPDF = (Array(parent) + [title + ".pdf"]).joined(separator: "/")
                    if ImportModel.alreadyImported(relPDF) { DispatchQueue.main.async { self.skipped += 1 }; continue }
                }
                self.say("\(n) / \(all)  \(z.rel)")
                autoreleasepool {
                    self.processZip(z.url, prefix: ImportModel.zipPrefix(Array(parent), z.url.lastPathComponent), work: work, depth: 0, stats: stats, emit: emit)
                }
            }
            if stats.archives > 0 { self.report(title: "압축 파일 \(stats.archives)개", stats) }
        }
    }

    /// 지난번에 가져와 같은 이름으로 이미 있는 파일인지
    static func alreadyImported(_ relPDF: String) -> Bool {
        FileManager.default.fileExists(atPath: Library.folder.appendingPathComponent(ImportModel.folderName).appendingPathComponent(relPDF).path)
    }

    /// 압축 파일 안의 내용이 놓일 폴더: "이름.goodnotes.zip"은 문서 하나라 이름을 폴더로 쓰지 않고, 그 밖의 zip은 이름이 폴더가 됩니다
    static func zipPrefix(_ parent: [String], _ fileName: String) -> [String] {
        let base = (fileName as NSString).deletingPathExtension
        return base.lowercased().hasSuffix(".goodnotes") ? parent : parent + [base]
    }

    /// PDF 파일, .goodnotes 문서, 압축 파일(.zip). 압축 파일은 문서 하나씩 풀어 변환하고 바로 지웁니다(2GB가 넘어도 임시 공간을 적게 씁니다).
    func run(files: [URL], library: Library) {
        let scopes = files.map { ($0, $0.startAccessingSecurityScopedResource()) }
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("unzip-\(UUID().uuidString)")
        start(library: library, release: {
            for (u, s) in scopes where s { u.stopAccessingSecurityScopedResource() }
            try? FileManager.default.removeItem(at: work)
        }) { [weak self] emit in
            guard let self else { return }
            let stats = ZipStats()
            for f in files {
                switch f.pathExtension.lowercased() {
                case "pdf": emit(f, f.lastPathComponent, false)
                case "goodnotes": self.convertCopy(of: f, rel: f.lastPathComponent, work: work, emit: emit)
                case "zip":
                    autoreleasepool { self.processZip(f, prefix: ImportModel.zipPrefix([], f.lastPathComponent), work: work, depth: 0, stats: stats, emit: emit) }
                default: break
                }
            }
            if stats.archives > 0 { self.report(title: files.count == 1 ? files[0].lastPathComponent : "압축 파일 \(stats.archives)개", stats) }
        }
    }

    private func say(_ text: String) { DispatchQueue.main.async { self.status = text } }
    /// 화면에 알리는 글 (너무 많아지면 줄임)
    private func note(_ text: String) {
        DispatchQueue.main.async {
            if self.messages.count < 40 { self.messages.append(text) }
            else if self.messages.count == 40 { self.messages.append("…이후 메시지는 줄였습니다") }
        }
    }
    private func fail() { DispatchQueue.main.async { self.failed += 1 } }

    /// 압축 처리 요약: 몇 개를 변환했는지, 그 밖의 파일, 문제 (앞의 25개)
    private func report(title: String, _ stats: ZipStats) {
        var lines = ["압축 \(stats.archives)개를 열어 문서·PDF \(stats.seen)개 중 GoodNotes 문서 \(stats.converted)개를 변환했습니다 (필기 \(stats.strokes)획)"]
        if !stats.others.isEmpty {
            lines.append("그 밖의 파일: " + stats.others.sorted { $0.value > $1.value }.prefix(6).map { "\($0.key.isEmpty ? "확장자 없음" : "." + $0.key) \($0.value)개" }.joined(separator: ", "))
        }
        lines.append(contentsOf: stats.problems.prefix(25))
        if stats.problems.count > 25 { lines.append("…문제 \(stats.problems.count - 25)개 더") }
        note((["\(title):"] + lines).joined(separator: "\n  "))
    }

    /// .goodnotes(폴더 또는 zip 파일)를 임시 폴더로 복사해 PDF로 바꿉니다. 원본은 그대로 둡니다.
    private func convertCopy(of source: URL, rel: String, work: URL, emit: Emit) {
        let fm = FileManager.default
        let dir = work.appendingPathComponent(UUID().uuidString)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let name = source.lastPathComponent
        var coordError: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(readingItemAt: source, options: [], error: &coordError) { u in
            do { try fm.copyItem(at: u, to: dir.appendingPathComponent(name)) } catch { copyError = error }
        }
        var r = ZipResult()
        if let e = coordError ?? copyError { r.errors.append("\(name): \(e.localizedDescription)") }
        else { ImportModel.convertPackage([name], in: dir, into: &r) }
        let title = (name as NSString).deletingPathExtension
        let relPDF = ((rel as NSString).deletingPathExtension) + ".pdf"
        if r.converted > 0 { emit(dir.appendingPathComponent(title + ".pdf"), relPDF, true) } else { fail() }
        let lines = r.notes + r.errors
        if !lines.isEmpty { note((["\(rel):"] + lines).joined(separator: "\n  ")) }
    }

    /// zip 하나: 목록을 훑어 GoodNotes 문서별로 묶고, 문서 하나씩 풀어 → 변환 → 지우고 → 가져옵니다.
    /// zip 안의 zip(깊이 3까지)도 하나씩 꺼내 같은 방식으로 처리합니다. prefix: 이 zip의 내용이 놓일 폴더 경로
    private func processZip(_ f: URL, prefix: [String], work: URL, depth: Int, stats: ZipStats, emit: Emit) {
        let fm = FileManager.default
        var coordError: NSError?
        NSFileCoordinator().coordinate(readingItemAt: f, options: [], error: &coordError) { u in
            let archive: Archive
            do { archive = try Archive(url: u, accessMode: .read) } catch {
                stats.problems.append("\(f.lastPathComponent): 압축 파일을 열지 못했습니다 (\(error.localizedDescription))")
                fail(); return
            }
            stats.archives += 1
            if depth == 0, let free = try? work.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
               free < 300_000_000 {
                stats.problems.append("\(f.lastPathComponent): 기기의 남은 저장 공간이 \(ByteCountFormatter.string(fromByteCount: Int64(free), countStyle: .file))뿐이라 중단했습니다")
                fail(); return
            }
            // 1) 목록: 문서(.goodnotes)별 항목, 따로 있는 PDF, 안에 든 zip, 그 밖의 파일
            var order: [String] = []
            var groups: [String: [(entry: Entry, parts: [String])]] = [:]
            var pdfs: [(entry: Entry, parts: [String])] = []
            var nested: [(entry: Entry, parts: [String])] = []
            for entry in archive where entry.type == .file {
                let parts = ImportModel.safeParts(entry.path)
                guard let last = parts.last else { continue }
                if parts.contains("__MACOSX") || last.hasPrefix("._") { continue }
                let ext = (last as NSString).pathExtension.lowercased()
                if let k = parts.firstIndex(where: { $0.lowercased().hasSuffix(".goodnotes") }) {
                    let key = parts[0...k].joined(separator: "/")
                    if groups[key] == nil { order.append(key) }
                    groups[key, default: []].append((entry, parts))
                } else if ext == "pdf" {
                    pdfs.append((entry, parts))
                } else if ext == "zip" && depth < 3 {
                    nested.append((entry, parts))
                } else {
                    stats.other(ext)
                }
            }
            stats.seen += order.count + pdfs.count

            // 2) 따로 있는 PDF
            for (entry, parts) in pdfs {
                say("\(stats.seen)개 중 처리 · \(parts.joined(separator: "/"))")
                autoreleasepool {
                    let dest = work.appendingPathComponent(UUID().uuidString).appendingPathComponent(parts.last!)
                    do {
                        try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                        _ = try archive.extract(entry, to: dest)
                        emit(dest, (prefix + parts).joined(separator: "/"), true)
                    } catch { fail(); stats.problems.append("\(parts.joined(separator: "/")): \(error.localizedDescription)") }
                }
            }
            // 3) GoodNotes 문서: 하나씩
            for key in order {
                let pkg = ImportModel.safeParts(key)
                say("문서 · \(key)")
                autoreleasepool {
                    let dir = work.appendingPathComponent(UUID().uuidString)
                    defer { try? fm.removeItem(at: dir) }
                    var firstError: String?
                    for (entry, parts) in groups[key] ?? [] {
                        let dest = parts.reduce(dir) { $0.appendingPathComponent($1) }
                        do {
                            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                            _ = try archive.extract(entry, to: dest)
                        } catch { if firstError == nil { firstError = "\(parts.last ?? ""): \(error.localizedDescription)" } }
                    }
                    var r = ZipResult()
                    ImportModel.convertPackage(pkg, in: dir, into: &r)
                    stats.strokes += r.strokes
                    if r.converted > 0 {
                        stats.converted += 1
                        let title = (pkg.last! as NSString).deletingPathExtension
                        let pdf = pkg.dropLast().reduce(dir) { $0.appendingPathComponent($1) }.appendingPathComponent(title + ".pdf")
                        // dir이 지워지기 전에 임시 위치로 먼저 옮깁니다
                        let keep = work.appendingPathComponent(UUID().uuidString + ".pdf")
                        if (try? fm.moveItem(at: pdf, to: keep)) != nil {
                            emit(keep, (prefix + pkg.dropLast() + [title + ".pdf"]).joined(separator: "/"), true)
                        } else { fail(); stats.problems.append("\(key): PDF를 옮기지 못했습니다") }
                    } else { fail() }
                    for t in r.notes + r.errors { stats.problems.append("\(key): \(t)") }
                    if let e = firstError { stats.problems.append("\(key): \(e)") }
                }
            }
            // 4) 안에 든 zip: 하나씩 꺼내 같은 방식으로
            for (entry, parts) in nested {
                autoreleasepool {
                    let dir = work.appendingPathComponent(UUID().uuidString)
                    defer { try? fm.removeItem(at: dir) }
                    let inner = dir.appendingPathComponent(parts.last!)
                    do {
                        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                        _ = try archive.extract(entry, to: inner)
                    } catch { fail(); stats.problems.append("\(parts.joined(separator: "/")): \(error.localizedDescription)"); return }
                    let childPrefix = ImportModel.zipPrefix(prefix + parts.dropLast(), parts.last!)
                    say("압축 안의 압축 · \(parts.joined(separator: "/"))")
                    processZip(inner, prefix: childPrefix, work: work, depth: depth + 1, stats: stats, emit: emit)
                }
            }
            if order.isEmpty && pdfs.isEmpty && nested.isEmpty && depth == 0 {
                stats.problems.append("\(f.lastPathComponent): 가져올 PDF나 GoodNotes 문서가 없습니다")
            }
        }
        if let e = coordError { stats.problems.append("\(f.lastPathComponent): 읽지 못했습니다 (\(e.localizedDescription))"); fail() }
    }

    private func start(library: Library, release: @escaping () -> Void, producer: @escaping (@escaping Emit) -> Void) {
        guard !running else { return }
        running = true; finished = false
        found = 0; total = 0; skipped = 0; copied = 0; duplicates = 0; failed = 0; pairs = []; messages = []
        status = "시작하는 중…"
        UIApplication.shared.isIdleTimerDisabled = true // 오래 걸려도 화면이 꺼지지 않게
        let target = Library.folder.appendingPathComponent(ImportModel.folderName)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            defer { release() }

            // 이미 라이브러리에 있는 PDF의 해시와 이름 (같은 파일을 두 번 가져오지 않도록)
            var byHash: [String: URL] = [:]
            var byName: [String: (hash: String, url: URL)] = [:]
            for n in library.allNotes() {
                guard let h = ImportModel.hash(n.url) else { continue }
                if byHash[h] == nil { byHash[h] = n.url }
                let key = ImportModel.key(n.title)
                if byName[key] == nil { byName[key] = (h, n.url) }
            }
            let fm = FileManager.default
            let tmpDir = fm.temporaryDirectory.appendingPathComponent("import-\(UUID().uuidString)")
            try? fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: tmpDir) }

            var madeNow = Set<String>() // 이번에 만든 것 (같은 이름의 다른 문서를 "이미 가져옴"으로 착각하지 않도록)
            // 파일 하나를 받을 때마다 바로: 해시 → 같은 파일이면 건너뜀 → 라이브러리로 옮김
            let handle: Emit = { url, rel, owned in
                DispatchQueue.main.async { self.found += 1 }
                var tmp = url
                if !owned {
                    // 조정된 읽기: iCloud에 있어 아직 받지 않은 파일은 이때 내려받습니다
                    tmp = tmpDir.appendingPathComponent(UUID().uuidString + ".pdf")
                    var copyError: Error?
                    var coordError: NSError?
                    NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordError) { u in
                        do { try fm.copyItem(at: u, to: tmp) } catch { copyError = error }
                    }
                    if let e = coordError ?? copyError { self.note("\(rel): 읽지 못했습니다 — \(e.localizedDescription)"); self.fail(); try? fm.removeItem(at: tmp); return }
                }
                guard let h = ImportModel.hash(tmp) else { self.note("\(rel): 파일을 읽지 못했습니다"); self.fail(); try? fm.removeItem(at: tmp); return }
                // 변환해서 만든 파일이 지난번에 가져온 자리에 이미 있으면 다시 만들지 않습니다(변환 결과는 매번 조금씩 달라 해시로는 같은 파일로 안 보입니다)
                if owned, !madeNow.contains(rel), ImportModel.alreadyImported(rel) {
                    DispatchQueue.main.async { self.skipped += 1 }
                    try? fm.removeItem(at: tmp)
                    return
                }
                if byHash[h] != nil {
                    DispatchQueue.main.async { self.duplicates += 1 }
                    try? fm.removeItem(at: tmp)
                    return
                }
                let dest = ImportModel.freeURL(target.appendingPathComponent(rel))
                do {
                    try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.moveItem(at: tmp, to: dest)
                } catch {
                    self.note("\(rel): 저장하지 못했습니다 — \(error.localizedDescription)"); self.fail(); try? fm.removeItem(at: tmp)
                    return
                }
                madeNow.insert(rel)
                let key = ImportModel.key(((rel as NSString).lastPathComponent as NSString).deletingPathExtension)
                if let other = byName[key], other.hash != h {
                    let pair = ImportModel.pair(new: dest, existing: other.url)
                    DispatchQueue.main.async { self.pairs.append(pair) }
                } else if byName[key] == nil {
                    byName[key] = (h, dest)
                }
                byHash[h] = dest
                DispatchQueue.main.async { self.copied += 1 }
            }
            producer(handle)

            DispatchQueue.main.async {
                self.running = false; self.finished = true
                self.status = "끝났습니다"
                UIApplication.shared.isIdleTimerDisabled = false
                library.reload()
            }
        }
    }

    struct ZipResult { var converted = 0; var strokes = 0; var errors: [String] = []; var notes: [String] = [] }

    /// 풀어 놓은 .goodnotes(폴더이거나 zip 파일)를 PDF 하나로 바꿔 같은 자리에 둡니다. 원본 조각은 지웁니다.
    static func convertPackage(_ pkg: [String], in dir: URL, into r: inout ZipResult) {
        let fm = FileManager.default
        let path = pkg.reduce(dir) { $0.appendingPathComponent($1) }
        let title = (pkg.last! as NSString).deletingPathExtension
        var isDir: ObjCBool = false
        fm.fileExists(atPath: path.path, isDirectory: &isDir)
        var root = path
        if !isDir.boolValue {
            // .goodnotes가 zip 파일 하나: 옆에 풀어서 읽습니다
            let tmp = path.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
            do {
                try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
                try fm.unzipItem(at: path, to: tmp)
                root = tmp
            } catch {
                r.errors.append("\(title): \(error.localizedDescription)")
                try? fm.removeItem(at: path)
                return
            }
        }
        defer { try? fm.removeItem(at: path); if root != path { try? fm.removeItem(at: root) } }
        guard let pkgRoot = GoodNotesConverter.packageRoot(in: root) else {
            r.notes.append("GoodNotes 5 형식이라 필기를 읽을 수 없어 가져오지 않았습니다. PDF로 내보내 주세요.")
            return
        }
        let out = path.deletingLastPathComponent().appendingPathComponent(title + ".pdf")
        let c = GoodNotesConverter.convert(package: pkgRoot, to: out)
        // 첫 줄은 "N쪽 PDF로 변환…" 요약이라 문제가 있을 때만 나머지 줄을 알립니다
        r.notes.append(contentsOf: c.notes.dropFirst())
        if c.pdf != nil { r.converted += 1; r.strokes += c.strokes } else { r.notes.append(contentsOf: c.notes.prefix(1)) }
    }

    /// 압축 안의 경로를 조각으로: 빈 조각, ".", ".." 는 버립니다(압축 밖으로 나가는 경로 방지)
    static func safeParts(_ path: String) -> [String] {
        var out: [String] = []
        for sub in path.split(separator: "/") {
            let part = String(sub)
            if part.isEmpty || part == "." || part == ".." { continue }
            out.append(part)
        }
        return out
    }

    /// 이름 비교용: 대소문자, 앞뒤 공백, 끝의 " (1)" 번호를 무시
    static func key(_ name: String) -> String {
        var s = name.lowercased().trimmingCharacters(in: .whitespaces)
        if let r = s.range(of: #"\s*\(\d+\)$"#, options: .regularExpression), r.lowerBound != s.startIndex { s.removeSubrange(r) }
        return s
    }

    private static func pair(new: URL, existing: URL) -> DupePair {
        func info(_ u: URL) -> (Int, Int) {
            (PDFDocument(url: u)?.pageCount ?? 0, (try? FileManager.default.attributesOfItem(atPath: u.path)[.size] as? Int) ?? 0)
        }
        let a = info(new), b = info(existing)
        return DupePair(title: new.deletingPathExtension().lastPathComponent, new: new, existing: existing,
                        newPages: a.0, existingPages: b.0, newSize: a.1, existingSize: b.1)
    }

    /// 폴더 안의 모든 PDF (하위 폴더 포함). iCloud에서 받지 않은 파일(.이름.pdf.icloud)도 실제 이름으로 셉니다.
    static func scan(_ root: URL) -> [(url: URL, rel: String)] {
        var out: [(URL, String)] = []
        var seen = Set<String>()
        let base = root.resolvingSymlinksInPath().path
        guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey], options: []) else { return [] }
        for case let u as URL in e {
            var real = u
            let name = u.lastPathComponent
            if u.pathComponents.contains(where: { $0.lowercased().hasSuffix(".goodnotes") }) { continue } // 아래에서 따로 변환
            if u.pathComponents.contains("__MACOSX") || (name.hasPrefix("._") && !name.hasSuffix(".icloud")) { continue } // macOS가 압축에 넣는 찌꺼기
            if name.hasPrefix("."), name.hasSuffix(".icloud") {
                real = u.deletingLastPathComponent().appendingPathComponent(String(name.dropFirst().dropLast(".icloud".count)))
            }
            guard real.pathExtension.lowercased() == "pdf" else { continue }
            let p = real.resolvingSymlinksInPath().path
            guard p.hasPrefix(base + "/"), seen.insert(p).inserted else { continue }
            out.append((real, String(p.dropFirst(base.count + 1))))
        }
        return out.sorted { $0.1.localizedStandardCompare($1.1) == .orderedAscending }
    }

    static func hash(_ url: URL) -> String? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        var sha = SHA256()
        while true {
            guard let chunk = try? h.read(upToCount: 1 << 20) else { return nil }
            if chunk.isEmpty { break }
            sha.update(data: chunk)
        }
        return sha.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func freeURL(_ u: URL) -> URL {
        let fm = FileManager.default
        guard fm.fileExists(atPath: u.path) else { return u }
        let dir = u.deletingLastPathComponent(), name = u.deletingPathExtension().lastPathComponent, ext = u.pathExtension
        var k = 2
        while fm.fileExists(atPath: dir.appendingPathComponent("\(name) \(k).\(ext)").path) { k += 1 }
        return dir.appendingPathComponent("\(name) \(k).\(ext)")
    }
}

/// 가져오기 화면이 열리면서 바로 띄울 선택창
enum ImportStart { case none, folder, files }

/// 가져오기 화면: 처음 실행할 때, 그리고 문서 화면의 가져오기 메뉴에서 언제든 열 수 있습니다
struct ImportSheet: View {
    @EnvironmentObject var library: Library
    @Environment(\.dismiss) var dismiss
    @StateObject private var model = ImportModel()
    @State private var pickingFolder = false
    @State private var pickingFiles = false
    @State private var showHelp = false
    let firstRun: Bool
    var start: ImportStart = .none

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if firstRun { Text("MyGoodNotes에 오신 것을 환영합니다").font(.title2.bold()) }
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: library.iCloudReady ? "icloud.fill" : "icloud.slash").foregroundStyle(library.iCloudReady ? accent : .orange)
                        Text(library.iCloudReady ? "iCloud의 'MyGoodNotes > 자료' 폴더를 만들었습니다. 노트는 그 안에 저장되어 다른 기기와 동기화됩니다."
                                                 : "iCloud를 쓸 수 없어 이 기기에만 저장합니다. 설정 앱에서 iCloud Drive를 켜면 다음 실행부터 자료 폴더가 만들어집니다.")
                            .font(.subheadline)
                    }
                    Divider()
                    Text("GoodNotes에서 가져오기").font(.headline)
                    DisclosureGroup(isExpanded: $showHelp) { help } label: { Text("GoodNotes에서 PDF로 내보내는 방법").font(.subheadline.bold()) }
                    Text("압축을 풀어 둔 폴더(PDF나 GoodNotes 4 .goodnotes 문서가 들어 있는 트리)를 고르면 앱이 하위 폴더까지 읽어 들여 폴더 구조 그대로 가져옵니다. 압축 파일(zip)을 직접 고를 수도 있습니다. 내용이 완전히 같은 파일은 한 벌만 남기고, 원본 파일은 지우지 않습니다.")
                        .font(.subheadline).foregroundStyle(.secondary)

                    if model.running || model.finished {
                        VStack(alignment: .leading, spacing: 6) {
                            if model.running {
                                if model.total > 0 { ProgressView(value: Double(min(model.total, model.copied + model.duplicates + model.failed + model.skipped)), total: Double(model.total)) } else { ProgressView() }
                            }
                            Text(model.status).font(.footnote).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                            Text((model.total > 0 ? "전체 \(model.total)개 · " : "") + "가져옴 \(model.copied)개 · 이미 가져와서 건너뜀 \(model.skipped)개 · 같은 파일이라 건너뜀 \(model.duplicates)개 · 실패 \(model.failed)개").font(.subheadline)
                        }
                    }
                    if !model.messages.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("압축 파일").font(.subheadline.bold())
                            ForEach(Array(model.messages.enumerated()), id: \.offset) { _, m in Text(m).font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                    if !model.pairs.isEmpty { pairsView }

                    Button { pickingFolder = true } label: {
                        Label(model.finished ? "다른 폴더 가져오기" : "폴더 선택 (PDF · GoodNotes 문서)", systemImage: "folder.badge.plus").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent).controlSize(.large).disabled(model.running)
                    Button { pickingFiles = true } label: {
                        Label("PDF · 압축 파일(zip) 골라서 가져오기", systemImage: "doc.zipper").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered).controlSize(.large).disabled(model.running)
                    .fileImporter(isPresented: $pickingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                        if case .success(let urls) = result { model.run(files: urls, library: library) }
                    }
                }
                .padding(24)
            }
            .navigationTitle(firstRun ? "처음 설정" : "GoodNotes 가져오기")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(model.finished ? "완료" : (firstRun ? "건너뛰기" : "닫기")) { dismiss() }.disabled(model.running)
                }
            }
            .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder]) { result in
                if case .success(let url) = result { model.run(folder: url, library: library) }
            }
        }
        .interactiveDismissDisabled(model.running)
        .onAppear {
            // 메뉴에서 "폴더 가져오기"를 골랐으면 화면이 뜬 뒤 바로 폴더 선택창을 띄웁니다
            guard start != .none else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                if start == .folder { pickingFolder = true } else { pickingFiles = true }
            }
        }
    }

    private var help: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("방법 1 · 자동 백업 (문서가 많을 때 추천)").font(.footnote.bold())
            Text("GoodNotes 설정 → 자동 백업 → 켜기 → 백업 위치를 iCloud Drive로, 형식을 PDF로 고릅니다. 백업이 끝나면 iCloud Drive의 GoodNotes 폴더가 만들어지고, 노트북 폴더 구조가 그대로 유지됩니다. 여기서 그 폴더를 고르세요.")
            Text("방법 2 · 직접 내보내기").font(.footnote.bold())
            Text("GoodNotes 문서 목록 → 선택 → 여러 문서를 고르고 → 내보내기 → PDF → 파일에 저장으로 iCloud Drive나 '나의 iPad'의 폴더에 둡니다. 여기서 그 폴더(또는 PDF·zip 파일)를 고르세요. GoodNotes가 zip으로 묶어 내보냈다면 그 zip을 그대로 고르면 됩니다.")
            Text("알아 두세요").font(.footnote.bold())
            Text("• GoodNotes에서 쓴 필기는 내보낼 때 쪽 그림에 합쳐져, 가져온 뒤에는 지우거나 옮길 수 없고 보이기만 합니다. 새로 쓰는 필기는 그대로 쓰고 지울 수 있습니다.\n• GoodNotes 4로 내보낸 .goodnotes 문서(zip 안이나 폴더 안)는 쪽 구성과 배경 PDF를 PDF 하나로 바꿔 가져옵니다. 그 안에 필기(획) 파일이 있으면 읽지 못한다고 알려 줍니다.\n• GoodNotes 5 이상의 .goodnotes는 필기를 읽을 수 없어 가져오지 않습니다. 그 문서는 PDF로 내보내세요.\n• 같은 문서를 다시 내보내면 파일이 조금씩 달라 같은 파일로 인식되지 않습니다. 그런 것은 아래 '이름이 같은 파일' 목록에서 고르세요.")
        }
        .font(.footnote).foregroundStyle(.secondary)
        .padding(.top, 6)
    }

    private func sizeText(_ n: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file) }

    private var pairsView: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("이름이 같은 파일 \(model.pairs.count)쌍").font(.headline)
            Text("내용이 달라 자동으로 지우지 않았습니다. 같은 문서를 다시 내보낸 것이면 한쪽을 지우세요. 지우기는 되돌릴 수 없습니다.").font(.footnote).foregroundStyle(.secondary)
            ForEach(model.pairs) { p in
                VStack(alignment: .leading, spacing: 6) {
                    Text(p.title).font(.subheadline.bold())
                    Text("새로 가져옴: \(p.newPages)쪽 · \(sizeText(p.newSize))").font(.caption)
                    Text("기존: \(p.existingPages)쪽 · \(sizeText(p.existingSize))").font(.caption)
                    HStack {
                        Button("새로 가져온 것 지우기", role: .destructive) { remove(p, keepNew: false) }
                        Button("기존 것 지우기", role: .destructive) { remove(p, keepNew: true) }
                        Button("둘 다 두기") { model.pairs.removeAll { $0.id == p.id } }
                    }
                    .buttonStyle(.bordered).font(.caption)
                }
                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color(white: 0.18)))
            }
        }
    }

    private func remove(_ p: DupePair, keepNew: Bool) {
        let gone = keepNew ? p.existing : p.new
        try? FileManager.default.removeItem(at: gone)
        model.pairs.removeAll { $0.id == p.id }
        library.reload()
    }
}
