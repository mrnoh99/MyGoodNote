import Foundation
import os
import PDFKit
import UIKit

/// GoodNotes 5 이상(.goodnotes)의 필기를 PDF 하나로 바꿉니다. 필기는 PDF의 Ink 주석으로 옮겨 이 앱에서 지우고 옮길 수 있습니다.
///
/// 패키지 안 (샘플 문서 5개에서 확인한 구조):
/// - index.events.pb: 길이가 앞에 붙은 프로토콜 버퍼 메시지들. 메시지의 두 번째 필드 번호가 종류:
///   54 = 쪽 {2: 쪽 ID, 3:{1: 템플릿 ID}, 4:{1: 순서 키(문자열, 작은 것이 앞)}},
///   2 = 템플릿 {2: 템플릿 ID, 4: 첨부 ID(배경 PDF), 5: PDF 쪽 번호, 8:{1: 너비, 2: 높이 (필기 좌표계 크기)}}
/// - attachments/<첨부 ID>: 배경 PDF
/// - notes/<쪽 ID에 1을 더한 ID>: 그 쪽의 필기. 메시지 묶음이고, 획은 필드 7 {2: LZ4('bv41')로 압축한 획 데이터,
///   4: 색 {1:R 2:G 3:B 4:A 실수, 없는 값은 0(A는 1)}, 3: 펜 종류}. 지운 획은 점이 하나도 없는 채로 남아 있음.
/// - 획 데이터: "tpl\0" 용기. 서식 "vA(v)A(u)A(u)…": v = 16비트 정수, u = 32비트 실수.
///   세 번째 배열(A(u), 3개씩)이 획의 점 (x, y, 굵기)
extension GoodNotesConverter {
    struct G5Template { var attachment: String?; var pdfPage: Int?; var width: CGFloat = 0; var height: CGFloat = 0 }
    struct G5Page { var id: String; var template: String?; var order: String }

