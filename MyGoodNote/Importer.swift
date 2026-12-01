import CryptoKit
import Foundation
import PDFKit
import SwiftUI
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
    @Published var copied = 0
    @Published var duplicates = 0
    @Published var failed = 0
    /// 이름은 같지만 내용이 다른 파일 쌍: 사람이 확인해야 합니다
    @Published var pairs: [DupePair] = []
    /// 압축 파일 안의 구성과 오류 (왜 안 됐는지 보이도록)
    @Published var messages: [String] = []

    static let folderName = "GoodNotes 가져옴"

    func run(folder: URL, library: Library) {
        let scoped = folder.startAccessingSecurityScopedResource()
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("gn-\(UUID().uuidString)")
        start(library: library, release: {
            if scoped { folder.stopAccessingSecurityScopedResource() }
            try? FileManager.default.removeItem(at: work)
        }) { [weak self] in
            var out = ImportModel.scan(folder)
            // 폴더 안의 GoodNotes 문서(.goodnotes): 원본은 건드리지 않고 임시 폴더에 복사해서 변환
            let base = folder.resolvingSymlinksInPath().path
            if let e = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: []) {
                for case let u as URL in e where u.pathExtension.lowercased() == "goodnotes" {
                    e.skipDescendants()
                    let p = u.resolvingSymlinksInPath().path
                    let rel = p.hasPrefix(base + "/") ? String(p.dropFirst(base.count + 1)) : u.lastPathComponent
                    self?.convertCopy(of: u, rel: rel, work: work, into: &out)
                }
            }
            return out
        }
    }

    /// .goodnotes(폴더 또는 zip 파일)를 임시 폴더로 복사해 PDF로 바꾸고, 가져올 목록에 넣습니다. 원본은 그대로 둡니다.
    private func convertCopy(of source: URL, rel: String, work: URL, into out: inout [(url: URL, rel: String)]) {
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
        if r.converted > 0 { out.append((url: dir.appendingPathComponent(title + ".pdf"), rel: relPDF)) }
        else { DispatchQueue.main.async { self.failed += 1 } }
        let lines = r.notes + r.errors
        DispatchQueue.main.async { self.messages.append((["\(rel):"] + lines).joined(separator: "\n  ")) }
    }

    /// PDF 파일과 압축 파일(.zip). 압축 파일은 임시 폴더에 풀어, 안의 PDF를 폴더 구조 그대로 가져옵니다.
    func run(files: [URL], library: Library) {
        let scopes = files.map { ($0, $0.startAccessingSecurityScopedResource()) }
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("unzip-\(UUID().uuidString)")
        start(library: library, release: {
            for (u, s) in scopes where s { u.stopAccessingSecurityScopedResource() }
            try? FileManager.default.removeItem(at: work)
        }) { [weak self] in
            var out: [(url: URL, rel: String)] = []
            let fm = FileManager.default
            for f in files {
                let ext = f.pathExtension.lowercased()
                if ext == "pdf" { out.append((url: f, rel: f.lastPathComponent)); continue }
                if ext == "goodnotes" { self?.convertCopy(of: f, rel: f.lastPathComponent, work: work, into: &out); continue }
                guard ext == "zip" else { continue }
                let name = f.deletingPathExtension().lastPathComponent
                let dir = work.appendingPathComponent(UUID().uuidString)
                DispatchQueue.main.async { self?.status = "압축 푸는 중… \(f.lastPathComponent)" }
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
                // 조정된 읽기: iCloud에서 아직 받지 않은 압축 파일은 이때 내려받습니다
                var coordError: NSError?
                var result: ZipResult?
                NSFileCoordinator().coordinate(readingItemAt: f, options: [], error: &coordError) { u in
                    result = ImportModel.extractPDFs(from: u, to: dir)
                }
                var lines: [String] = []
                if let e = coordError { lines.append("읽지 못했습니다: \(e.localizedDescription)") }
                if let r = result {
                    let others = r.others.sorted { $0.value > $1.value }.map { "\($0.key.isEmpty ? "확장자 없음" : "." + $0.key) \($0.value)개" }.joined(separator: ", ")
                    lines.append("PDF \(r.extracted)개를 가져올 준비를 했습니다" + (r.converted > 0 ? " (GoodNotes 문서 \(r.converted)개 변환 포함)" : "") + (others.isEmpty ? "" : " · 그 밖의 파일: \(others)"))
                    lines.append(contentsOf: r.notes.prefix(8))
                    lines.append(contentsOf: r.errors.prefix(5))
                    if r.errors.count > 5 { lines.append("…오류 \(r.errors.count)개") }
                    if r.openFailed { DispatchQueue.main.async { self?.failed += 1 } }
                    else if r.extracted == 0 && r.notes.isEmpty { lines.append("가져올 PDF나 GoodNotes 문서가 없는 압축 파일입니다.") }
                }
                let header = "\(f.lastPathComponent):"
                DispatchQueue.main.async { self?.messages.append(([header] + lines).joined(separator: "\n  ")) }
                if coordError != nil { DispatchQueue.main.async { self?.failed += 1 } }
                out += ImportModel.scan(dir).map { (url: $0.url, rel: name + "/" + $0.rel) }
            }
            return out
        }
    }

    private func start(library: Library, release: @escaping () -> Void, list: @escaping () -> [(url: URL, rel: String)]) {
        guard !running else { return }
        running = true; finished = false
        found = 0; copied = 0; duplicates = 0; failed = 0; pairs = []; messages = []
        status = "파일을 찾는 중…"
        let target = Library.folder.appendingPathComponent(ImportModel.folderName)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            defer { release() }
            let files = list()
            DispatchQueue.main.async { self.found = files.count }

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

            for (k, f) in files.enumerated() {
                DispatchQueue.main.async { self.status = "\(k + 1) / \(files.count)  \(f.rel)" }
                // 조정된 읽기: iCloud에 있어 아직 받지 않은 파일은 이때 내려받습니다
                let tmp = tmpDir.appendingPathComponent(UUID().uuidString + ".pdf")
                var copyError: Error?
                var coordError: NSError?
                NSFileCoordinator().coordinate(readingItemAt: f.url, options: [], error: &coordError) { u in
                    do { try fm.copyItem(at: u, to: tmp) } catch { copyError = error }
                }
                guard coordError == nil, copyError == nil, let h = ImportModel.hash(tmp) else {
                    DispatchQueue.main.async { self.failed += 1 }
                    try? fm.removeItem(at: tmp)
                    continue
                }
                if byHash[h] != nil {
                    DispatchQueue.main.async { self.duplicates += 1 }
                    try? fm.removeItem(at: tmp)
                    continue
                }
                let dest = ImportModel.freeURL(target.appendingPathComponent(f.rel))
                do {
                    try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.moveItem(at: tmp, to: dest)
                } catch {
                    DispatchQueue.main.async { self.failed += 1 }
                    try? fm.removeItem(at: tmp)
                    continue
                }
                let key = ImportModel.key(f.url.deletingPathExtension().lastPathComponent)
                if let other = byName[key], other.hash != h {
                    let pair = ImportModel.pair(new: dest, existing: other.url)
                    DispatchQueue.main.async { self.pairs.append(pair) }
                } else if byName[key] == nil {
                    byName[key] = (h, dest)
                }
                byHash[h] = dest
                DispatchQueue.main.async { self.copied += 1 }
            }
            DispatchQueue.main.async {
                self.running = false; self.finished = true
                self.status = "끝났습니다"
                library.reload()
            }
        }
    }

    struct ZipResult { var extracted = 0; var converted = 0; var others: [String: Int] = [:]; var errors: [String] = []; var notes: [String] = []; var openFailed = false }

    /// zip 안의 PDF만 항목마다 꺼냅니다(다른 항목이 이상해도 PDF는 풀리도록). 폴더 구조는 그대로 두고, 경로의 .. 는 버립니다.
    static func extractPDFs(from zip: URL, to dir: URL) -> ZipResult {
        var r = ZipResult()
        let archive: Archive
        do { archive = try Archive(url: zip, accessMode: .read) } catch {
            r.openFailed = true
            r.errors.append("압축 파일을 열지 못했습니다: \(error.localizedDescription) (\((error as NSError).domain) \((error as NSError).code))")
            return r
        }
        let fm = FileManager.default
        var packages: [[String]] = []   // 풀어 놓은 GoodNotes 문서(.goodnotes)의 경로
        for entry in archive where entry.type == .file {
            let parts = ImportModel.safeParts(entry.path)
            guard let last = parts.last else { continue }
            if parts.contains("__MACOSX") || last.hasPrefix("._") { continue }
            let dest = parts.reduce(dir) { $0.appendingPathComponent($1) }
            // GoodNotes 문서: 폴더로 묶여 있으면 그 안의 파일을 모두, 파일 하나(.goodnotes, 그 자체가 zip)면 그대로 꺼냅니다
            if let k = parts.firstIndex(where: { $0.lowercased().hasSuffix(".goodnotes") }) {
                do {
                    try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                    _ = try archive.extract(entry, to: dest)
                    let pkg = Array(parts[0...k])
                    if !packages.contains(pkg) { packages.append(pkg) }
                } catch { r.errors.append("\(last): \(error.localizedDescription)") }
                continue
            }
            let ext = (last as NSString).pathExtension.lowercased()
            guard ext == "pdf" else { r.others[ext, default: 0] += 1; continue }
            do {
                try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                _ = try archive.extract(entry, to: dest)
                r.extracted += 1
            } catch {
                r.errors.append("\(last): \(error.localizedDescription)")
            }
        }
        for pkg in packages { convertPackage(pkg, in: dir, into: &r) }
        return r
    }

    /// 풀어 놓은 .goodnotes(폴더이거나 zip 파일)를 PDF 하나로 바꿔 같은 자리에 둡니다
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
        guard let pkgRoot = GoodNotesConverter.packageRoot(in: root) else {
            r.notes.append("\(title): GoodNotes 5 형식이라 필기를 읽을 수 없어 가져오지 않았습니다. PDF로 내보내 주세요.")
            try? fm.removeItem(at: path); if root != path { try? fm.removeItem(at: root) }
            return
        }
        let out = path.deletingLastPathComponent().appendingPathComponent(title + ".pdf")
        let c = GoodNotesConverter.convert(package: pkgRoot, to: out)
        r.notes.append(contentsOf: c.notes.map { "\(title): \($0)" })
        if c.pdf != nil { r.extracted += 1; r.converted += 1 }
        // 원본 조각들은 지웁니다(그 안의 PDF가 필기 없이 따로 가져와지지 않도록)
        try? fm.removeItem(at: path); if root != path { try? fm.removeItem(at: root) }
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

