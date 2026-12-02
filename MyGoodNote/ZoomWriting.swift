import PDFKit
import PencilKit
import UIKit

/// GoodNotes' 확대 쓰기 창: a strip under the page where the part of the page inside the blue frame is shown big.
/// What is written there is put onto the page at the frame's size, then the strip shows the page again.
final class ZoomWritingView: UIView, PKCanvasViewDelegate {
    /// the frame on the page, in page points (y down, as the page's canvas)
    private(set) var zoomRect = CGRect(x: 24, y: 60, width: 300, height: 80)
    var page: PDFPage?
    /// the page's box (crop box) and the page's ink as it is now
    var pageBox: () -> CGRect = { .zero }
    var inkProvider: () -> PKDrawing = { PKDrawing() }
    /// the page's own strokes and text boxes (not in the canvas' drawing: the page draws them by a view of its own)
    var ownProvider: () -> ([ImportedInkView.Stroke], [ImportedInkView.TextItem]) = { ([], []) }
    /// strokes written here, already in page points
    var commit: ([PKStroke]) -> Void = { _ in }
    /// the frame moved: the page draws it
    var windowChanged: (CGRect) -> Void = { _ in }
    var onClose: () -> Void = {}
    /// the eraser: the point on the page (page points) and how far it reaches there
    var onErase: (CGPoint, CGFloat) -> Void = { _, _ in }
    var eraserOn = false { didSet { eraser.isEnabled = eraserOn } }
    var eraserSize: CGFloat = 22
    private lazy var eraser: UILongPressGestureRecognizer = {
        let g = UILongPressGestureRecognizer(target: self, action: #selector(erased(_:)))
        g.minimumPressDuration = 0
        g.allowableMovement = .greatestFiniteMagnitude
        g.cancelsTouchesInView = false
        g.isEnabled = false
        return g
    }()
    @objc private func erased(_ g: UILongPressGestureRecognizer) {
        guard eraserOn, g.state == .began || g.state == .changed, canvas.bounds.width > 0, zoomRect.width > 0 else { return }
        let q = g.location(in: canvas)
        guard canvas.bounds.contains(q) else { return }
        let k = canvas.bounds.width / zoomRect.width
        onErase(CGPoint(x: zoomRect.minX + q.x / k, y: zoomRect.minY + q.y / k), eraserSize / 2 / k)
    }
    /// the grip on the bar dragged: the strip's height changes (vertical move of the finger, and the state of the drag)
    var onResize: (CGFloat, UIGestureRecognizer.State) -> Void = { _, _ in }
    /// the button on the bar: the strip goes to the other edge of the screen (top or bottom)
    var onMove: () -> Void = {}
    private var moveButton: UIButton?
    func setDockedOnTop(_ top: Bool) {
        moveButton?.configuration?.image = UIImage(systemName: top ? "arrow.down.to.line" : "arrow.up.to.line", withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .regular))
    }

    private let background = UIImageView()
    let canvas = PKCanvasView()
    private let bar = UIView()
    private var margin: CGFloat = 24