    static func convertGN5(package dir: URL, to out: URL) -> Result {
        var r = Result()
        let fm = FileManager.default
        guard let ev = try? Data(contentsOf: dir.appendingPathComponent("index.events.pb")) else {
            r.notes.append("index.events.pb를 읽지 못했습니다.")
            return r
        }
        var pages: [G5Page] = []
        var templates: [String: G5Template] = [:]
        for m in PB.stream([UInt8](ev)) {
            guard let fs = PB.fields(m), let kind = fs.map({ $0.number }).first(where: { $0 != 1 }),
                  let body = fs.first(where: { $0.number == kind && $0.wire == 2 }), let bf = PB.fields(body.bytes) else { continue }
            if kind == 54 {
                guard let id = PB.string(bf, 2) else { continue }
                let tpl = PB.sub(bf, 3).flatMap { PB.string($0, 1) }
                let ord = PB.sub(bf, 4).flatMap { PB.string($0, 1) } ?? ""
                pages.append(G5Page(id: id, template: tpl, order: ord))
            } else if kind == 2 && fs.count == 2 {
                guard let tid = PB.string(bf, 2) else { continue }
                var t = G5Template()
                t.attachment = PB.string(bf, 4)
                t.pdfPage = PB.int(bf, 5).map { Int($0) }
                if let sz = PB.sub(bf, 8), let w = PB.float(sz, 1), let h = PB.float(sz, 2) { t.width = CGFloat(w); t.height = CGFloat(h) }
                templates[tid] = t
            }
        }
        guard !pages.isEmpty else { r.notes.append("쪽 정보가 비어 있습니다."); return r }
        pages.sort { $0.order < $1.order }

        // 첨부 번호 → 파일 (index.attachments.pb: 번호와 파일 이름이 다른 문서가 있음. 없으면 번호가 곧 파일 이름)
        var attachmentPath: [String: String] = [:]
        if let ad = try? Data(contentsOf: dir.appendingPathComponent("index.attachments.pb")) {
            for m in PB.stream([UInt8](ad)) {
                if let f = PB.fields(m), let id = PB.string(f, 1), let path = PB.string(f, 2) { attachmentPath[id.uppercased()] = path }
            }
        }
        func attachmentURL(_ id: String) -> URL {
            if let p = attachmentPath[id.uppercased()] { return dir.appendingPathComponent(p) }
            return dir.appendingPathComponent("attachments").appendingPathComponent(id)
        }

        // 배경 PDF들
        var docs: [String: PDFDocument] = [:]
        var urls: [String: URL] = [:]
        func loadDoc(_ id: String) -> PDFDocument? {
            if let d = docs[id] { return d }
            let u = attachmentURL(id)
            guard fm.fileExists(atPath: u.path) else { return nil }
            let bytes = (try? fm.attributesOfItem(atPath: u.path)[.size] as? Int) ?? 0
            ImportModel.crumb("문서 \(ImportModel.crumbDoc) · 안의 PDF 열기 \(u.lastPathComponent) \(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))")
            guard let d = PDFDocument(url: u) else { return nil }
            ImportModel.crumb("문서 \(ImportModel.crumbDoc) · PDF 열기 끝")
            docs[id] = d; urls[id] = u
            return d
        }

        // 쪽마다: 배경(어느 PDF의 몇 번째 쪽인지)과 필기
        struct Plan { var src: PDFDocument?; var index: Int; var width: CGFloat; var height: CGFloat; var ink: [Stroke]; var images: [PageImage]; var big: String? = nil }
        // 아주 큰 배경 PDF(100MB 넘음)는 바로 열지 않고(PDFKit이 통째로 읽다가 죽을 수 있음) 쪽 수와 크기만 가볍게 읽어 둠
        var cgDocs: [String: CGPDFDocument] = [:]
        var cgPages: [String: Int] = [:]
        var bigCache: [String: Bool] = [:]
        func isBig(_ id: String) -> Bool {
            if let b = bigCache[id] { return b }
            let b = ((try? fm.attributesOfItem(atPath: attachmentURL(id).path)[.size] as? Int) ?? 0) > 100_000_000
            bigCache[id] = b
            return b
        }
        var plans: [Plan] = []
        var unsupported: [String: Int] = [:]
        var inkFailed = 0
        // a big background PDF is imported as it is (its handwriting is not carried over), so the pages' handwriting is not even read: that is where a big document died
        var skipInk = templates.values.contains { $0.attachment.map { isBig($0) } ?? false }
        let bigBook = skipInk
        // 큰 배경 PDF가 하나뿐인 문서는 쪽을 하나씩 훑지 않고(수천 쪽을 도는 동안 앱이 죽은 적이 있음) 원본 PDF를 바로 복사합니다
        let attachmentIDs = Set(templates.values.compactMap { $0.attachment })
        if bigBook, attachmentIDs.count == 1, let only = attachmentIDs.first {
            let u = attachmentURL(only)
            ImportModel.crumb("문서 \(ImportModel.crumbDoc) · 큰 원본 PDF 복사")
            stepHandler("큰 원본 PDF 복사 중 (\(pages.count)쪽)")
            try? fm.removeItem(at: out)
            do { try fm.copyItem(at: u, to: out) } catch {
                r.notes.append("원본 PDF를 복사하지 못했습니다: \(error.localizedDescription)")
                return r
            }
            r.notes.append("PDF가 너무 커서(\(ByteCountFormatter.string(fromByteCount: Int64((try? fm.attributesOfItem(atPath: u.path)[.size] as? Int) ?? 0), countStyle: .file))) 필기는 읽지 않고 원본 PDF만 가져옵니다. 쪽 구성(GoodNotes에서 추가·삭제한 쪽)은 반영되지 않을 수 있습니다.")
            return finish(pages: pages.count, how: " (큰 원본 그대로)")
        }
        stepHandler("필기 읽는 중")
        for (n, p) in pages.enumerated() {
            if shouldStop() { r.notes.append("사용자가 이 문서를 건너뛰었습니다 (\(n)/\(pages.count)쪽까지 진행)"); return r }
            // 어디까지 왔는지와 남은 메모리를 디스크에 적어 둠(앱이 죽으면 다음에 보임). 메모리가 모자라면 그 문서의 필기 읽기를 그만두고 원본만 가져옴
            if n % 25 == 0 {
                stepHandler("필기 읽는 중 \(n + 1)/\(pages.count)쪽")
                ImportModel.crumb("문서 \(ImportModel.crumbDoc) · 필기 읽는 중 \(n + 1)/\(pages.count)쪽")
            }
            if !skipInk, os_proc_available_memory() < 400 * 1_048_576 {
                skipInk = true
                for i in plans.indices { plans[i].ink = []; plans[i].images = [] }
                r.notes.append("메모리가 모자라 \(n + 1)/\(pages.count)쪽에서 필기 읽기를 그만두었습니다. 이 문서의 필기는 옮기지 못했습니다.")
            }
            let t = p.template.flatMap { templates[$0] } ?? G5Template()
            var src: PDFDocument?
            var idx = 0
            var bigID: String?
            var bigSize: CGRect?
            if let a = t.attachment, isBig(a) {
                if cgDocs[a] == nil { cgDocs[a] = CGPDFDocument(attachmentURL(a) as CFURL); cgPages[a] = cgDocs[a]?.numberOfPages ?? 0 }
                bigID = a // a big PDF is never opened by PDFKit, whether the light reader could read it or not
                if cgDocs[a] != nil {
                    if let pn = t.pdfPage, pn >= 1, pn <= cgPages[a] ?? 0 { idx = pn - 1 }
                    // a big PDF is not asked for the page's size at all (reading its pages one by one is what brought the app down at page ~2300): the size only matters for the handwriting, which is not carried over
                }
            }
            if bigID == nil, let a = t.attachment, let d = loadDoc(a) {
                src = d
                if let pn = t.pdfPage, pn >= 1, pn <= d.pageCount { idx = pn - 1 }
                if d.pageCount > 1 && dumpBudget["G5 PDF 쪽"] ?? 0 < 3 {
                    dumpBudget["G5 PDF 쪽", default: 0] += 1
                    r.dumps.append("구조 G5 템플릿 PDF쪽수=\(d.pageCount) 필드5=\(t.pdfPage.map(String.init) ?? "없음") → 쪽 \(idx + 1)")
                }
            }
            let srcW = src?.page(at: idx)?.bounds(for: .cropBox) ?? bigSize
            let w = t.width > 0 ? t.width : (srcW.map { $0.width * canvasScale } ?? 833)
            let h = t.height > 0 ? t.height : (srcW.map { $0.height * canvasScale } ?? 1078)
            var ink: [Stroke] = []
            var images: [PageImage] = []
            if !skipInk, let noteID = incrementUUID(p.id) {
                let nf = dir.appendingPathComponent("notes").appendingPathComponent(noteID)
                if let size = (try? fm.attributesOfItem(atPath: nf.path)[.size] as? Int), size > 0 {
                    if let got = readG5Ink(nf, attachment: attachmentURL, unsupported: &unsupported, dumps: &r.dumps) { ink = got.strokes; images = got.images } else { inkFailed += 1 }
                }
            }
            plans.append(Plan(src: src, index: idx, width: w, height: h, ink: ink, images: images, big: bigID))
        }

        // 큰 PDF: 필기·그림이 없고 쪽 구성이 그대로면 원본 파일을 그냥 복사 (PDFKit으로 열지 않음). 아니면 그제서야 엽니다.
        if let first = plans.compactMap({ $0.big }).first {
            let u = attachmentURL(first)
            do {
                if !(plans.allSatisfy({ $0.big == first }) && plans.enumerated().allSatisfy({ $0.element.index == $0.offset }) && cgPages[first] == plans.count) {
                    r.notes.append("큰 PDF라 쪽 구성을 다시 맞추지 않고 원본 PDF를 그대로 가져옵니다 (GoodNotes의 쪽 추가·삭제·순서는 반영되지 않을 수 있음).")
                }
                // 필기가 있어도: 이렇게 큰 PDF는 PDFKit이 열다가 앱이 죽으므로 원본만 가져오고, 옮기지 못한 필기는 알림
                let lost = plans.reduce(0) { $0 + $1.ink.count }, lostImg = plans.reduce(0) { $0 + $1.images.count }
                if bigBook { r.notes.append("PDF가 너무 커서(\(ByteCountFormatter.string(fromByteCount: Int64((try? fm.attributesOfItem(atPath: u.path)[.size] as? Int) ?? 0), countStyle: .file))) 필기는 읽지 않고 원본 PDF만 가져옵니다.") }
                else if lost + lostImg > 0 { r.notes.append("PDF가 너무 커서(\(ByteCountFormatter.string(fromByteCount: Int64((try? fm.attributesOfItem(atPath: u.path)[.size] as? Int) ?? 0), countStyle: .file))) 필기 \(lost)획, 이미지 \(lostImg)개는 옮기지 못했습니다. 원본 PDF만 가져옵니다.") }
                stepHandler("큰 원본 PDF 복사 중 (\(plans.count)쪽)")
                try? fm.removeItem(at: out)
                do { try fm.copyItem(at: u, to: out) } catch {
                    r.notes.append("원본 PDF를 복사하지 못했습니다: \(error.localizedDescription)")
                    return r
                }
                return finish(pages: plans.count, how: " (큰 원본 그대로)")
            }
        }

        // 쪽 구성이 원본 PDF 하나와 같은지(쪽 순서와 개수가 그대로): 그러면 복사하지 않고 원본을 그대로 씁니다
        var same: PDFDocument?
        if let s0 = plans.first?.src, s0.pageCount == plans.count,
           plans.enumerated().allSatisfy({ $0.element.src === s0 && $0.element.index == $0.offset }) { same = s0 }

        func finish(pages count: Int, how: String) -> Result {
            r.pdf = out
            r.pages = count
            r.notes.append("\(count)쪽 PDF로 변환 (GoodNotes 5 이상)" + how + ", 필기 \(r.strokes)획" + (r.images > 0 ? ", 이미지 \(r.images)개" : ""))
            if inkFailed > 0 { r.notes.append("필기를 읽지 못한 쪽 \(inkFailed)개") }
            if !unsupported.isEmpty {
                r.notes.append("옮기지 못한 필기 요소: " + unsupported.sorted { $0.value > $1.value }.map { "\($0.key) \($0.value)개" }.joined(separator: ", "))
            }
            return r
        }

        let doc: PDFDocument
        if let src = same {
            let strokeCount = plans.reduce(0) { $0 + $1.ink.count + $1.images.count }
            if strokeCount == 0, let u = (docs.first { $0.value === src }).flatMap({ urls[$0.key] }) {
                stepHandler("원본 PDF 복사 중 (\(src.pageCount)쪽)")
                try? fm.removeItem(at: out)
                do { try fm.copyItem(at: u, to: out) } catch {
                    r.notes.append("원본 PDF를 복사하지 못했습니다: \(error.localizedDescription)")
                    return r
                }
                return finish(pages: src.pageCount, how: " (원본 그대로)")
            }
            for (i, pl) in plans.enumerated() {
                guard var p = src.page(at: i) else { continue }
                if !pl.images.isEmpty {
                    let (np, placed) = withImages(p, pl.images, canvasWidth: pl.width)
                    if pl.images.count > placed { unsupported["이미지 읽기 실패", default: 0] += pl.images.count - placed }
                    if let np { src.removePage(at: i); src.insert(np, at: i); p = np; r.images += placed }
                }
                if p.rotation != 0, !pl.ink.isEmpty, let np = independentCopy(of: p) { src.removePage(at: i); src.insert(np, at: i); p = np } // 돌린 쪽: 필기 좌표가 맞도록 돌린 모양 그대로 다시 그림
                r.strokes += addInk(pl.ink, to: p, canvasWidth: pl.width)
            }
            doc = src
        } else {
            doc = PDFDocument()
            // 같은 원본 쪽을 여러 쪽이 배경으로 쓰면 copy()한 쪽들이 주석을 함께 가져서 모든 쪽에 필기가 겹쳐 보임: 그런 쪽은 독립된 쪽으로 다시 그림
            var usage: [String: Int] = [:]
            for pl in plans { if let s = pl.src { usage["\(ObjectIdentifier(s).hashValue)-\(pl.index)", default: 0] += 1 } }
            for (n, pl) in plans.enumerated() {
                if shouldStop() { r.notes.append("사용자가 이 문서를 건너뛰었습니다 (\(n)/\(plans.count)쪽까지 진행)"); return r }
                if n % 20 == 0 { stepHandler("쪽 \(n + 1) / \(plans.count)") }
                let page: PDFPage
                if let src = pl.src, let sp = src.page(at: pl.index), let copy = sp.copy() as? PDFPage {
                    page = (usage["\(ObjectIdentifier(src).hashValue)-\(pl.index)"] ?? 0) > 1 ? (independentCopy(of: sp) ?? copy) : copy
                } else {
                    let blank = PDFPage()
                    blank.setBounds(CGRect(x: 0, y: 0, width: 595, height: 595 * pl.height / max(1, pl.width)), for: .mediaBox)
                    page = blank
                    r.blanks += 1
                }
                var target = page
                if !pl.images.isEmpty {
                    let (np, placed) = withImages(page, pl.images, canvasWidth: pl.width)
                    if pl.images.count > placed { unsupported["이미지 읽기 실패", default: 0] += pl.images.count - placed }
                    if let np { target = np; r.images += placed }
                }
                if target.rotation != 0, !pl.ink.isEmpty, let np = independentCopy(of: target) { target = np }
                doc.insert(target, at: doc.pageCount)
                r.strokes += addInk(pl.ink, to: target, canvasWidth: pl.width)
            }
        }
        stepHandler("PDF 저장 중 (\(doc.pageCount)쪽, 필기 \(r.strokes)획)")
        guard let wrote = interruptibleWrite(doc, to: out) else {
            r.notes.append("사용자가 저장 단계에서 이 문서를 건너뛰었습니다 (\(doc.pageCount)쪽)")
            return r
        }
        guard wrote else { r.notes.append("PDF를 저장하지 못했습니다."); return r }
        if let i = plans.firstIndex(where: { $0.ink.contains(where: { $0.points.count >= 2 }) }) { r.dumps.append(inkProbe(out, page: i)) }
        return finish(pages: doc.pageCount, how: r.blanks > 0 ? " (빈 쪽 \(r.blanks)개 포함)" : "")
    }

