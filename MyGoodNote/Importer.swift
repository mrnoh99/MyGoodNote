import CryptoKit
import Foundation
import PDFKit
import SwiftUI
import os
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
    /// 이미 가져온 문서도 다시 변환해 덮어씀 (필기를 새로 읽을 수 있게 된 뒤 갱신하려고)
    /// 켜 둔 값을 기억합니다 (가져오기 메뉴의 스위치와 같은 값)
    @Published var overwrite = UserDefaults.standard.bool(forKey: "importOverwrite") { didSet { UserDefaults.standard.set(overwrite, forKey: "importOverwrite") } }
    private var redoRun = false
    @Published var copied = 0
    @Published var duplicates = 0
    @Published var failed = 0
    /// 이름은 같지만 내용이 다른 파일 쌍: 사람이 확인해야 합니다
    @Published var pairs: [DupePair] = []
    /// 압축 파일 안의 구성과 오류 (왜 안 됐는지 보이도록)
    @Published var messages: [String] = []
    /// 지금 처리 중인 문서와 단계, 시작한 때 (멈춘 것인지 오래 걸리는 것인지 보이도록)
    @Published var currentDoc = ""
    @Published var currentStep = ""
    @Published var currentSince: Date?
    private let flagLock = NSLock()
    private var skipFlag = false
    private var cancelFlag = false
    /// 사용자가 "이 문서 건너뛰기" 또는 "중단"을 눌렀는지 (변환·추출 중간중간에 확인)
    var stopFlag: Bool { flagLock.lock(); defer { flagLock.unlock() }; return skipFlag || cancelFlag }
    var cancelled: Bool { flagLock.lock(); defer { flagLock.unlock() }; return cancelFlag }
    func skipCurrent() { flagLock.lock(); skipFlag = true; flagLock.unlock(); addLog("사용자: 이 문서 건너뛰기") }
    func cancel() { flagLock.lock(); cancelFlag = true; flagLock.unlock(); addLog("사용자: 중단") }
    private func resetFlags() { flagLock.lock(); skipFlag = false; cancelFlag = false; flagLock.unlock() }

    /// 새 문서를 시작: 건너뛰기 표시는 지우고 시각을 기록
    /// where the import is, kept on disk before each step: if the app dies there, the next 진단 says which document (and which PDF inside it) it was
    static func crumb(_ s: String?) {
        if let s { UserDefaults.standard.set(s + " · 남은 메모리 \(os_proc_available_memory() / 1_048_576)MB", forKey: "importCrumb") } else { UserDefaults.standard.removeObject(forKey: "importCrumb") }
        UserDefaults.standard.synchronize()
    }
    static var crumbDoc = ""

    private func beginDoc(_ name: String) {
        ImportModel.crumbDoc = name
        ImportModel.crumb("문서 \(name)")
        flagLock.lock(); skipFlag = false; flagLock.unlock()
        DispatchQueue.main.async { self.currentDoc = name; self.currentStep = ""; self.currentSince = Date() }
    }

    private var lastStepLog = Date.distantPast
    /// 변환 단계 표시 (화면에는 바로, 기록에는 5초에 한 번만)
    func setStep(_ text: String) {
        DispatchQueue.main.async { self.currentStep = text }
        if Date().timeIntervalSince(lastStepLog) > 5 || !text.hasPrefix("쪽 ") { lastStepLog = Date(); addLog("  단계: \(text)") }
    }

    /// 자체 진단: 자세한 기록 (복사해서 보낼 수 있게)
    @Published var log: [String] = []
    private let logStart = Date()

    /// 기록 한 줄 (4000줄까지)
    func addLog(_ text: String) {
        let t = String(format: "%7.1fs ", Date().timeIntervalSince(logStart))
        DispatchQueue.main.async {
            if self.log.count < 4000 { self.log.append(t + text) }
            else if self.log.count == 4000 { self.log.append("…기록이 너무 길어 여기서 줄였습니다") }
        }
    }

    static let folderName = "GoodNotes 가져옴"
    /// 진단에 찍어 어느 빌드인지 알아보기 위한 표식 (기능을 바꿀 때마다 올립니다)
    static let buildTag = "r62 큰 PDF는 어떤 경우에도 PDFKit으로 열지 않음"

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
            self.addLog("폴더 스캔: PDF \(pdfs.count), .goodnotes \(docs.count), zip \(zips.count), 기타 \(others.sorted { $0.value > $1.value }.prefix(8).map { "\($0.key.isEmpty ? "(없음)" : $0.key)=\($0.value)" }.joined(separator: ","))")
            for (label, list) in [("PDF", pdfs), (".goodnotes", docs), ("zip", zips)] { for f in list.prefix(3) { self.addLog("  \(label) 예: \(f.rel)") } }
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
            for f in pdfs { if self.cancelled { break }; n += 1; self.say("\(n) / \(all)  \(f.rel)"); emit(f.url, f.rel, false) }
            for d in docs {
                if self.cancelled { break }
                n += 1
                let relPDF = ((d.rel as NSString).deletingPathExtension) + ".pdf"
                if !self.redoRun, ImportModel.alreadyImported(relPDF) { DispatchQueue.main.async { self.skipped += 1 }; continue }
                self.say("\(n) / \(all)  \(d.rel)")
                autoreleasepool { self.convertCopy(of: d.url, rel: d.rel, work: work, emit: emit) }
            }
            for z in zips {
                if self.cancelled { break }
                n += 1
                let parent = ImportModel.safeParts(z.rel).dropLast()
                // "이름.goodnotes.zip"은 한 문서: 이미 가져왔으면 압축을 열지 않고 건너뜁니다
                let lower = z.url.lastPathComponent.lowercased()
                if lower.hasSuffix(".goodnotes.zip") {
                    let title = String(z.url.lastPathComponent.dropLast(".goodnotes.zip".count))
                    let relPDF = (Array(parent) + [title + ".pdf"]).joined(separator: "/")
                    if !self.redoRun, ImportModel.alreadyImported(relPDF) { DispatchQueue.main.async { self.skipped += 1 }; continue }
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
        FileManager.default.fileExists(atPath: Library.folder.appendingPathComponent(ImportModel.folderName).appendingPathComponent(fixPath(relPDF)).path)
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
        beginDoc(rel)
        let t0 = Date()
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
        addLog("문서 \(rel): " + (r.info + r.errors).joined(separator: " / ") + " (\(Int(Date().timeIntervalSince(t0)))초)")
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
                addLog("압축 열기 실패 \(f.path): \(ImportModel.describe(error))")
                stats.problems.append("\(f.lastPathComponent): 압축 파일을 열지 못했습니다 (\(ImportModel.describe(error)))")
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
            // 압축 이름과 같은 최상위 폴더가 하나뿐이면 그 단계는 한 번만 만듭니다(All.zip → All/All 방지)
            var tops = Set<String>()
            for entry in archive where entry.type == .file {
                let ps = ImportModel.safeParts(entry.path).filter { $0 != "" }
                if ps.contains("__MACOSX") || (ps.last?.hasPrefix("._") ?? true) { continue }
                tops.insert(ImportModel.fixName(ps[0]))
                if tops.count > 1 { break }
            }
            let stripTop = depth == 0 && tops.count == 1 && prefix.last.map { tops.contains($0) } == true
            for entry in archive where entry.type == .file {
                // 압축 안의 이름도 깨져 있거나 너무 길 수 있어 풀기 전에 바로잡습니다(길면 폴더를 만들지 못합니다)
                var parts = ImportModel.safeParts(entry.path).map { ImportModel.fixName($0) }
                if stripTop && parts.count > 1 { parts.removeFirst() }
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
                if cancelled { break }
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
                if cancelled { break }
                say("문서 · \(key)")
                beginDoc(key)
                let t0 = Date()
                autoreleasepool {
                    let dir = work.appendingPathComponent(UUID().uuidString)
                    defer { try? fm.removeItem(at: dir) }
                    var firstError: String?
                    for (entry, parts) in groups[key] ?? [] {
                        if stopFlag { break }
                        let dest = parts.reduce(dir) { $0.appendingPathComponent($1) }
                        do {
                            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                            _ = try archive.extract(entry, to: dest)
                        } catch { if firstError == nil { firstError = "\(parts.last ?? ""): \(error.localizedDescription)" } }
                    }
                    var r = ZipResult()
                    ImportModel.convertPackage(pkg, in: dir, into: &r)
                    addLog("문서 \(key): " + (r.info + r.errors).joined(separator: " / ") + (firstError.map { " / 추출 오류: \($0)" } ?? "") + " (\(Int(Date().timeIntervalSince(t0)))초)")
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
                if cancelled { break }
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
        if let e = coordError { addLog("압축 읽기 실패 \(f.path): \(ImportModel.describe(e))"); stats.problems.append("\(f.lastPathComponent): 읽지 못했습니다 (\(ImportModel.describe(e)))"); fail() }
    }

    private func start(library: Library, release: @escaping () -> Void, producer: @escaping (@escaping Emit) -> Void) {
        guard !running else { return }
        running = true; finished = false
        found = 0; total = 0; skipped = 0; copied = 0; duplicates = 0; failed = 0; pairs = []; messages = []; log = []
        status = "시작하는 중…"
        addLog("가져오기 시작 · 빌드 \(ImportModel.buildTag) · 다시 변환해 덮어쓰기 \(overwrite ? "켜짐" : "꺼짐")")
        GoodNotesConverter.resetDumps()
        UIApplication.shared.isIdleTimerDisabled = true // 오래 걸려도 화면이 꺼지지 않게
        resetFlags()
        redoRun = overwrite
        currentDoc = ""; currentStep = ""; currentSince = nil
        GoodNotesConverter.shouldStop = { [weak self] in self?.stopFlag ?? false }
        GoodNotesConverter.stepHandler = { [weak self] s in self?.setStep(s) }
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
            let handle: Emit = { url, rawRel, owned in
                let rel = ImportModel.fixPath(rawRel)
                if rel != rawRel { self.addLog("이름 보정: \(rawRel) → \(rel)") }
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
                    if let e = coordError ?? copyError {
                        let why = ImportModel.describe(e)
                        self.addLog("복사 실패 \(rel): \(why) (원본 \(url.path))")
                        self.note("\(rel): 읽지 못했습니다 — \(why)"); self.fail(); try? fm.removeItem(at: tmp); return
                    }
                }
                let hr = ImportModel.hashResult(tmp)
                guard let h = hr.hash else {
                    let size = (try? fm.attributesOfItem(atPath: tmp.path)[.size] as? Int) ?? -1
                    self.addLog("해시 실패 \(rel): \(hr.error ?? "알 수 없음") (크기 \(size))")
                    self.note("\(rel): 파일을 읽지 못했습니다 — \(hr.error ?? "알 수 없음")"); self.fail(); try? fm.removeItem(at: tmp); return
                }
                // 변환해서 만든 파일이 지난번에 가져온 자리에 이미 있으면 다시 만들지 않습니다(변환 결과는 매번 조금씩 달라 해시로는 같은 파일로 안 보입니다)
                if owned, !self.redoRun, !madeNow.contains(rel), ImportModel.alreadyImported(rel) {
                    self.addLog("건너뜀(이미 있음) \(rel)")
                    DispatchQueue.main.async { self.skipped += 1 }
                    try? fm.removeItem(at: tmp)
                    return
                }
                if byHash[h] != nil {
                    self.addLog("건너뜀(같은 내용) \(rel) = \(byHash[h]!.lastPathComponent)")
                    DispatchQueue.main.async { self.duplicates += 1 }
                    try? fm.removeItem(at: tmp)
                    return
                }
                let dest0 = target.appendingPathComponent(rel)
                let dest: URL
                if self.redoRun, owned, !madeNow.contains(rel), fm.fileExists(atPath: dest0.path) {
                    try? fm.removeItem(at: dest0) // 다시 변환한 문서: 같은 이름 뒤에 번호를 붙이지 않고 덮어씁니다
                    dest = dest0
                } else {
                    dest = ImportModel.freeURL(dest0)
                }
                do {
                    try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.moveItem(at: tmp, to: dest)
                } catch {
                    self.addLog("저장 실패 \(rel): \(ImportModel.describe(error))")
                    self.note("\(rel): 저장하지 못했습니다 — \(ImportModel.describe(error))"); self.fail(); try? fm.removeItem(at: tmp)
                    return
                }
                madeNow.insert(rel)
                self.addLog("가져옴 \(rel)")
                let key = ImportModel.key(((rel as NSString).lastPathComponent as NSString).deletingPathExtension)
                if let other = byName[key], other.hash != h, other.url != dest {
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
                ImportModel.crumb(nil)
                self.running = false; self.finished = true
                self.status = "끝났습니다"
                UIApplication.shared.isIdleTimerDisabled = false
                self.currentDoc = ""; self.currentStep = ""; self.currentSince = nil
                GoodNotesConverter.shouldStop = { false }
                GoodNotesConverter.stepHandler = { _ in }
                library.clearThumbnails()
                library.reload()
            }
        }
    }

    struct ZipResult { var converted = 0; var strokes = 0; var errors: [String] = []; var notes: [String] = []; var info: [String] = [] }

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
        let out = path.deletingLastPathComponent().appendingPathComponent(title + ".pdf")
        let c: GoodNotesConverter.Result
        if let pkgRoot = GoodNotesConverter.packageRoot(in: root) {
            c = GoodNotesConverter.convert(package: pkgRoot, to: out)            // GoodNotes 4
        } else if let g5 = GoodNotesConverter.gn5Root(in: root) {
            c = GoodNotesConverter.convertGN5(package: g5, to: out)              // GoodNotes 5 이상
        } else {
            r.notes.append("알 수 없는 GoodNotes 형식이라 가져오지 않았습니다. PDF로 내보내 주세요.")
            return
        }
        // 첫 줄은 "N쪽 PDF로 변환…" 요약이라 문제가 있을 때만 나머지 줄을 알립니다
        r.info.append(contentsOf: c.notes)
        r.info.append(contentsOf: c.dumps)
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

    /// 복사해서 보낼 수 있는 진단 문서: 앱·기기 정보, 숫자, 화면 메시지, 자세한 기록
    func diagnosticText(library: Library) -> String {
        let info = Bundle.main.infoDictionary
        let values = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        let free: Int64? = values?.volumeAvailableCapacityForImportantUsage
        var t = "MyGoodNotes 가져오기 진단\n"
        if !running, let c = UserDefaults.standard.string(forKey: "importCrumb") {
            t += "⚠️ 지난 가져오기가 끝나지 않고 멈췄습니다 (앱이 죽었을 수 있음). 마지막 위치: \(c)\n"
        }
        t += "앱 \(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?")) · 빌드 \(ImportModel.buildTag) · 다시 변환해 덮어쓰기 \(overwrite ? "켜짐" : "꺼짐")\n"
        t += "기기 \(UIDevice.current.model) · \(UIDevice.current.systemName) \(UIDevice.current.systemVersion)\n"
        t += "남은 저장 공간 \(free.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "알 수 없음")\n"
        t += "iCloud \(library.iCloudReady ? "연결됨" : "연결 안 됨") · 라이브러리 \(Library.folder.path)\n"
        t += "상태: \(running ? "진행 중" : finished ? "끝남" : "시작 전") · \(status)\n"
        t += "전체 \(total) · 찾음 \(found) · 가져옴 \(copied) · 이미 가져옴 \(skipped) · 같은 파일 \(duplicates) · 실패 \(failed) · 이름 같은 쌍 \(pairs.count)\n"
        if !messages.isEmpty { t += "\n[화면 메시지]\n" + messages.joined(separator: "\n") + "\n" }
        t += "\n[기록]\n" + log.joined(separator: "\n") + "\n"
        return t
    }

    /// 이름 비교용: 대소문자, 앞뒤 공백, 끝의 " (1)" 번호를 무시
    static func key(_ name: String) -> String {
        var s = name.lowercased().trimmingCharacters(in: .whitespaces)
        if let r = s.range(of: #"\s*\(\d+\)$"#, options: .regularExpression), r.lowerBound != s.startIndex { s.removeSubrange(r) }
        return s
    }

    private static func pair(new: URL, existing: URL) -> DupePair {
        func info(_ u: URL) -> (Int, Int) {
            (CGPDFDocument(u as CFURL)?.numberOfPages ?? 0, (try? FileManager.default.attributesOfItem(atPath: u.path)[.size] as? Int) ?? 0)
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

    /// 파일의 SHA-256. 파일 끝에서 read가 nil을 주는 것은 정상이라 읽기 실패로 보지 않습니다.
    static func hashResult(_ url: URL) -> (hash: String?, error: String?) {
        do {
            let h = try FileHandle(forReadingFrom: url)
            defer { try? h.close() }
            var sha = SHA256()
            while let chunk = try h.read(upToCount: 1 << 20), !chunk.isEmpty { sha.update(data: chunk) }
            return (sha.finalize().map { String(format: "%02x", $0) }.joined(), nil)
        } catch {
            return (nil, describe(error))
        }
    }

    static func hash(_ url: URL) -> String? { hashResult(url).hash }

    /// 오류를 진단에 쓸 수 있게: 종류와 번호, 설명, 밑에 깔린 오류까지
    static func describe(_ error: Error) -> String {
        let e = error as NSError
        var t = "\(e.domain) \(e.code): \(e.localizedDescription)"
        if let u = e.userInfo[NSUnderlyingErrorKey] as? NSError { t += " [\(u.domain) \(u.code): \(u.localizedDescription)]" }
        return t
    }

    /// CP437(옛 DOS 문자표). Swift의 String.Encoding에는 없어서 Core Foundation의 번호로 만듭니다
    static let cp437 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.dosLatinUS.rawValue)))

    /// 파일 앱이 한글 이름을 잘못 읽어 깨뜨린 경우(예: "ßäëßà┤…", CP437로 읽은 UTF-8)를 되돌리고, 한글을 NFC로 합칩니다
    static func fixName(_ s: String) -> String {
        var t = s
        if s.unicodeScalars.contains(where: { $0.value > 127 }), let d = s.data(using: ImportModel.cp437),
           let u = String(data: d, encoding: .utf8), u != s, u.unicodeScalars.contains(where: { $0.value > 127 }) { t = u }
        if let d = decodeDashHex(t) { t = d }
        return clamp(t.precomposedStringWithCanonicalMapping)
    }

    /// "-EC-84-B8-EB-AC-B4…"처럼 한글의 UTF-8 바이트를 16진수와 "-"로 적은 이름을 한글로 되돌립니다 (빈 칸은 공백)
    static func decodeDashHex(_ s: String) -> String? {
        guard s.hasPrefix("-") else { return nil }
        let ext = (s as NSString).pathExtension
        let base = ext.isEmpty ? s : String(s.dropLast(ext.count + 1))
        var bytes: [UInt8] = []
        var hexCount = 0
        for t in base.split(separator: "-", omittingEmptySubsequences: false).dropFirst() {
            if t.isEmpty { bytes.append(0x20); continue }
            let chars = Array(t)
            guard chars.count >= 2, let b = UInt8(String(chars[0...1]), radix: 16) else { return nil }
            bytes.append(b)
            hexCount += 1
            if chars.count > 2 { bytes.append(contentsOf: Array(String(chars[2...]).utf8)) }
        }
        guard hexCount >= 3, let out = String(bytes: bytes, encoding: .utf8) else { return nil }
        return ext.isEmpty ? out : out + "." + ext
    }

    /// 파일 이름 한 조각을 200바이트 안으로 (파일 시스템 한도는 255바이트). 확장자는 남깁니다
    static func clamp(_ s: String) -> String {
        guard s.utf8.count > 200 else { return s }
        let ext = (s as NSString).pathExtension
        let keep = ext.isEmpty || ext.utf8.count > 12 ? "" : "." + ext
        var base = keep.isEmpty ? s : String(s.dropLast(keep.count))
        while base.utf8.count > 200 - keep.utf8.count, !base.isEmpty { base.removeLast() }
        return base + keep
    }

    static func fixPath(_ rel: String) -> String {
        rel.split(separator: "/", omittingEmptySubsequences: false).map { fixName(String($0)) }.joined(separator: "/")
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
    @State private var copiedNote = false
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
                    if !model.running, let c = UserDefaults.standard.string(forKey: "importCrumb") {
                        // the app was closed in the middle of an import: where it was (kept on disk before each step)
                        VStack(alignment: .leading, spacing: 6) {
                            Label("지난 가져오기가 끝나지 않고 멈췄습니다 (앱이 죽었을 수 있음)", systemImage: "exclamationmark.triangle.fill").font(.subheadline.bold()).foregroundStyle(.orange)
                            Text("마지막 위치: \(c)").font(.footnote).textSelection(.enabled)
                            Button("이 기록 지우기") { ImportModel.crumb(nil); copiedNote.toggle() }.font(.footnote)
                        }
                        .padding(12).background(RoundedRectangle(cornerRadius: 10).fill(Color.orange.opacity(0.15)))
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
                            if model.running && !model.currentDoc.isEmpty {
                                // 멈춘 것인지 오래 걸리는 것인지: 지금 문서와 단계, 몇 초째인지
                                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                                    let sec = Int(ctx.date.timeIntervalSince(model.currentSince ?? ctx.date))
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("지금 처리 중: \(model.currentDoc)").font(.caption).lineLimit(2)
                                        Text((model.currentStep.isEmpty ? "준비 중" : model.currentStep) + " · \(sec)초째" + (sec > 120 ? " (오래 걸리는 문서입니다)" : ""))
                                            .font(.caption.bold()).foregroundStyle(sec > 120 ? Color.orange : Color.secondary)
                                    }
                                }
                                HStack {
                                    Button("이 문서 건너뛰기") { model.skipCurrent() }.buttonStyle(.bordered)
                                    Button("중단", role: .destructive) { model.cancel() }.buttonStyle(.bordered)
                                }
                                .font(.caption)
                            }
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
                    if model.running || model.finished || !model.log.isEmpty || UserDefaults.standard.string(forKey: "importCrumb") != nil { diagnosticsButtons }

                    Toggle(isOn: $model.overwrite) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("이미 가져온 문서도 다시 변환해서 덮어쓰기").font(.subheadline)
                            Text("필기 읽는 방법이 좋아진 뒤 이전에 가져온 문서를 새로 만들 때 켭니다. 켜면 오래 걸립니다.").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .disabled(model.running)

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

    /// 진단 정보를 복사하거나 공유 (문제가 생겼을 때 그대로 보내면 됩니다)
    private var diagnosticsButtons: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button {
                    UIPasteboard.general.string = model.diagnosticText(library: library)
                    copiedNote = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copiedNote = false }
                } label: { Label(copiedNote ? "복사했습니다" : "진단 정보 복사", systemImage: copiedNote ? "checkmark" : "doc.on.doc") }
                    .buttonStyle(.bordered)
                ShareLink(item: model.diagnosticText(library: library)) { Label("공유", systemImage: "square.and.arrow.up") }
                    .buttonStyle(.bordered)
            }
            Text("기록 \(model.log.count)줄 · 문제가 생기면 \"진단 정보 복사\"를 눌러 붙여 넣어 보내 주세요.").font(.caption).foregroundStyle(.secondary)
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