/// 처음 실행할 때(그리고 신규… 메뉴에서) 나오는 가져오기 화면
struct ImportSheet: View {
    @EnvironmentObject var library: Library
    @Environment(\.dismiss) var dismiss
    @StateObject private var model = ImportModel()
    @State private var pickingFolder = false
    @State private var pickingFiles = false
    @State private var showHelp = false
    let firstRun: Bool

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
                    Text("내보낸 PDF(또는 GoodNotes 4 .goodnotes 문서)가 들어 있는 폴더, 또는 그것을 묶은 압축 파일(zip)을 고르면 하위 폴더 구조까지 그대로 가져옵니다. 내용이 완전히 같은 파일은 한 벌만 남기고, 원본 파일은 지우지 않습니다.")
                        .font(.subheadline).foregroundStyle(.secondary)

                    if model.running || model.finished {
                        VStack(alignment: .leading, spacing: 6) {
                            if model.running { ProgressView(value: Double(model.copied + model.duplicates + model.failed), total: Double(max(1, model.found))) }
                            Text(model.status).font(.footnote).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                            Text("찾은 PDF \(model.found)개 · 가져옴 \(model.copied)개 · 같은 파일이라 건너뜀 \(model.duplicates)개 · 실패 \(model.failed)개").font(.subheadline)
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
                        Label(model.finished ? "다른 폴더 가져오기" : "PDF 폴더 선택", systemImage: "folder.badge.plus").frame(maxWidth: .infinity)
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