    /// 쪽 ID → 그 쪽의 필기 파일 이름 (128비트 값으로 보고 1을 더함)
    static func incrementUUID(_ id: String) -> String? {
        var hex = Array(id.replacingOccurrences(of: "-", with: "").uppercased())
        guard hex.count == 32 else { return nil }
        var i = 31
        while i >= 0 {
            guard let v = hex[i].hexDigitValue else { return nil }
            if v < 15 { hex[i] = Character(String(v + 1, radix: 16, uppercase: true)); break }
            hex[i] = "0"; i -= 1
        }
        let s = String(hex)
        return [s.prefix(8), s.dropFirst(8).prefix(4), s.dropFirst(12).prefix(4), s.dropFirst(16).prefix(4), s.dropFirst(20)].map(String.init).joined(separator: "-")
    }

    /// 한 쪽의 필기 파일에서 획을 읽음 (지워진 획 = 점이 없는 획은 건너뜀). 읽지 못하는 요소는 세고 구조를 기록
    static func readG5Ink(_ url: URL, attachment: (String) -> URL, unsupported: inout [String: Int], dumps: inout [String]) -> (strokes: [Stroke], images: [PageImage])? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        var out: [Stroke] = []
        var images: [String: PageImage] = [:]   // 요소 번호 → 그림 (같은 요소가 다시 나오면 뒤의 것)
        var imageOrder: [String] = []
        func fail(_ name: String, _ detail: String) {
            unsupported[name, default: 0] += 1
            if dumpBudget[name, default: 0] < 3 {
                dumpBudget[name, default: 0] += 1
                dumps.append("구조 \(name){\(detail)}")
            }
        }
        for m in PB.stream([UInt8](data)) {
            guard let fs = PB.fields(m) else { fail("G5 메시지", "읽을 수 없음 \(m.count)바이트"); continue }
            let nums = Set(fs.map { $0.number })
            if let body = fs.first(where: { $0.number == 7 && $0.wire == 2 }) {
                guard let st = PB.fields(body.bytes), let blob = st.first(where: { $0.number == 2 && $0.wire == 2 })?.bytes else {
                    fail("G5 획", "필드 \(PB.describe(PB.fields(body.bytes)))"); continue
                }
                guard !blob.isEmpty else { continue }
                // 작은 획은 압축 없이 "tpl"로 바로 시작함
                let isRaw = blob.count >= 4 && blob[0] == 0x74 && blob[1] == 0x70 && blob[2] == 0x6c && blob[3] == 0
                guard let dec = isRaw ? blob : LZ4.bv41(blob), let shape = strokeShape(dec) else {
                    fail("G5 획 데이터", "압축 \(blob.prefix(12).map { String(format: "%02x", $0) }.joined()) 필드 \(PB.describe(st))"); continue
                }
                if shape.points.isEmpty { continue } // 지워진 획
                let pen = PB.int(st, 3) ?? 1
                if pen != 1, dumpBudget["G5 펜 종류 \(pen)", default: 0] < 2 {
                    dumpBudget["G5 펜 종류 \(pen)", default: 0] += 1
                    dumps.append("구조 G5 펜 종류=\(pen) 필드 \(PB.describe(st))")
                }
                var c: [Int: CGFloat] = [:]
                if let cf = PB.sub(st, 4) { for f in cf where f.wire == 5 { c[f.number] = CGFloat(PB.floatValue(f)) } }
                let color = UIColor(red: c[1] ?? 0, green: c[2] ?? 0, blue: c[3] ?? 0, alpha: c[4] ?? 1)
                var points = shape.points
                if points.count == 1 { points.append(CGPoint(x: points[0].x + 0.1, y: points[0].y)) }
                out.append(Stroke(points: points, width: max(0.5, shape.width), color: color, pdfUnits: isPenFormat(dec)))
            } else if nums.isSubset(of: [1, 2, 3, 4, 8, 9, 14, 16]) && nums != [1] {
                continue // 획 앞에 붙는 머리(식별 번호·버전)
            } else if nums == [1], let body = fs.first(where: { $0.number == 1 && $0.wire == 2 }), let el = PB.fields(body.bytes) {
                // 요소 하나의 내용. 첨부 번호(필드 4)와 모서리 두 점(필드 2·3)이 있으면 그림, 그 밖(짧은 갱신 기록 등)은 건너뜀
                guard let att = PB.string(el, 4), let id = PB.string(el, 1),
                      let p0 = PB.sub(el, 2).flatMap({ PB.sub($0, 1) }), let p1 = PB.sub(el, 3).flatMap({ PB.sub($0, 1) }),
                      let x0 = PB.float(p0, 1), let y0 = PB.float(p0, 2), let x1 = PB.float(p1, 1), let y1 = PB.float(p1, 2) else { continue }
                let rect = CGRect(x: CGFloat(min(x0, x1)), y: CGFloat(min(y0, y1)), width: CGFloat(abs(x1 - x0)), height: CGFloat(abs(y1 - y0)))
                guard rect.width > 0, rect.height > 0 else { continue }
                if images[id] == nil { imageOrder.append(id) }
                images[id] = PageImage(url: attachment(att), rect: rect)
            } else {
                fail("G5 요소 필드 \(nums.sorted().map(String.init).joined(separator: ","))", PB.describe(fs))
            }
        }
        return (out, imageOrder.compactMap { images[$0] })
    }

    /// 획 데이터에서 (점들, 굵기). 서식이 세 가지:
    /// - "vA(v)A(u)A(u)…" (펜): 세 번째 배열이 (x, y, 굵기) 점들
    /// - "A(S(uu))A(S(uu))A(v)" (GoodNotes 4에서 온 가변 굵기 획): 획 양쪽 윤곽선 → 가운데 선과 평균 폭
    /// - "vuA(v)A(S(uu))A(S(uuuu))vA(f)" (형광펜·얇은 선): u = 굵기, 시작점 하나 + (제어점, 끝점) 2차 곡선 구간들
    static func strokeShape(_ d: [UInt8]) -> (points: [CGPoint], width: CGFloat)? {
        guard d.count > 12, d[0] == 0x74, d[1] == 0x70, d[2] == 0x6c, d[3] == 0 else { return nil }
        var e = 8
        while e < d.count, d[e] != 0 { e += 1 }
        let sig = String(decoding: d[8..<e], as: UTF8.self)
        if sig.hasPrefix("vA(v)A(u)A(u)") {
            guard let pts = tplPoints(d) else { return nil }
            if pts.isEmpty { return ([], 0) }
            return (pts.map { CGPoint(x: $0.x, y: $0.y) }, pts.map { $0.w }.reduce(0, +) / CGFloat(pts.count))
        }
        if sig.hasPrefix("A(S(uu))A(S(uu))") {
            if emptyEdges(d, from: e + 1) { return ([], 0) }
            guard let s = centerline(Data(d)) else { return nil }
            return (s.points, s.width)
        }
        if sig.hasPrefix("vuA(v)A(S(uu))A(S(uuuu))") { return quadStroke(d, from: e + 1) }
        return nil
    }

    /// 획 데이터가 펜 서식("vA(v)A(u)A(u)…")인지
    static func isPenFormat(_ d: [UInt8]) -> Bool {
        guard d.count > 12, d[0] == 0x74, d[1] == 0x70, d[2] == 0x6c, d[3] == 0 else { return false }
        var e = 8
        while e < d.count, d[e] != 0 { e += 1 }
        return String(decoding: d[8..<e], as: UTF8.self).hasPrefix("vA(v)A(u)A(u)")
    }

    /// 양쪽 윤곽선의 점이 하나도 없으면(지워진 획) true
    private static func emptyEdges(_ d: [UInt8], from: Int) -> Bool {
        guard from + 4 <= d.count else { return false }
        func u32(_ at: Int) -> Int { Int(d[at]) | Int(d[at + 1]) << 8 | Int(d[at + 2]) << 16 | Int(d[at + 3]) << 24 }
        let n1 = u32(from)
        guard n1 >= 0, from + 4 + n1 * 8 + 4 <= d.count else { return false }
        return n1 == 0 && u32(from + 4) == 0
    }

    private static func quadStroke(_ d: [UInt8], from: Int) -> (points: [CGPoint], width: CGFloat)? {
        var i = from + 2 // v
        func u32(_ at: Int) -> Int { Int(d[at]) | Int(d[at + 1]) << 8 | Int(d[at + 2]) << 16 | Int(d[at + 3]) << 24 }
        func f32(_ at: Int) -> CGFloat {
            let bits = UInt32(d[at]) | UInt32(d[at + 1]) << 8 | UInt32(d[at + 2]) << 16 | UInt32(d[at + 3]) << 24
            return CGFloat(Float(bitPattern: bits))
        }
        guard i + 4 <= d.count else { return nil }
        let width = f32(i); i += 4
        guard i + 4 <= d.count else { return nil }
        let nv = u32(i); i += 4 + 2 * nv
        guard nv >= 0, i + 4 <= d.count else { return nil }
        let n2 = u32(i); i += 4
        guard n2 >= 0, n2 < 100_000, i + n2 * 8 <= d.count else { return nil }
        let startAt = i; i += n2 * 8
        guard i + 4 <= d.count else { return nil }
        let n3 = u32(i); i += 4
        guard n3 >= 0, n3 < 1_000_000, i + n3 * 16 <= d.count else { return nil }
        if n2 == 0 { return ([], width) } // 지워진 획
        var segs: [(c: CGPoint, e: CGPoint)] = []
        segs.reserveCapacity(n3)
        for k in 0..<n3 {
            let b = i + k * 16
            segs.append((CGPoint(x: f32(b), y: f32(b + 4)), CGPoint(x: f32(b + 8), y: f32(b + 12))))
        }
        return (sampleQuad(start: CGPoint(x: f32(startAt), y: f32(startAt + 4)), segments: segs), width)
    }

    /// 획 데이터("tpl\0" 용기)에서 점 (x, y, 굵기) 목록: 세 번째 배열
    static func tplPoints(_ d: [UInt8]) -> [(x: CGFloat, y: CGFloat, w: CGFloat)]? {
        guard d.count > 12, d[0] == 0x74, d[1] == 0x70, d[2] == 0x6c, d[3] == 0 else { return nil }
        var i = 8
        var sig: [Character] = []
        while i < d.count, d[i] != 0 { sig.append(Character(UnicodeScalar(d[i]))); i += 1 }
        i += 1
        var types: [(array: Bool, ch: Character)] = []
        var k = 0
        while k < sig.count {
            if sig[k] == "A" {
                guard k + 3 < sig.count else { return nil }
                types.append((true, sig[k + 2])); k += 4
            } else { types.append((false, sig[k])); k += 1 }
        }
        func u32(_ at: Int) -> Int { Int(d[at]) | Int(d[at + 1]) << 8 | Int(d[at + 2]) << 16 | Int(d[at + 3]) << 24 }
        var arrays: [(ch: Character, start: Int, count: Int)] = []
        for t in types {
            if !t.array { i += (t.ch == "v" ? 2 : 4); continue }
            guard i + 4 <= d.count else { return nil }
            let n = u32(i); i += 4
            let size = t.ch == "v" ? 2 : 4
            guard n >= 0, n < 2_000_000, i + n * size <= d.count else { return nil }
            arrays.append((t.ch, i, n)); i += n * size
        }
        guard arrays.count >= 3, arrays[2].ch == "u", arrays[2].count % 3 == 0 else { return nil }
        let a = arrays[2]
        func f32(_ at: Int) -> CGFloat {
            let bits = UInt32(d[at]) | UInt32(d[at + 1]) << 8 | UInt32(d[at + 2]) << 16 | UInt32(d[at + 3]) << 24
            return CGFloat(Float(bitPattern: bits))
        }
        return (0..<(a.count / 3)).map { n in (f32(a.start + n * 12), f32(a.start + n * 12 + 4), f32(a.start + n * 12 + 8)) }
    }
}