    @objc private func gripDragged(_ g: UIPanGestureRecognizer) { onResize(g.translation(in: self).y, g.state) }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(white: 0.11, alpha: 1)
        bar.backgroundColor = UIColor(white: 0.13, alpha: 1)
        bar.translatesAutoresizingMaskIntoConstraints = false
        background.translatesAutoresizingMaskIntoConstraints = false
        background.contentMode = .scaleToFill
        canvas.translatesAutoresizingMaskIntoConstraints = false
        canvas.overrideUserInterfaceStyle = .light // 흰 쪽 위의 글씨: 어두운 모드의 밝은 글씨 색으로 바뀌지 않게
        canvas.backgroundColor = .clear
        canvas.isOpaque = false
        canvas.isScrollEnabled = false
        canvas.delegate = self
        addGestureRecognizer(eraser)
        addSubview(bar); addSubview(background); addSubview(canvas)
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: topAnchor), bar.leadingAnchor.constraint(equalTo: leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: trailingAnchor), bar.heightAnchor.constraint(equalToConstant: 46),
            background.topAnchor.constraint(equalTo: bar.bottomAnchor), background.leadingAnchor.constraint(equalTo: leadingAnchor),
            background.trailingAnchor.constraint(equalTo: trailingAnchor), background.bottomAnchor.constraint(equalTo: bottomAnchor),
            canvas.topAnchor.constraint(equalTo: background.topAnchor), canvas.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            canvas.trailingAnchor.constraint(equalTo: background.trailingAnchor), canvas.bottomAnchor.constraint(equalTo: background.bottomAnchor),
        ])
        func button(_ symbol: String, _ action: @escaping () -> Void) -> UIButton {
            var c = UIButton.Configuration.plain()
            c.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .regular))
            c.baseForegroundColor = .white
            let b = UIButton(configuration: c, primaryAction: UIAction { _ in action() })
            b.widthAnchor.constraint(equalToConstant: 48).isActive = true
            return b
        }
        let mover = button("arrow.up.to.line") { [weak self] in self?.onMove() }
        moveButton = mover
        let left = UIStackView(arrangedSubviews: [button("increase.indent") { [weak self] in self?.shift(dx: 30) },
                                                  button("decrease.indent") { [weak self] in self?.shift(dx: -30) }, mover])
        var closeConfig = UIButton.Configuration.plain()
        closeConfig.image = UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .semibold))
        closeConfig.baseForegroundColor = .systemRed
        let close = UIButton(configuration: closeConfig, primaryAction: UIAction { [weak self] _ in self?.onClose() })
        close.widthAnchor.constraint(equalToConstant: 48).isActive = true
        let right = UIStackView(arrangedSubviews: [button("arrow.left.to.line") { [weak self] in self?.stepBack() },
                                                   button("arrow.right.to.line") { [weak self] in self?.stepForward() },
                                                   button("return") { [weak self] in self?.newLine() }, close])
        for s in [left, right] { s.axis = .horizontal; s.spacing = 6; s.translatesAutoresizingMaskIntoConstraints = false; bar.addSubview(s) }
        let grip = UIView(); grip.backgroundColor = UIColor(white: 0.85, alpha: 1); grip.layer.cornerRadius = 2.5
        grip.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(grip)
        let drag = UIPanGestureRecognizer(target: self, action: #selector(gripDragged(_:)))
        bar.addGestureRecognizer(drag)
        NSLayoutConstraint.activate([
            left.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 24), left.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            right.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -24), right.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            grip.centerXAnchor.constraint(equalTo: bar.centerXAnchor), grip.topAnchor.constraint(equalTo: bar.topAnchor, constant: 10),
            grip.widthAnchor.constraint(equalToConstant: 130), grip.heightAnchor.constraint(equalToConstant: 5),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        if canvas.bounds.width > 0, abs(zoomRect.height - zoomRect.width * canvas.bounds.height / canvas.bounds.width) > 0.5 { fitWindow() }
    }

    /// the frame's height follows the strip's shape
    private func fitWindow() {
        guard canvas.bounds.width > 0 else { return }
        zoomRect.size.height = zoomRect.width * canvas.bounds.height / canvas.bounds.width
        refresh()
    }

    /// starts at the page's top left (or where the last line ended), half the page wide
    func start(on page: PDFPage) {
        settle()
        self.page = page
        let b = pageBox()
        margin = max(12, b.width * 0.04)
        let w = max(120, b.width * 0.5)
        zoomRect = CGRect(x: margin, y: min(max(0, b.height * 0.06), max(0, b.height - 40)), width: w, height: w * 0.25)
        fitWindow()
        refresh()
    }

    func move(to r: CGRect) {
        let b = pageBox()
        var w = r
        w.origin.x = max(0, min(w.origin.x, max(0, b.width - w.width)))
        w.origin.y = max(0, min(w.origin.y, max(0, b.height - w.height)))
        zoomRect = w
        refresh()
    }

    /// the frame on the page dragged by hand: what was written goes first
    func beginManualAdjust() { settle() }

    /// the frame's width changed by hand (its height follows the strip's shape); the frame stays inside the page
    func resizeFrame(width: CGFloat) {
        let b = pageBox()
        var w = zoomRect
        w.size.width = max(80, min(width, max(80, b.width - w.origin.x)))
        zoomRect = w
        fitWindow()
        move(to: zoomRect)
    }

    private func shift(dx: CGFloat) { settle(); var w = zoomRect; w.origin.x += dx; margin += dx; move(to: w) }
    private func stepForward() { settle(); var w = zoomRect; w.origin.x += w.width * 0.8; move(to: w) }
    private func stepBack() { settle(); var w = zoomRect; w.origin.x -= w.width * 0.8; move(to: w) }
    private func newLine() { settle(); var w = zoomRect; w.origin.x = margin; w.origin.y += w.height * 0.85; move(to: w) }

    /// the page inside the frame, with its ink, as the strip's background
    func refresh() {
        windowChanged(zoomRect)
        guard let page, canvas.bounds.width > 0, zoomRect.width > 0 else { return }
        let size = canvas.bounds.size
        let k = size.width / zoomRect.width
        let box = pageBox()
        let ink = inkProvider()
        let image = UIGraphicsImageRenderer(size: size).image { ctx in
            let g = ctx.cgContext
            UIColor.white.setFill()
            g.fill(CGRect(origin: .zero, size: size))
            g.saveGState()
            g.scaleBy(x: k, y: k)
            g.translateBy(x: -zoomRect.minX, y: -zoomRect.minY)
            g.saveGState()
            // page points, y down → the PDF's y up
            g.translateBy(x: 0, y: box.height)
            g.scaleBy(x: 1, y: -1)
            g.translateBy(x: -box.minX, y: -box.minY)
            page.draw(with: .cropBox, to: g)
            g.restoreGState()
            // the page's own strokes and text boxes (page points, y down)
            let (strokes, texts) = ownProvider()
            g.setLineCap(.round)
            g.setLineJoin(.round)
            for st in strokes where st.points.count >= 2 {
                g.setStrokeColor(st.color.withAlphaComponent(st.marker ? 0.4 : 1).cgColor)
                g.setLineWidth(st.width)
                g.beginPath()
                g.move(to: st.points[0])
                for q in st.points.dropFirst() { g.addLine(to: q) }
                g.strokePath()
            }
            for t in texts {
                let para = NSMutableParagraphStyle()
                para.alignment = t.alignment
                (t.text as NSString).draw(in: t.rect.insetBy(dx: 2, dy: 2), withAttributes: [.font: t.font, .foregroundColor: t.color, .paragraphStyle: para])
            }
            g.restoreGState()
            ink.image(from: zoomRect, scale: max(1, k * UIScreen.main.scale)).draw(in: CGRect(origin: .zero, size: size))
        }
        background.image = image
    }

    // MARK: what is written here goes onto the page, smaller
    //
    // A stroke is put onto the page as soon as the canvas reports it (not when the Pencil lifts: then the stroke may not be in the
    // drawing yet). The strip is cleared only after the Pencil has been still for a moment, never while a stroke is being drawn
    // (clearing the canvas then throws the stroke away). Until then the strokes stay shown here, and the page shows them too.

    /// how many of the canvas' strokes are already on the page
    private var committed = 0
    private var drawingNow = false
    private var idleTimer: Timer?
    /// the last stroke ended near the right edge: the frame goes on once the strip is cleared
    private var advance = false

    func canvasViewDidBeginUsingTool(_ canvasView: PKCanvasView) {
        drawingNow = true
        idleTimer?.invalidate()
    }

    func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
        sync()
        if !drawingNow { scheduleIdle() }
    }

    func canvasViewDidEndUsingTool(_ canvasView: PKCanvasView) {
        drawingNow = false
        sync()
        scheduleIdle()
    }

    /// the strokes not yet on the page, moved onto it at the frame's size
    private func sync() {
        let strokes = canvas.drawing.strokes
        if strokes.count < committed { committed = strokes.count; return } // undone here
        guard strokes.count > committed, canvas.bounds.width > 0 else { return }
        let k = zoomRect.width / canvas.bounds.width
        let t = CGAffineTransform(scaleX: k, y: k).concatenating(CGAffineTransform(translationX: zoomRect.minX, y: zoomRect.minY))
        var moved: [PKStroke] = []
        for var s in strokes[committed...] {
            if s.renderBounds.maxX > canvas.bounds.width * 0.82 { advance = true }
            s.transform = s.transform.concatenating(t)
            moved.append(s)
        }
        committed = strokes.count
        commit(moved)
    }

    private func scheduleIdle() {
        idleTimer?.invalidate()
        idleTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: false) { [weak self] _ in self?.idle() }
    }

    /// the Pencil has been still: clear the strip (its strokes are on the page), go on if the line ran out, show the page again
    private func idle() {
        guard !drawingNow else { scheduleIdle(); return }
        clearStrip()
        if advance {
            advance = false
            var w = zoomRect
            w.origin.x += w.width * 0.6
            move(to: w)
        } else {
            refresh()
        }
    }

    private func clearStrip() {
        if canvas.drawing.strokes.count > 0 || committed > 0 { canvas.drawing = PKDrawing() }
        committed = 0
    }

    /// before the frame is moved by hand (or the page changes): what was written goes first
    private func settle() {
        idleTimer?.invalidate()
        sync()
        if !drawingNow { clearStrip() }
        advance = false
    }

    override func willMove(toSuperview newSuperview: UIView?) {
        super.willMove(toSuperview: newSuperview)
        if newSuperview == nil { idleTimer?.invalidate() }
    }
}

