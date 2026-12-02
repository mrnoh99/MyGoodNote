import UIKit

/// a new notebook: blank pages with the paper chosen (줄 노트, 모눈, 점, 무지), portrait or landscape, as a PDF
enum Paper: String, CaseIterable, Identifiable {
    case plain, dots, grid, linedNarrow, lined, cornell, legal, music, todo
    var id: String { rawValue }
    var label: String {
        switch self {
        case .plain: return "백지"; case .dots: return "점선지"; case .grid: return "모눈 종이"
        case .linedNarrow: return "줄친 종이 (좁은 간격)"; case .lined: return "줄친 종이 (넓은 간격)"
        case .cornell: return "코넬 노트"; case .legal: return "법률 용지"; case .music: return "오선지"; case .todo: return "할 일 목록"
        }
    }
    /// the GoodNotes' two groups
    var essential: Bool { switch self { case .plain, .dots, .grid, .linedNarrow, .lined: return true; default: return false } }
}

enum PaperTint: String, CaseIterable, Identifiable {
    case cream, white
    var id: String { rawValue }
    var label: String { self == .cream ? "노란색 종이" : "흰색 종이" }
    var color: UIColor { self == .cream ? UIColor(red: 0.973, green: 0.969, blue: 0.9, alpha: 1) : .white }
}

enum Notebook {
    /// A4 pages (595 × 842 pt); `pages` of them
    static func make(paper: Paper, landscape: Bool, pages: Int = 1, tint: PaperTint = .white) -> Data {
        let size = landscape ? CGSize(width: 842, height: 595) : CGSize(width: 595, height: 842)
        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(origin: .zero, size: size))
        return renderer.pdfData { ctx in
            for _ in 0..<max(1, pages) {
                ctx.beginPage()
                let g = ctx.cgContext
                tint.color.setFill()
                g.fill(CGRect(origin: .zero, size: size))
                let line = UIColor(red: 0.74, green: 0.82, blue: 0.92, alpha: 1)
                switch paper {
                case .plain:
                    break
                case .lined, .linedNarrow, .legal:
                    let gap: CGFloat = paper == .linedNarrow ? 20 : 28
                    g.setStrokeColor(line.cgColor); g.setLineWidth(0.6)
                    var y: CGFloat = paper == .legal ? 90 : 70
                    while y < size.height - 30 { g.move(to: CGPoint(x: paper == .legal ? 0 : 30, y: y)); g.addLine(to: CGPoint(x: paper == .legal ? size.width : size.width - 30, y: y)); y += gap }
                    g.strokePath()
                    g.setStrokeColor(UIColor(red: 0.95, green: 0.7, blue: 0.7, alpha: 1).cgColor)
                    if paper == .legal {
                        g.move(to: CGPoint(x: 72, y: 0)); g.addLine(to: CGPoint(x: 72, y: size.height))
                        g.move(to: CGPoint(x: 76, y: 0)); g.addLine(to: CGPoint(x: 76, y: size.height))
                        g.move(to: CGPoint(x: 0, y: 70)); g.addLine(to: CGPoint(x: size.width, y: 70))
                    } else if paper == .lined {
                        g.move(to: CGPoint(x: 72, y: 30)); g.addLine(to: CGPoint(x: 72, y: size.height - 30))
                    }
                    g.strokePath()
                case .cornell:
                    g.setStrokeColor(line.cgColor); g.setLineWidth(0.6)
                    var y: CGFloat = 90
                    while y < size.height - 150 { g.move(to: CGPoint(x: 0, y: y)); g.addLine(to: CGPoint(x: size.width, y: y)); y += 24 }
                    g.strokePath()
                    g.setStrokeColor(UIColor(white: 0.55, alpha: 1).cgColor); g.setLineWidth(1)
                    g.move(to: CGPoint(x: 150, y: 70)); g.addLine(to: CGPoint(x: 150, y: size.height - 150))
                    g.move(to: CGPoint(x: 0, y: 70)); g.addLine(to: CGPoint(x: size.width, y: 70))
                    g.move(to: CGPoint(x: 0, y: size.height - 150)); g.addLine(to: CGPoint(x: size.width, y: size.height - 150))
                    g.strokePath()
                case .music:
                    g.setStrokeColor(UIColor(white: 0.45, alpha: 1).cgColor); g.setLineWidth(0.6)
                    var top: CGFloat = 60
                    while top + 40 < size.height - 40 {
                        for k in 0..<5 { let y = top + CGFloat(k) * 9; g.move(to: CGPoint(x: 30, y: y)); g.addLine(to: CGPoint(x: size.width - 30, y: y)) }
                        top += 80
                    }
                    g.strokePath()
                case .todo:
                    g.setStrokeColor(line.cgColor); g.setLineWidth(0.6)
                    var y: CGFloat = 80
                    while y < size.height - 40 {
                        g.stroke(CGRect(x: 36, y: y - 16, width: 14, height: 14))
                        g.move(to: CGPoint(x: 62, y: y)); g.addLine(to: CGPoint(x: size.width - 30, y: y))
                        y += 32
                    }
                    g.strokePath()
                case .grid:
                    g.setStrokeColor(line.cgColor); g.setLineWidth(0.5)
                    var x: CGFloat = 20
                    while x < size.width { g.move(to: CGPoint(x: x, y: 0)); g.addLine(to: CGPoint(x: x, y: size.height)); x += 20 }
                    var y: CGFloat = 20
                    while y < size.height { g.move(to: CGPoint(x: 0, y: y)); g.addLine(to: CGPoint(x: size.width, y: y)); y += 20 }
                    g.strokePath()
                case .dots:
                    g.setFillColor(UIColor(white: 0.6, alpha: 1).cgColor)
                    var y: CGFloat = 24
                    while y < size.height {
                        var x: CGFloat = 24
                        while x < size.width { g.fillEllipse(in: CGRect(x: x - 0.9, y: y - 0.9, width: 1.8, height: 1.8)); x += 20 }
                        y += 20
                    }
                }
            }
        }
    }
}