// MARK: 프로토콜 버퍼를 읽는 최소한의 도구 (GoodNotes 5 이상의 파일용)

enum PB {
    struct Field {
        let number: Int
        let wire: Int
        let value: UInt64      // wire 0(정수), 1·5(고정 길이 값의 비트)
        let bytes: [UInt8]     // wire 2(길이가 붙은 값)
    }

    static func varint(_ b: [UInt8], _ i: inout Int) -> UInt64? {
        var r: UInt64 = 0
        var s: UInt64 = 0
        while i < b.count {
            let c = b[i]; i += 1
            if s < 64 { r |= UInt64(c & 0x7f) << s }
            if c < 0x80 { return r }
            s += 7
        }
        return nil
    }

    /// 메시지 하나의 필드들. 형식이 어긋나면 nil
    static func fields(_ b: [UInt8]) -> [Field]? {
        var i = 0
        var out: [Field] = []
        while i < b.count {
            guard let k = varint(b, &i) else { return nil }
            let n = Int(k >> 3), w = Int(k & 7)
            switch w {
            case 0:
                guard let v = varint(b, &i) else { return nil }
                out.append(Field(number: n, wire: 0, value: v, bytes: []))
            case 1:
                guard i + 8 <= b.count else { return nil }
                var v: UInt64 = 0
                for j in 0..<8 { v |= UInt64(b[i + j]) << UInt64(8 * j) }
                i += 8
                out.append(Field(number: n, wire: 1, value: v, bytes: []))
            case 5:
                guard i + 4 <= b.count else { return nil }
                var v: UInt64 = 0
                for j in 0..<4 { v |= UInt64(b[i + j]) << UInt64(8 * j) }
                i += 4
                out.append(Field(number: n, wire: 5, value: v, bytes: []))
            case 2:
                guard let len = varint(b, &i), len <= UInt64(b.count - i) else { return nil }
                out.append(Field(number: n, wire: 2, value: 0, bytes: Array(b[i..<(i + Int(len))])))
                i += Int(len)
            default:
                return nil
            }
        }
        return out
    }

