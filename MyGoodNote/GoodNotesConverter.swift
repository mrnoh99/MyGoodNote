import Compression
import Foundation
import PDFKit
import UIKit

/// GoodNotes 4 문서(.goodnotes 패키지)를 PDF 하나로 바꿉니다. 필기는 PDF의 Ink 주석으로 옮겨, 이 앱에서 지우고 옮길 수 있습니다.
///
/// 패키지 안 (샘플 문서 4개에서 확인한 구조):
/// - pages.record: 쪽 순서 (각 쪽의 page_id, template_id)
/// - templates.record: 쪽마다 배경이 원본 PDF의 몇 번째 쪽인지 (pdf_file_id, pdf_page_number)
/// - files.record: 원본 PDF 파일 이름 (.gn_pdf 또는 .pdf)
/// - <page_id>.annotation: 그 쪽의 필기. zlib으로 압축된 NSKeyedArchiver 파일, 획마다 가변 굵기 선(GNVariableWidthLine2) ·
///   긴 점(GNLongDot) · 점(GNDot). 좌표는 쪽 위에서 아래로 늘어나고, 쪽 너비가 768인 좌표계 (배경 PDF 위에 겹쳐 맞는 것을 확인함)
/// - *.index: 글자 인식(검색) 색인, preview.png: 표지 미리보기 — 쓰지 않음
enum GoodNotesConverter {
    struct Result {
        var pdf: URL?
        var pages = 0
        var blanks = 0
        var strokes = 0
        var texts = 0
        var images = 0
        var notes: [String] = []
        /// 읽지 못한 필기 요소의 구조(진단용): 요소 종류마다 처음 몇 개만
        var dumps: [String] = []
    }

    /// 사용자가 "이 문서 건너뛰기"를 눌렀는지, 지금 어느 단계인지 알리는 함수 (가져오기 화면이 연결합니다)
    static var shouldStop: () -> Bool = { false }
    static var stepHandler: (String) -> Void = { _ in }

    /// 진단용 구조 기록을 요소 종류마다 몇 개까지 남길지 (가져오기 한 번에 대해)
    static var dumpBudget: [String: Int] = [:]
    static func resetDumps() { dumpBudget = [:] }

    /// 읽지 못하는 파일이 있어도 알려 줄 필요 없는 것들
    private static func isKnown(_ name: String) -> Bool {
        let n = name.lowercased()
        return ["metadata.record", "preview.png", "templates.record", "files.record", "pages.record"].contains(n)
            || n.hasSuffix(".gn_pdf") || n.hasSuffix(".gn_png") || n.hasSuffix(".pdf") || n.hasSuffix(".annotation") || n.hasSuffix(".index")
    }

    /// GoodNotes 4가 필기 좌표로 쓰는 쪽 너비
    /// 필기 좌표계는 PDF 쪽 크기의 11/6배 (템플릿 419→768, 454→832, 569→1043, A4 595→1091). 그래서 쪽 너비와 상관없이 배율은 6/11
    static let canvasScale: CGFloat = 11.0 / 6.0

