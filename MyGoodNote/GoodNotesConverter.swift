import Foundation
import PDFKit

/// GoodNotes 4 문서(.goodnotes 패키지)를 PDF 하나로 바꿉니다.
/// 패키지 안: pages.record(쪽 순서) · templates.record(쪽마다 원본 PDF의 몇 번째 쪽을 배경으로 쓰는지) ·
/// files.record(원본 PDF 파일 이름) · *.gn_pdf(원본 PDF).
/// 쪽 구성과 배경 PDF를 그대로 옮깁니다. 필기(획)를 담은 파일이 있으면 읽지 못한다고 알립니다.
enum GoodNotesConverter {
    struct Result {
        var pdf: URL?
        var pages = 0
        var blanks = 0
        var notes: [String] = []
    }

    private static let known: Set<String> = ["metadata.record", "preview.png", "templates.record", "files.record", "pages.record"]

    /// 패키지의 폴더(pages.record가 있는 곳): 바로 그 안이거나 한두 단계 아래
    static func packageRoot(in dir: URL) -> URL? {
        let fm = FileManager.default
        func has(_ u: URL) -> Bool { fm.fileExists(atPath: u.appendingPathComponent("pages.record").path) }
        if has(dir) { return dir }
        for a in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] {
            if has(a) { return a }
            for b in (try? fm.contentsOfDirectory(at: a, includingPropertiesForKeys: nil)) ?? [] where has(b) { return b }
        }
        return nil
    }

    /// NSKeyedArchiver가 쓰는 UID 값 (Foundation이 값을 직접 내주지 않아 설명 문자열에서 읽음)
    private static func uid(_ v: Any) -> Int? {
        let s = String(describing: v)
        guard let r = s.range(of: #"value = (\d+)"#, options: .regularExpression) else { return nil }
        return Int(s[r].dropFirst("value = ".count))
    }

    private static func objects(_ dir: URL, _ name: String) -> [Any]? {
        guard let d = try? Data(contentsOf: dir.appendingPathComponent(name)),
              let p = try? PropertyListSerialization.propertyList(from: d, options: [], format: nil) as? [String: Any],
              let o = p["$objects"] as? [Any] else { return nil }
        return o
    }

    private static func int(_ v: Any?) -> Int? { (v as? NSNumber).map { $0.intValue } }

    static func convert(package dir: URL, to out: URL) -> Result {
        var r = Result()
        let fm = FileManager.default
        guard let pageObjs = objects(dir, "pages.record"), let tplObjs = objects(dir, "templates.record") else {
            r.notes.append("GoodNotes 4 형식(pages.record)이 아니라 변환하지 못했습니다. GoodNotes 5 형식일 수 있습니다.")
            return r
        }
        let fileObjs = objects(dir, "files.record") ?? []

        // 원본 PDF들
        let names = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
        var byName: [String: PDFDocument] = [:]
        for n in names where n.hasSuffix(".gn_pdf") || n.lowercased().hasSuffix(".pdf") {
            if let d = PDFDocument(url: dir.appendingPathComponent(n)) { byName[n] = d }
        }
        // file_id → PDF
        var byID: [Int: PDFDocument] = [:]
        for o in fileObjs {
            guard let d = o as? [String: Any], let id = int(d["file_id"]), let u = d["filename"], let i = uid(u),
                  i < fileObjs.count, let n = fileObjs[i] as? String, let doc = byName[n] else { continue }
            byID[id] = doc
        }
        func source(_ id: Int?) -> PDFDocument? {
            if let id, let d = byID[id] { return d }
            return byName.count == 1 ? byName.values.first : nil
        }

        // template_id → (file, page)
        var tpl: [Int: (file: Int?, page: Int?)] = [:]
        for o in tplObjs {
            guard let d = o as? [String: Any], let id = int(d["template_id"]) else { continue }
            tpl[id] = (int(d["pdf_file_id"]), int(d["pdf_page_number"]))
        }
        // 쪽 순서: pages.record의 배열 순서
        var order: [Int] = []
        for o in pageObjs {
            guard let d = o as? [String: Any], d["page_id"] != nil, let t = int(d["template_id"]) else { continue }
            order.append(t)
        }
        guard !order.isEmpty else { r.notes.append("쪽 정보가 비어 있습니다."); return r }

        let doc = PDFDocument()
        var lastBox = CGRect(x: 0, y: 0, width: 595, height: 842)
        for t in order {
            if let e = tpl[t], let pn = e.page, pn >= 1, let src = source(e.file), let page = src.page(at: pn - 1), let copy = page.copy() as? PDFPage {
                lastBox = page.bounds(for: .mediaBox)
                doc.insert(copy, at: doc.pageCount)
            } else {
                let blank = PDFPage()
                blank.setBounds(lastBox, for: .mediaBox)
                doc.insert(blank, at: doc.pageCount)
                r.blanks += 1
            }
        }
        guard doc.write(to: out) else { r.notes.append("PDF를 저장하지 못했습니다."); return r }
        r.pdf = out
        r.pages = doc.pageCount
        r.notes.append("\(r.pages)쪽 PDF로 변환" + (r.blanks > 0 ? " (빈 쪽 \(r.blanks)개 포함)" : ""))
        let extra = names.filter { !known.contains($0) && !$0.hasSuffix(".gn_pdf") && !$0.lowercased().hasSuffix(".pdf") }
        if !extra.isEmpty {
            r.notes.append("읽지 못한 파일 \(extra.count)개 (필기일 수 있음): " + extra.prefix(4).joined(separator: ", "))
        } else {
            r.notes.append("이 문서에는 필기(획)를 담은 파일이 들어 있지 않았습니다.")
        }
        return r
    }
}