    /// 길이가 앞에 붙은 메시지들의 묶음
    static func stream(_ b: [UInt8]) -> [[UInt8]] {
        var i = 0
        var out: [[UInt8]] = []
        while i < b.count {
            guard let len = varint(b, &i), len <= UInt64(b.count - i) else { break }
            out.append(Array(b[i..<(i + Int(len))]))
            i += Int(len)
        }
        return out
    }

    static func string(_ fs: [Field], _ n: Int) -> String? {
        fs.first(where: { $0.number == n && $0.wire == 2 }).map { String(decoding: $0.bytes, as: UTF8.self) }
    }
    static func sub(_ fs: [Field], _ n: Int) -> [Field]? {
        fs.first(where: { $0.number == n && $0.wire == 2 }).flatMap { fields($0.bytes) }
    }
    static func int(_ fs: [Field], _ n: Int) -> UInt64? {
        fs.first(where: { $0.number == n && $0.wire == 0 })?.value
    }
    static func floatValue(_ f: Field) -> Float { Float(bitPattern: UInt32(truncatingIfNeeded: f.value)) }
    static func float(_ fs: [Field], _ n: Int) -> Float? {
        fs.first(where: { $0.number == n && $0.wire == 5 }).map { floatValue($0) }
    }

    /// 진단용 한 줄 요약: 필드 번호=값
    static func describe(_ fs: [Field]?) -> String {
        guard let fs else { return "읽을 수 없음" }
        return fs.prefix(24).map { f in
            switch f.wire {
            case 0: return "\(f.number)=\(f.value)"
            case 5: return "\(f.number)=\(String(format: "%.3f", floatValue(f)))f"
            case 1: return "\(f.number)=d\(f.value)"
            default:
                if let s = String(data: Data(f.bytes), encoding: .utf8), !s.isEmpty, s.count < 60, s.allSatisfy({ !$0.isASCII || ($0.asciiValue ?? 0) >= 32 }) { return "\(f.number)=\"\(s)\"" }
                return "\(f.number)=[\(f.bytes.count)바이트]"
            }
        }.joined(separator: " ")
    }
}

