import CryptoKit
import Foundation
import SwiftUI

/// GoodNotes 4·5 에서 PDF로 내보낸 폴더를 라이브러리로 가져옵니다.
/// 폴더 구조는 그대로 두고, 내용이 완전히 같은 파일(SHA-256)은 한 벌만 남깁니다.
/// 원본 폴더의 파일은 지우지 않습니다. 중복은 "복사하지 않는 것"으로만 처리합니다.
final class ImportModel: ObservableObject {
    @Published var running = false
    @Published var finished = false
    @Published var status = ""
    @Published var found = 0
    @Published var copied = 0
    @Published var duplicates = 0
    @Published var failed = 0
    /// 이름은 같지만 내용이 다른 파일: 사람이 확인해야 합니다
    @Published var sameName: [String] = []

    static let folderName = "GoodNotes 가져옴"

    func run(source: URL, library: Library) {
        guard !running else { return }
        running = true; finished = false
        found = 0; copied = 0; duplicates = 0; failed = 0; sameName = []
        status = "파일을 찾는 중…"
        let target = Library.folder.appendingPathComponent(ImportModel.folderName)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let scoped = source.startAccessingSecurityScopedResource()
            defer { if scoped { source.stopAccessingSecurityScopedResource() } }
            let files = ImportModel.scan(source)
            DispatchQueue.main.async { self.found = files.count }

            // 이미 라이브러리에 있는 PDF의 해시 (같은 파일을 두 번 가져오지 않도록)
            var byHash: [String: URL] = [:]
            var hashOfName: [String: String] = [:]
            for n in library.allNotes() {
                if let h = ImportModel.hash(n.url) {
                    if byHash[h] == nil { byHash[h] = n.url }
                    hashOfName[n.title.lowercased()] = hashOfName[n.title.lowercased()] ?? h
                }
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
                let base = f.url.deletingPathExtension().lastPathComponent.lowercased()
                if let other = hashOfName[base], other != h { DispatchQueue.main.async { self.sameName.append(f.rel) } }
                hashOfName[base] = hashOfName[base] ?? h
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

    /// 폴더 안의 모든 PDF (하위 폴더 포함). iCloud에서 받지 않은 파일(.이름.pdf.icloud)도 실제 이름으로 셉니다.
    static func scan(_ root: URL) -> [(url: URL, rel: String)] {
        var out: [(URL, String)] = []
        var seen = Set<String>()
        let base = root.standardizedFileURL.path
        guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey], options: []) else { return [] }
        for case let u as URL in e {
            var real = u
            let name = u.lastPathComponent
            if name.hasPrefix("."), name.hasSuffix(".icloud") {
                real = u.deletingLastPathComponent().appendingPathComponent(String(name.dropFirst().dropLast(".icloud".count)))
            }
            guard real.pathExtension.lowercased() == "pdf" else { continue }
            let p = real.standardizedFileURL.path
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
    @State private var picking = false
    let firstRun: Bool

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 18) {
                if firstRun {
                    Text("MyGoodNotes에 오신 것을 환영합니다").font(.title2.bold())
                }
                HStack(spacing: 10) {
                    Image(systemName: library.iCloudReady ? "icloud.fill" : "icloud.slash").foregroundStyle(library.iCloudReady ? accent : .orange)
                    Text(library.iCloudReady ? "iCloud의 'MyGoodNotes > 자료' 폴더를 만들었습니다. 노트는 그 안에 저장되어 다른 기기와 동기화됩니다."
                                             : "iCloud를 쓸 수 없어 이 기기에만 저장합니다. 설정 앱에서 iCloud Drive를 켜면 다음 실행부터 자료 폴더가 만들어집니다.")
                        .font(.subheadline)
                }
                Divider()
                Text("GoodNotes 4·5 가져오기").font(.headline)
                Text("GoodNotes에서 문서를 PDF로 내보내 파일 앱이나 iCloud Drive의 폴더에 모아 둔 뒤, 그 폴더를 고르세요. 하위 폴더 구조는 그대로 가져오고, 내용이 완전히 같은 파일은 한 벌만 남깁니다. 원본 폴더의 파일은 지우지 않습니다. (.goodnotes 파일은 필기를 읽을 수 없어 가져오지 못합니다.)")
                    .font(.subheadline).foregroundStyle(.secondary)
                if model.running || model.finished {
                    VStack(alignment: .leading, spacing: 6) {
                        if model.running { ProgressView(value: Double(model.copied + model.duplicates + model.failed), total: Double(max(1, model.found))) }
                        Text(model.status).font(.footnote).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                        Text("찾은 PDF \(model.found)개 · 가져옴 \(model.copied)개 · 중복이라 건너뜀 \(model.duplicates)개 · 실패 \(model.failed)개").font(.subheadline)
                    }
                }
                if !model.sameName.isEmpty {
                    Text("이름은 같지만 내용이 다른 파일 \(model.sameName.count)개 (둘 다 남겼습니다. 직접 확인해 필요 없는 쪽을 지우세요)").font(.subheadline.bold())
                    List(model.sameName, id: \.self) { Text($0).font(.footnote) }.frame(minHeight: 120)
                }
                Spacer()
                Button { picking = true } label: {
                    Label(model.finished ? "다른 폴더 가져오기" : "PDF 폴더 선택", systemImage: "folder.badge.plus").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large).disabled(model.running)
            }
            .padding(24)
            .navigationTitle(firstRun ? "처음 설정" : "GoodNotes 가져오기")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(model.finished ? "완료" : (firstRun ? "건너뛰기" : "닫기")) { dismiss() }.disabled(model.running)
                }
            }
            .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
                if case .success(let url) = result { model.run(source: url, library: library) }
            }
        }
        .interactiveDismissDisabled(model.running)
    }
}