    /// GoodNotes 5 이상 패키지의 폴더(index.events.pb가 있는 곳): 바로 그 안이거나 한두 단계 아래
    static func gn5Root(in dir: URL) -> URL? {
        let fm = FileManager.default
        func has(_ u: URL) -> Bool { fm.fileExists(atPath: u.appendingPathComponent("index.events.pb").path) }
        if has(dir) { return dir }
        for a in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] {
            if has(a) { return a }
            for b in (try? fm.contentsOfDirectory(at: a, includingPropertiesForKeys: nil)) ?? [] where has(b) { return b }
        }
        return nil
    }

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

    private static func archive(_ dir: URL, _ name: String) -> KeyedArchive? {
        guard let d = try? Data(contentsOf: dir.appendingPathComponent(name)) else { return nil }
        return KeyedArchive(d)
    }

    static func convert(package dir: URL, to out: URL) -> Result {
        var r = Result()
        let fm = FileManager.default
        guard let pages = archive(dir, "pages.record"), let templates = archive(dir, "templates.record") else {
            r.notes.append("GoodNotes 4 형식(pages.record)이 아니라 변환하지 못했습니다. GoodNotes 5 형식일 수 있습니다.")
            return r
        }
        let files = archive(dir, "files.record")
        stepHandler("원본 PDF 여는 중")

        // 원본 PDF들
        let names = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
        var byName: [String: PDFDocument] = [:]
        var urlOfDoc: [ObjectIdentifier: URL] = [:]
        for n in names where n.hasSuffix(".gn_pdf") || n.lowercased().hasSuffix(".pdf") {
            let u = dir.appendingPathComponent(n)
            if let d = PDFDocument(url: u) { byName[n] = d; urlOfDoc[ObjectIdentifier(d)] = u }
        }
        // file_id → PDF
        var byID: [Int: PDFDocument] = [:]
        if let files {
            for f in files.items(files.root) {
                guard let id = KeyedArchive.int(files.field(f, "file_id")),
                      let n = KeyedArchive.string(files.field(f, "filename")), let doc = byName[n] else { continue }
                byID[id] = doc
            }
        }
        func source(_ id: Int?) -> PDFDocument? {
            if let id, let d = byID[id] { return d }
            return byName.count == 1 ? byName.values.first : nil
        }

        // template_id → (file, page)
        var tpl: [Int: (file: Int?, page: Int?)] = [:]
        for t in templates.items(templates.root) {
            guard let id = KeyedArchive.int(templates.field(t, "template_id")) else { continue }
            tpl[id] = (KeyedArchive.int(templates.field(t, "pdf_file_id")), KeyedArchive.int(templates.field(t, "pdf_page_number")))
        }
        // 쪽 순서: pages.record 배열 순서
        var order: [(id: Int, template: Int)] = []
        for p in pages.items(pages.root) {
            guard let pid = KeyedArchive.int(pages.field(p, "page_id")), let tid = KeyedArchive.int(pages.field(p, "template_id")) else { continue }
            order.append((pid, tid))
        }
        guard !order.isEmpty else { r.notes.append("쪽 정보가 비어 있습니다."); return r }

        var unsupported: [String: Int] = [:]
        var inkFailed = 0
        var firstInkIdx: Int?   // 저장 뒤 확인할 쪽: 필기가 처음 있는 쪽

        // 끝맺음: 한 줄 요약과 읽지 못한 것들을 알림
        func finish(pages: Int, how: String) -> Result {
            r.pdf = out
            r.pages = pages
            r.notes.append("\(pages)쪽 PDF로 변환" + how + ", 필기 \(r.strokes)획" + (r.texts > 0 ? ", 글상자 \(r.texts)개" : "") + (r.images > 0 ? ", 이미지 \(r.images)개" : ""))
            if inkFailed > 0 { r.notes.append("필기를 읽지 못한 쪽 \(inkFailed)개") }
            if !unsupported.isEmpty {
                r.notes.append("옮기지 못한 필기 요소: " + unsupported.sorted { $0.value > $1.value }.map { "\($0.key) \($0.value)개" }.joined(separator: ", "))
            }
            let extra = names.filter { !isKnown($0) }
            if !extra.isEmpty { r.notes.append("읽지 못한 파일 \(extra.count)개: " + extra.prefix(4).joined(separator: ", ")) }
            return r
        }

        // 쪽 구성이 원본 PDF 하나와 같은지(쪽 순서와 개수가 그대로): 그러면 쪽을 복사해 새로 쓰지 않고 원본을 그대로 씁니다.
        // (쪽 하나씩 복사해 다시 쓰면 큰 책은 저장이 끝나지 않을 만큼 오래 걸립니다)
        var same: PDFDocument?
        if let first = order.first, let e0 = tpl[first.template], let s0 = source(e0.file), s0.pageCount == order.count {
            var ok = true
            for (i, entry) in order.enumerated() {
                guard let e = tpl[entry.template], e.page == i + 1, let src = source(e.file), src === s0 else { ok = false; break }
            }
            if ok { same = s0 }
        }

        let doc: PDFDocument
        if let src = same {
            stepHandler("필기 읽는 중")
            var perPage: [(index: Int, ink: Ink)] = []
            for (idx, entry) in order.enumerated() {
                if shouldStop() { r.notes.append("사용자가 이 문서를 건너뛰었습니다 (\(idx)/\(order.count)쪽까지 진행)"); return r }
                let inkFile = dir.appendingPathComponent("\(entry.id).annotation")
                guard fm.fileExists(atPath: inkFile.path) else { continue }
                if let ink = readInk(inkFile, dir: dir, unsupported: &unsupported, dumps: &r.dumps) { perPage.append((idx, ink)) } else { inkFailed += 1 }
            }
            if perPage.reduce(0, { $0 + $1.ink.strokes.count + $1.ink.texts.count + $1.ink.images.count }) == 0, let url = urlOfDoc[ObjectIdentifier(src)] {
                // 필기가 없음: 원본 파일을 그대로 복사 (즉시 끝남, 내용도 그대로)
                stepHandler("원본 PDF 복사 중 (\(src.pageCount)쪽)")
                try? fm.removeItem(at: out)
                do { try fm.copyItem(at: url, to: out) } catch {
                    r.notes.append("원본 PDF를 복사하지 못했습니다: \(error.localizedDescription)")
                    return r
                }
                return finish(pages: src.pageCount, how: " (원본 그대로)")
            }
            // 필기가 있음: 원본 쪽에 바로 필기를 얹어 저장 (쪽을 복사하지 않음)
            for (idx, ink) in perPage {
                guard var p = src.page(at: idx) else { continue }
                if !ink.images.isEmpty {
                    let (np, placed) = withImages(p, ink.images)
                    if ink.images.count > placed { unsupported["이미지 읽기 실패", default: 0] += ink.images.count - placed }
                    if let np { src.removePage(at: idx); src.insert(np, at: idx); p = np; r.images += placed }
                }
                if p.rotation != 0, !ink.strokes.isEmpty || !ink.texts.isEmpty, let np = independentCopy(of: p) { src.removePage(at: idx); src.insert(np, at: idx); p = np } // 돌린 쪽은 돌린 모양 그대로 다시 그려 필기 좌표를 맞춤
                if firstInkIdx == nil, ink.strokes.contains(where: { $0.points.count >= 2 }) { firstInkIdx = idx }
                r.strokes += addInk(ink.strokes, to: p); r.texts += addTexts(ink.texts, to: p)
            }
            doc = src
        } else {
            doc = PDFDocument()
            var lastBox = CGRect(x: 0, y: 0, width: 595, height: 842)
            // 같은 원본 쪽을 여러 쪽이 배경으로 쓰면(빈 노트북 등) copy()한 쪽들이 주석을 함께 가져서, 모든 쪽에 모든 쪽의 필기가 겹쳐 보임: 그런 쪽은 따로 다시 그려 독립된 쪽으로 만듦
            var usage: [String: Int] = [:]
            for entry in order {
                if let e = tpl[entry.template], let pn = e.page, pn >= 1, let src = source(e.file) { usage["\(ObjectIdentifier(src).hashValue)-\(pn)", default: 0] += 1 }
            }
            for (idx, entry) in order.enumerated() {
                let pid = entry.id, tid = entry.template
                if shouldStop() { r.notes.append("사용자가 이 문서를 건너뛰었습니다 (\(idx)/\(order.count)쪽까지 진행)"); return r }
                if idx % 20 == 0 { stepHandler("쪽 \(idx + 1) / \(order.count)") }
                let page: PDFPage
                if let e = tpl[tid], let pn = e.page, pn >= 1, let src = source(e.file), let sp = src.page(at: pn - 1), let copy = sp.copy() as? PDFPage {
                    lastBox = sp.bounds(for: .mediaBox)
                    page = (usage["\(ObjectIdentifier(src).hashValue)-\(pn)"] ?? 0) > 1 ? (independentCopy(of: sp) ?? copy) : copy
                } else {
                    let blank = PDFPage()
                    blank.setBounds(lastBox, for: .mediaBox)
                    page = blank
                    r.blanks += 1
                }
                var target = page
                let inkFile = dir.appendingPathComponent("\(pid).annotation")
                var ink: Ink?
                if fm.fileExists(atPath: inkFile.path) {
                    ink = readInk(inkFile, dir: dir, unsupported: &unsupported, dumps: &r.dumps)
                    if ink == nil { inkFailed += 1 }
                }
                if let im = ink?.images, !im.isEmpty {
                    let (np, placed) = withImages(page, im)
                    if im.count > placed { unsupported["이미지 읽기 실패", default: 0] += im.count - placed }
                    if let np { target = np; r.images += placed }
                }
                if target.rotation != 0, let k = ink, !k.strokes.isEmpty || !k.texts.isEmpty, let np = independentCopy(of: target) { target = np }
                doc.insert(target, at: doc.pageCount)
                if let ink {
                    if firstInkIdx == nil, ink.strokes.contains(where: { $0.points.count >= 2 }) { firstInkIdx = idx }
                    r.strokes += addInk(ink.strokes, to: target)
                    r.texts += addTexts(ink.texts, to: target)
                }
            }
        }
        stepHandler("PDF 저장 중 (\(doc.pageCount)쪽, 필기 \(r.strokes)획, 글상자 \(r.texts)개)")
        guard let wrote = interruptibleWrite(doc, to: out) else {
            r.notes.append("사용자가 저장 단계에서 이 문서를 건너뛰었습니다 (\(doc.pageCount)쪽)")
            return r
        }
        guard wrote else { r.notes.append("PDF를 저장하지 못했습니다."); return r }
        if let i = firstInkIdx { r.dumps.append(inkProbe(out, page: i)) }
        return finish(pages: doc.pageCount, how: r.blanks > 0 ? " (빈 쪽 \(r.blanks)개 포함)" : "")
    }

    /// 저장한 PDF를 다시 열어 그 쪽의 필기 주석을 확인한 내용 (진단용)
    static func inkProbe(_ url: URL, page: Int) -> String {
        guard let d = PDFDocument(url: url), let p = d.page(at: page) else { return "검증: 저장한 PDF를 다시 열지 못했습니다" }
        let inks = p.annotations.filter { $0.type == "Ink" }
        guard let a = inks.first else { return "검증: \(page + 1)쪽에 필기 주석이 없습니다 (주석 \(p.annotations.count)개)" }
        var first = ""
        if let raw = a.value(forAnnotationKey: .inklist) as? [[NSNumber]], let l = raw.first, l.count >= 4 { first = " 첫 점 (\(l[0]), \(l[1])) (\(l[2]), \(l[3]))" }
        let c = a.color.cgColor.components ?? []
        let b = p.bounds(for: .cropBox)
        return "검증: \(page + 1)쪽 필기 주석 \(inks.count)개, 쪽 \(Int(b.width))x\(Int(b.height)) 회전 \(p.rotation), 첫 주석 영역 \(Int(a.bounds.minX)),\(Int(a.bounds.minY)) \(Int(a.bounds.width))x\(Int(a.bounds.height)) 굵기 \(String(format: "%.2f", a.border?.lineWidth ?? -1)) 색 \(c.map { String(format: "%.2f", Double($0)) }.joined(separator: ","))" + first
    }

    private final class WriteResult { var ok = false }

    /// PDFKit의 저장은 큰 문서에서 오래 걸리고 중간에 끊을 수 없어, 다른 줄기에서 하고 "건너뛰기"를 0.5초마다 확인합니다.
    /// 건너뛰면 nil (저장하던 줄기는 알아서 끝나도록 둡니다)
    static func interruptibleWrite(_ doc: PDFDocument, to url: URL) -> Bool? {
        let sem = DispatchSemaphore(value: 0)
        let box = WriteResult()
        DispatchQueue.global(qos: .userInitiated).async {
            box.ok = doc.write(to: url)
            sem.signal()
        }
        while sem.wait(timeout: .now() + 0.5) == .timedOut {
            if shouldStop() { return nil }
        }
        return box.ok
    }

    // MARK: 필기 읽기

    struct Stroke {
        var points: [CGPoint]   // GoodNotes 좌표 (너비 768, 위에서 아래로)
        var width: CGFloat
        var color: UIColor
        /// 굵기가 이미 PDF 단위(포인트)임: GoodNotes 5 이상의 펜 획은 굵기 값이 그대로 PDF의 선 굵기 (내보낸 PDF와 맞춰 확인함)
        var pdfUnits = false
    }

    /// 한 쪽의 필기: 획들과 글상자들
    struct Ink {
        var strokes: [Stroke] = []
        var texts: [TextBox] = []
        var images: [PageImage] = []
    }

    /// 쪽에 놓인 그림: 파일, 필기 좌표계의 자리(왼쪽 위가 원점, 아래로 늘어남), 가운데를 중심으로 한 회전(라디안)
    struct PageImage {
        var url: URL
        var rect: CGRect
        var rotation: CGFloat = 0
    }

    /// GNText2: 글상자 (위치는 필기와 같은 좌표계의 왼쪽 위)
    struct TextBox {
        var text: String
        var origin: CGPoint
        var width: CGFloat
        var fontName: String
        var fontSize: CGFloat
        var padding: CGFloat
        var color: UIColor
        var alignment: String
    }

    private static func readInk(_ file: URL, dir: URL, unsupported: inout [String: Int], dumps: inout [String]) -> Ink? {
        guard let packed = try? Data(contentsOf: file), let raw = inflate(packed), let arc = KeyedArchive(raw) else { return nil }
        var out = Ink()
        // 읽지 못한 요소: 세어 두고, 이 종류를 처음 만났으면(가져오기 전체에서 3번까지) 구조를 기록해 둡니다: 다음에 읽을 수 있도록
        func fail(_ cls: String, _ item: BValue) {
            unsupported[cls, default: 0] += 1
            if dumpBudget[cls, default: 0] < 3 {
                dumpBudget[cls, default: 0] += 1
                dumps.append("구조 " + describe(arc, item, depth: 0))
            }
        }
        for item in arc.items(arc.field(arc.root, "objects")) {
            let cls = arc.className(item) ?? "알 수 없음"
            let color = color(arc, arc.field(item, "cicolor"))
            switch cls {
            case "GNVariableWidthLine2":
                if case .data(let blob)? = arc.field(item, "d"), let s = centerline(blob) {
                    out.strokes.append(Stroke(points: s.points, width: s.width, color: color))
                } else { fail(cls, item) }
            case "GNQuadraticLine2":
                // p: 점 목록(x, y 실수 쌍), t: 굵기. 점들은 둥글게 이어서 그립니다
                if case .data(let blob)? = arc.field(item, "p"), let pts = quadraticPoints(blob), let t = KeyedArchive.real(arc.field(item, "t")) {
                    out.strokes.append(Stroke(points: quadPath(pts), width: CGFloat(t), color: color))
                } else { fail(cls, item) }
            case "GNLongDot":
                if let a = point(arc.field(item, "c1")), let b = point(arc.field(item, "c2")),
                   let r1 = KeyedArchive.real(arc.field(item, "r1")), let r2 = KeyedArchive.real(arc.field(item, "r2")) {
                    let b2 = (a == b) ? CGPoint(x: b.x + 0.1, y: b.y) : b
                    out.strokes.append(Stroke(points: [a, b2], width: CGFloat(r1 + r2), color: color))
                } else { fail(cls, item) }
            case "GNDot":
                if let c = point(arc.field(item, "center")), let r = KeyedArchive.real(arc.field(item, "radius")) {
                    out.strokes.append(Stroke(points: [c, CGPoint(x: c.x + 0.1, y: c.y)], width: CGFloat(r * 2), color: color))
                } else { fail(cls, item) }
            case "GNImage":
                // 가운데 위치, 그림 크기(downSizedImageSize)에 배율을 곱한 크기, 회전
                if let name = KeyedArchive.string(arc.field(item, "downSizedImageFileName")), let c = point(arc.field(item, "center")),
                   let sz = point(arc.field(item, "downSizedImageSize")), let sc = KeyedArchive.real(arc.field(item, "scale")), sc > 0 {
                    let w = sz.x * CGFloat(sc), h = sz.y * CGFloat(sc)
                    let rot = KeyedArchive.real(arc.field(item, "rotation")) ?? 0
                    out.images.append(PageImage(url: dir.appendingPathComponent(name), rect: CGRect(x: c.x - w / 2, y: c.y - h / 2, width: w, height: h), rotation: CGFloat(rot)))
                } else { fail(cls, item) }
            case "GNText2":
                if let text = KeyedArchive.string(arc.field(item, "text")), let o = point(arc.field(item, "origin")),
                   let w = KeyedArchive.real(arc.field(item, "width")), let size = KeyedArchive.real(arc.field(item, "fontSize")) {
                    out.texts.append(TextBox(text: text, origin: o, width: CGFloat(w), fontName: KeyedArchive.string(arc.field(item, "fontName")) ?? "",
                                             fontSize: CGFloat(size), padding: point(arc.field(item, "paddingSize")).map { $0.x } ?? 10,
                                             color: color, alignment: KeyedArchive.string(arc.field(item, "alignment")) ?? "left"))
                } else { fail(cls, item) }
            default:
                fail(cls, item)
            }
        }
        return out
    }

    /// GNQuadraticLine2의 p: "tpl\0" + 길이 + 서식 "A(S(uu))A(v)" + [점 개수, (x, y) float32 쌍들] + [나머지 묶음의 개수]
    private static func quadraticPoints(_ b: Data) -> [CGPoint]? {
        let bytes = [UInt8](b)
        guard bytes.count > 25, bytes[0] == 0x74, bytes[1] == 0x70, bytes[2] == 0x6c, bytes[3] == 0 else { return nil }
        var i = 8
        while i < bytes.count, bytes[i] != 0 { i += 1 }
        guard i + 5 < bytes.count, String(decoding: bytes[8..<i], as: UTF8.self).hasPrefix("A(S(uu))") else { return nil }
        i += 1
        let n = Int(bytes[i]) | Int(bytes[i + 1]) << 8 | Int(bytes[i + 2]) << 16 | Int(bytes[i + 3]) << 24
        i += 4
        guard n >= 1, n < 100_000, i + n * 8 <= bytes.count else { return nil }
        func f32(_ at: Int) -> CGFloat {
            let bits = UInt32(bytes[at]) | UInt32(bytes[at + 1]) << 8 | UInt32(bytes[at + 2]) << 16 | UInt32(bytes[at + 3]) << 24
            return CGFloat(Float(bitPattern: bits))
        }
        var pts: [CGPoint] = []
        pts.reserveCapacity(n)
        for k in 0..<n { pts.append(CGPoint(x: f32(i + k * 8), y: f32(i + k * 8 + 4))) }
        // 한 점뿐이면 점으로 그립니다
        return pts.count == 1 ? [pts[0], CGPoint(x: pts[0].x + 0.1, y: pts[0].y)] : pts
    }

    /// 점들의 가운데를 이어 가며 둥글게(2차 곡선) 그려, 곡선 위의 점들로 바꿉니다 (PDF 필기 주석은 꺾은선만 받음)
    private static func smoothUnused(_ p: [CGPoint]) -> [CGPoint] {
        guard p.count >= 3 else { return p }
        var out: [CGPoint] = [p[0]]
        var start = p[0]
        for i in 1..<(p.count - 1) {
            let c = p[i]
            let end = CGPoint(x: (p[i].x + p[i + 1].x) / 2, y: (p[i].y + p[i + 1].y) / 2)
            for k in 1...4 {
                let t = CGFloat(k) / 4, u = 1 - t
                out.append(CGPoint(x: u * u * start.x + 2 * u * t * c.x + t * t * end.x, y: u * u * start.y + 2 * u * t * c.y + t * t * end.y))
            }
            start = end
        }
        out.append(p[p.count - 1])
        return out
    }

    // MARK: 진단: 읽지 못한 요소의 필드 구성

    private static func describe(_ arc: KeyedArchive, _ item: BValue, depth: Int) -> String {
        guard case .dict(let d) = item else { return "?" }
        var parts: [String] = []
        for k in d.keys.sorted() where k != "$class" { parts.append("\(k)=" + brief(arc, arc.resolve(d[k]), depth)) }
        return (arc.className(item) ?? "?") + "{" + parts.joined(separator: ", ") + "}"
    }

    private static func brief(_ arc: KeyedArchive, _ v: BValue?, _ depth: Int) -> String {
        guard let v else { return "nil" }
        switch v {
        case .string(let s): return "\"" + String(s.prefix(60)) + "\""
        case .int(let i): return "\(i)"
        case .real(let r): return String(format: "%.3f", r)
        case .bool(let b): return "\(b)"
        case .data(let d):
            let b = [UInt8](d)
            var sig = ""
            // 획 데이터는 "tpl\0" + 길이 + 서식 문자열로 시작합니다
            if b.count > 9, b[0] == 0x74, b[1] == 0x70, b[2] == 0x6c, b[3] == 0 {
                var i = 8
                var s = ""
                while i < b.count, b[i] != 0, s.count < 80 { s.append(Character(UnicodeScalar(b[i]))); i += 1 }
                sig = " sig=" + s
            }
            return "data[\(b.count)]" + sig + " head=" + b.prefix(40).map { String(format: "%02x", $0) }.joined()
        case .array(let a): return "array[\(a.count)]"
        case .dict: return depth < 1 ? describe(arc, v, depth: depth + 1) : "{…}"
        default: return "?"
        }
    }

    /// "{449.39, 56.52}" → 점
    private static func point(_ v: BValue?) -> CGPoint? {
        guard case .string(let s)? = v else { return nil }
        let nums = s.trimmingCharacters(in: CharacterSet(charactersIn: "{} ")).split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        return nums.count == 2 ? CGPoint(x: nums[0], y: nums[1]) : nil
    }

    private static func color(_ arc: KeyedArchive, _ v: BValue?) -> UIColor {
        guard let r = KeyedArchive.real(arc.field(v, "red")), let g = KeyedArchive.real(arc.field(v, "green")),
              let b = KeyedArchive.real(arc.field(v, "blue")) else { return .black }
        let a = KeyedArchive.real(arc.field(v, "alpha")) ?? 1
        return UIColor(red: CGFloat(r), green: CGFloat(g), blue: CGFloat(b), alpha: CGFloat(a))
    }

    /// zlib(2바이트 머리 + 압축 + 4바이트 검사값)을 풉니다. Apple의 압축 API는 머리와 검사값이 없는 deflate를 읽습니다.
    private static func inflate(_ d: Data) -> Data? {
        guard d.count > 6, d[d.startIndex] & 0x0F == 8 else { return nil }
        let body = d.subdata(in: (d.startIndex + 2)..<(d.endIndex - 4))
        return try? (body as NSData).decompressed(using: .zlib) as Data
    }

    /// 획의 'd' 값: "tpl\0" + 길이 + 서식 "A(S(uu))A(S(uu))A(v)" + [개수, (x, y) float32 쌍들] 두 묶음(획 양쪽 가장자리) + 나머지.
    /// 두 가장자리의 가운데를 이은 선과 두 가장자리 사이의 평균 폭으로 바꿉니다.
    static func centerline(_ b: Data) -> (points: [CGPoint], width: CGFloat)? {
        let bytes = [UInt8](b)
        guard bytes.count > 40, bytes[0] == 0x74, bytes[1] == 0x70, bytes[2] == 0x6c, bytes[3] == 0 else { return nil }
        var i = 8
        while i < bytes.count, bytes[i] != 0 { i += 1 }
        guard i + 1 < bytes.count, String(decoding: bytes[8..<i], as: UTF8.self).hasPrefix("A(S(uu))A(S(uu))") else { return nil }
        i += 1

        func u32() -> Int? {
            guard i + 4 <= bytes.count else { return nil }
            let v = Int(bytes[i]) | Int(bytes[i + 1]) << 8 | Int(bytes[i + 2]) << 16 | Int(bytes[i + 3]) << 24
            i += 4
            return v
        }
        func f32(_ at: Int) -> CGFloat {
            let bits = UInt32(bytes[at]) | UInt32(bytes[at + 1]) << 8 | UInt32(bytes[at + 2]) << 16 | UInt32(bytes[at + 3]) << 24
            return CGFloat(Float(bitPattern: bits))
        }
        func edge() -> [CGPoint]? {
            guard let n = u32(), n >= 0, n < 100_000, i + n * 8 <= bytes.count else { return nil }
            var pts: [CGPoint] = []
            pts.reserveCapacity(n)
            for k in 0..<n { pts.append(CGPoint(x: f32(i + k * 8), y: f32(i + k * 8 + 4))) }
            i += n * 8
            return pts
        }
        guard let a = edge(), let c = edge(), a.count + c.count >= 2 else { return nil }
        if a.count < 2 || c.count < 2 {
            let one = a.count >= c.count ? a : c
            return (one.count == 1 ? [one[0], CGPoint(x: one[0].x + 0.1, y: one[0].y)] : one, 1)
        }
        let n = max(a.count, c.count)
        let ra = resample(a, n), rc = resample(c, n)
        var mid: [CGPoint] = []
        for k in 0..<n { mid.append(CGPoint(x: (ra[k].x + rc[k].x) / 2, y: (ra[k].y + rc[k].y) / 2)) }
        // 폭: 한쪽 가장자리의 점에서 다른 쪽 선까지의 가장 가까운 거리의 중앙값 (인덱스를 맞춰 재면 두껍게 나옴)
        var dists: [CGFloat] = []
        for q in a {
            var best = CGFloat.greatestFiniteMagnitude
            for k in 1..<c.count {
                let p0 = c[k - 1], p1 = c[k]
                let dx = p1.x - p0.x, dy = p1.y - p0.y
                let l2 = dx * dx + dy * dy
                let t = l2 > 0 ? max(0, min(1, ((q.x - p0.x) * dx + (q.y - p0.y) * dy) / l2)) : 0
                best = min(best, hypot(q.x - (p0.x + dx * t), q.y - (p0.y + dy * t)))
            }
            dists.append(best)
        }
        dists.sort()
        return (mid, max(0.6, dists[dists.count / 2]))
    }

    /// 점 목록을 길이 비례로 n개로 다시 뽑습니다
    private static func resample(_ p: [CGPoint], _ n: Int) -> [CGPoint] {
        guard p.count != n, p.count >= 2, n >= 2 else { return p }
        var cum: [CGFloat] = [0]
        for k in 1..<p.count { cum.append(cum[k - 1] + hypot(p[k].x - p[k - 1].x, p[k].y - p[k - 1].y)) }
        let total = cum[cum.count - 1]
        guard total > 0 else { return Array(repeating: p[0], count: n) }
        var out: [CGPoint] = []
        var seg = 1
        for k in 0..<n {
            let d = total * CGFloat(k) / CGFloat(n - 1)
            while seg < p.count - 1, cum[seg] < d { seg += 1 }
            let span = cum[seg] - cum[seg - 1]
            let t = span > 0 ? (d - cum[seg - 1]) / span : 0
            out.append(CGPoint(x: p[seg - 1].x + (p[seg].x - p[seg - 1].x) * t, y: p[seg - 1].y + (p[seg].y - p[seg - 1].y) * t))
        }
        return out
    }

    /// 2차 곡선 구간들을 표본 점으로: 시작점에서 (제어점, 끝점) 쌍마다 곡선을 이음.
    /// GoodNotes 4의 GNQuadraticLine2는 점이 [시작, 제어1, 끝1, 제어2, 끝2…]처럼 홀수 개로 들어 있음
    static func sampleQuad(start: CGPoint, segments: [(c: CGPoint, e: CGPoint)]) -> [CGPoint] {
        var out: [CGPoint] = [start]
        var p0 = start
        for seg in segments {
            for k in 1...6 {
                let t = CGFloat(k) / 6, u = 1 - t
                out.append(CGPoint(x: u * u * p0.x + 2 * u * t * seg.c.x + t * t * seg.e.x,
                                   y: u * u * p0.y + 2 * u * t * seg.c.y + t * t * seg.e.y))
            }
            p0 = seg.e
        }
        return out
    }

    private static func quadPath(_ p: [CGPoint]) -> [CGPoint] {
        guard p.count >= 3, p.count % 2 == 1 else { return p } // 짝수 개면 곡선 구조가 아니라 그대로 꺾은선
        var segs: [(c: CGPoint, e: CGPoint)] = []
        var i = 1
        while i + 1 < p.count { segs.append((p[i], p[i + 1])); i += 2 }
        return sampleQuad(start: p[0], segments: segs)
    }

    // MARK: 그림 넣기

    /// 쪽 내용을 그대로(벡터 유지) 다시 그려 만든, 주석을 다른 쪽과 나눠 갖지 않는 새 쪽
    static func independentCopy(of page: PDFPage) -> PDFPage? {
        guard let ref = page.pageRef else { return nil }
        var box = page.bounds(for: .cropBox)
        if page.rotation % 180 != 0 { box = CGRect(x: 0, y: 0, width: box.height, height: box.width) }
        guard box.width > 0, box.height > 0 else { return nil }
        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(origin: .zero, size: box.size))
        let data = renderer.pdfData { ctx in
            ctx.beginPage()
            let cg = ctx.cgContext
            cg.translateBy(x: 0, y: box.height)
            cg.scaleBy(x: 1, y: -1)
            cg.concatenate(ref.getDrawingTransform(.cropBox, rect: CGRect(origin: .zero, size: box.size), rotate: 0, preserveAspectRatio: true))
            cg.drawPDFPage(ref)
        }
        guard let np = PDFDocument(data: data)?.page(at: 0) else { return nil }
        return (np.copy() as? PDFPage) ?? np
    }

    /// 쪽 내용을 그대로(벡터 유지) 다시 그리고 그 위에 그림들을 얹은 새 쪽. 그림은 필기보다 아래에 놓입니다 (필기는 그 뒤에 주석으로 얹음).
    /// canvasWidth: 필기 좌표계의 쪽 너비 (없으면 쪽 너비의 11/6배). 돌려주는 값: (새 쪽, 놓은 그림 수)
    static func withImages(_ page: PDFPage, _ images: [PageImage], canvasWidth: CGFloat? = nil) -> (PDFPage?, Int) {
        guard let ref = page.pageRef else { return (nil, 0) }
        var box = page.bounds(for: .cropBox)
        if page.rotation % 180 != 0 { box = CGRect(x: 0, y: 0, width: box.height, height: box.width) }
        guard box.width > 0, box.height > 0 else { return (nil, 0) }
        let cw = canvasWidth ?? page.bounds(for: .cropBox).width * canvasScale
        guard cw > 0 else { return (nil, 0) }
        let s = box.width / cw
        var placed = 0
        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(origin: .zero, size: box.size))
        let data = renderer.pdfData { ctx in
            ctx.beginPage()
            let cg = ctx.cgContext
            cg.saveGState()
            cg.translateBy(x: 0, y: box.height)
            cg.scaleBy(x: 1, y: -1)
            cg.concatenate(ref.getDrawingTransform(.cropBox, rect: CGRect(origin: .zero, size: box.size), rotate: 0, preserveAspectRatio: true))
            cg.drawPDFPage(ref)
            cg.restoreGState()
            for im in images {
                guard let img = UIImage(contentsOfFile: im.url.path) else { continue }
                let r = CGRect(x: im.rect.minX * s, y: im.rect.minY * s, width: im.rect.width * s, height: im.rect.height * s)
                cg.saveGState()
                if im.rotation != 0 {
                    cg.translateBy(x: r.midX, y: r.midY)
                    cg.rotate(by: im.rotation)
                    cg.translateBy(x: -r.midX, y: -r.midY)
                }
                img.draw(in: r)
                cg.restoreGState()
                placed += 1
            }
        }
        guard placed > 0, let doc = PDFDocument(data: data), let np = doc.page(at: 0) else { return (nil, 0) }
        return (np, placed)
    }

    // MARK: PDF에 Ink 주석으로 넣기 (이 앱이 필기를 저장하는 방식과 같음: NoteController.writeInk)

    /// 글상자를 PDF의 글상자(FreeText) 주석으로 넣습니다. 높이는 글 길이에서 계산합니다.
    private static func addTexts(_ texts: [TextBox], to page: PDFPage) -> Int {
        let b = page.bounds(for: .cropBox)
        guard b.width > 0 else { return 0 }
        let s = 1 / canvasScale
        var n = 0
        for t in texts where !t.text.isEmpty {
            let size = max(4, t.fontSize * s)
            let font = UIFont(name: t.fontName, size: size) ?? UIFont.systemFont(ofSize: size)
            let pad = t.padding * s
            let w = max(20, t.width * s)
            let box = (t.text as NSString).boundingRect(with: CGSize(width: max(10, w - 2 * pad), height: .greatestFiniteMagnitude),
                                                        options: [.usesLineFragmentOrigin], attributes: [.font: font], context: nil)
            let h = ceil(box.height) + 2 * pad
            // 왼쪽 위(y 아래로) → PDF 좌표(y 위로)
            let frame = CGRect(x: b.minX + t.origin.x * s, y: b.maxY - t.origin.y * s - h, width: w, height: h)
            let a = PDFAnnotation(bounds: frame, forType: .freeText, withProperties: nil)
            a.contents = t.text
            a.font = font
            a.fontColor = t.color
            a.userName = TextTag.encode(color: t.color, size: size, bold: false, alignment: t.alignment == "center" ? .center : (t.alignment == "right" ? .right : .left))
            a.color = .clear
            switch t.alignment { case "center": a.alignment = .center; case "right": a.alignment = .right; default: a.alignment = .left }
            let border = PDFBorder()
            border.lineWidth = 0
            a.border = border
            page.addAnnotation(a)
            n += 1
        }
        return n
    }

    /// canvasWidth: 필기 좌표계의 쪽 너비 (없으면 PDF 쪽 너비의 11/6배: GoodNotes 4는 늘 그렇고, 5 이상은 쪽 템플릿의 너비를 넘겨줌)
    static func addInk(_ strokes: [Stroke], to page: PDFPage, canvasWidth: CGFloat? = nil) -> Int {
        let b = page.bounds(for: .cropBox)
        guard b.width > 0 else { return 0 }
        let cw = canvasWidth ?? b.width * canvasScale
        guard cw > 0 else { return 0 }
        let s = b.width / cw
        var n = 0
        for st in strokes where st.points.count >= 2 {
            let a = PDFAnnotation(bounds: b, forType: .ink, withProperties: nil)
            let path = UIBezierPath()
            let first = st.points[0]
            path.move(to: CGPoint(x: first.x * s, y: b.height - first.y * s))
            for q in st.points.dropFirst() { path.addLine(to: CGPoint(x: q.x * s, y: b.height - q.y * s)) }
            a.add(path)
            a.color = st.color
            let border = PDFBorder()
            border.lineWidth = max(1.2, st.pdfUnits ? st.width : st.width * s) // 너무 가늘면 화면에서 흐려 보임
            a.border = border
            page.addAnnotation(a)
            n += 1
        }
        return n
    }
}