/// Apple의 LZ4 묶음("bv41" 블록의 연속)을 푸는 도구
enum LZ4 {
    static func block(_ src: [UInt8], from: Int, count: Int) -> [UInt8]? {
        var out: [UInt8] = []
        var i = from
        let end = from + count
        while i < end {
            let token = Int(src[i]); i += 1
            var lit = token >> 4
            if lit == 15 {
                while true {
                    guard i < end else { return nil }
                    let x = Int(src[i]); i += 1; lit += x
                    if x != 255 { break }
                }
            }
            guard i + lit <= end else { return nil }
            out.append(contentsOf: src[i..<(i + lit)]); i += lit
            if i >= end { break }
            guard i + 2 <= end else { return nil }
            let off = Int(src[i]) | Int(src[i + 1]) << 8; i += 2
            var ml = token & 15
            if ml == 15 {
                while true {
                    guard i < end else { return nil }
                    let x = Int(src[i]); i += 1; ml += x
                    if x != 255 { break }
                }
            }
            ml += 4
            guard off > 0, off <= out.count, out.count + ml < 64_000_000 else { return nil }
            for _ in 0..<ml { out.append(out[out.count - off]) }
        }
        return out
    }

    static func bv41(_ s: [UInt8]) -> [UInt8]? {
        var i = 0
        var out: [UInt8] = []
        func u32(_ at: Int) -> Int { Int(s[at]) | Int(s[at + 1]) << 8 | Int(s[at + 2]) << 16 | Int(s[at + 3]) << 24 }
        while i + 4 <= s.count {
            let magic = String(decoding: s[i..<(i + 4)], as: UTF8.self)
            if magic == "bv4$" { break }
            if magic == "bv41" {
                guard i + 12 <= s.count else { return nil }
                let comp = u32(i + 8)
                guard comp >= 0, i + 12 + comp <= s.count, let d = block(s, from: i + 12, count: comp) else { return nil }
                out += d; i += 12 + comp
            } else if magic == "bv4-" {
                guard i + 8 <= s.count else { return nil }
                let raw = u32(i + 4)
                guard raw >= 0, i + 8 + raw <= s.count else { return nil }
                out += s[(i + 8)..<(i + 8 + raw)]; i += 8 + raw
            } else { return nil }
        }
        return out
    }
}
