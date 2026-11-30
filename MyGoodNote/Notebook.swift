import UIKit

/// a new notebook: blank pages with the paper chosen (줄 노트, 모눈, 점, 무지), portrait or landscape, as a PDF
enum Paper: String, CaseIterable, Identifiable {
    case lined, grid, dots, plain
    var id: String { rawValue }
    var label: String {
        switch self { case .lined: return "줄 노트"; case .grid: return "모눈"; case .dots: return "점"; case .plain: return "무지" }
    }
}

enum Notebook {
    /// A4 pages (595 × 842 pt); `pages` of them
    static func make(paper: Paper, landscape: Bool, pages: Int = 1) -> Data {
        let size = landscape ? CGSize(width: 842, height: 595) : CGSize(width: 595, height: 842)
        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(origin: .zero, size: size))
        return renderer.pdfData { ctx in
            for _ in 0..<max(1, pages) {
                ctx.beginPage()
                let g = ctx.cgContext
                UIColor.white.setFill()
                g.fill(CGRect(origin: .zero, size: size))
                let line = UIColor(red: 0.74, green: 0.82, blue: 0.92, alpha: 1)
                switch paper {
                case .plain:
                    break
                case .lined:
                    g.setStrokeColor(line.cgColor); g.setLineWidth(0.6)
                    var y: CGFloat = 70
                    while y < size.height - 30 { g.move(to: CGPoint(x: 30, y: y)); g.addLine(to: CGPoint(x: size.width - 30, y: y)); y += 28 }
                    g.strokePath()
                    g.setStrokeColor(UIColor(red: 0.95, green: 0.7, blue: 0.7, alpha: 1).cgColor)
                    g.move(to: CGPoint(x: 72, y: 30)); g.addLine(to: CGPoint(x: 72, y: size.height - 30)); g.strokePath()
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