/// the laser pointer: a red dot under the finger or the Pencil that fades behind it, nothing is written
final class LaserView: UIView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isMultipleTouchEnabled = false
    }
    required init?(coder: NSCoder) { fatalError() }

    private func dot(at p: CGPoint, radius: CGFloat, fade: Double) {
        let l = CAShapeLayer()
        l.path = UIBezierPath(ovalIn: CGRect(x: -radius, y: -radius, width: radius * 2, height: radius * 2)).cgPath
        l.position = p
        l.fillColor = UIColor(red: 1, green: 0.1, blue: 0.1, alpha: 0.9).cgColor
        l.shadowColor = UIColor.red.cgColor; l.shadowRadius = 6; l.shadowOpacity = 0.9; l.shadowOffset = .zero
        layer.addSublayer(l)
        let a = CABasicAnimation(keyPath: "opacity")
        a.fromValue = 1; a.toValue = 0; a.duration = fade
        a.isRemovedOnCompletion = false; a.fillMode = .forwards
        l.add(a, forKey: "fade")
        DispatchQueue.main.asyncAfter(deadline: .now() + fade) { l.removeFromSuperlayer() }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) { if let t = touches.first { dot(at: t.location(in: self), radius: 9, fade: 0.8) } }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) { if let t = touches.first { dot(at: t.location(in: self), radius: 9, fade: 0.8) } }
}
