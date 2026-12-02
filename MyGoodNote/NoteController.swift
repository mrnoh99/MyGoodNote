import PDFKit
import PencilKit
import UniformTypeIdentifiers
import UIKit
import UIKit.UIGestureRecognizerSubclass

// The writing screen of MyGoodNote: PDFKit shows the pages, a PencilKit canvas lies over each page, and saving writes
// the ink back into the PDF as Ink annotations (so other PDF apps show it). It is AllEditor's native PDF screen
// (AllEditorPdfNative.swift) taken out of its app: no web view, no ribbon, its own bars.

/// what the screen used to tell the AllEditor web suite: nothing here (stubs keep the shared code unchanged)
enum AEPdfNative {
    static var hosts: [String: UIViewController] = [:]
    static func post(_ body: [String: Any]) {}
    static func note(_ text: String) { print("[note]", text) }

    /// `from` put in place of `to` under a file coordinator (iCloud sees one finished change), else moved directly
    static func replace(_ from: URL, _ to: URL, coordinated: Bool) throws {
        let fm = FileManager.default
        if coordinated {
            let coordinator = NSFileCoordinator(filePresenter: nil)
            var coordError: NSError?
            var opError: Error?
            coordinator.coordinate(writingItemAt: to, options: .forReplacing, error: &coordError) { dest in
                do {
                    if fm.fileExists(atPath: dest.path) { _ = try fm.replaceItemAt(dest, withItemAt: from) } else { try fm.moveItem(at: from, to: dest) }
                } catch { opError = error }
            }
            if let e = coordError ?? (opError as NSError?) { try? fm.removeItem(at: from); throw e }
            return
        }
        if fm.fileExists(atPath: to.path) { _ = try fm.replaceItemAt(to, withItemAt: from) } else { try fm.moveItem(at: from, to: to) }
    }
}

@available(iOS 16.0, *)
final class NoteController: UIViewController, PDFPageOverlayViewProvider, PKCanvasViewDelegate, UIDocumentPickerDelegate, UIGestureRecognizerDelegate, UIColorPickerViewControllerDelegate {
    enum Tool { case pen, eraser, marker, lasso, select, text, laser }
    /// the open notes shown as tabs under the title (the host keeps the list)
    struct TabInfo { let id: URL; let title: String }
    enum TabAction { case select(URL), close(URL), new }
    var tabs: [TabInfo] = []
    var activeTab: URL?
    var onTab: ((TabAction) -> Void)?
    private let tabStrip = UIScrollView()
    private var tabHeight: NSLayoutConstraint?
    private let tabRow = UIStackView()
    // 확대 쓰기 창 and the laser pointer
    private var zoomView: ZoomWritingView?
    private lazy var pdfBottom: NSLayoutConstraint = pdfView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
    private lazy var pdfTop: NSLayoutConstraint = pdfView.topAnchor.constraint(equalTo: top.bottomAnchor)
    private var zoomPage: PDFPage?
    private let zoomFrame = UIView()
    private let zoomHandle = UIImageView()
    private var zoomRectStart = CGRect.zero
    private let laser = LaserView()
    private let zoomButton = UIButton(configuration: .plain())
    /// the lasso works on the canvas: the pen strokes of the pages are taken into it then (the eraser takes the page's own strokes off by itself)
    private var takesInkNow: Bool { false } // the lasso does not take them: in the canvas they come out faint or not at all
    private var inking: Bool { tool == .pen || tool == .eraser || tool == .marker || tool == .lasso }
    private let textTap = UITapGestureRecognizer()
    var doc: PDFDocument
    let path: String
    let titleText: String
    let coordinated: Bool
    var hostId = ""
    var rel = ""
    var dirName = "documents"
    var embedded = false
    /// the screen asks its host to close it (saved first)
    var onClose: (() -> Void)?
    private var listening = false
    /// where 받아쓰기 and 글상자 put their text: the last place tapped with 글상자, else the middle of the page shown
    private var textPlace: (PDFPage, CGPoint)?
    /// the form field the 양식 buttons last went to (shown highlighted)
    var formFocus: PDFAnnotation?
    private let pdfView = PDFView()
    private let thumbs = PDFThumbnailView()
    private var thumbsWidth: NSLayoutConstraint?
    private let top = UIView()
    private let toolRow = UIStackView()
    /// the second bar (tools, colors, widths) and the ✨ button: hidden while the 이음오피스 ribbon above drives the screen
    private let toolsBar = UIView()
    private var toolsHeight: NSLayoutConstraint?
    /// buttons of the top row the ribbon repeats (home ‹, search, ✨ AI, writing off): hidden while hosted
    private var ribbonRedundant: [UIView] = []
    private(set) var ribbonHosted = false
    private let optionRow = UIStackView()
    private let status = UILabel()
    private let titleButton = UIButton(configuration: .plain())
    private var writeButton: UIButton?
    private var toolButtons: [Tool: UIButton] = [:]
    /// a canvas per page while it shows, the drawing of every page touched, the pages whose Ink was taken in —
    /// all by the page itself (pages are copied, moved and deleted)
    private var canvases: [ObjectIdentifier: PKCanvasView] = [:]
    private var drawings: [ObjectIdentifier: PKDrawing] = [:]
    private var taken = Set<ObjectIdentifier>()
    /// a page's own pen strokes (PDF annotations) shown by an ImportedInkView and hidden in the page meanwhile; they are shown again for the save
    private var hiddenInk: [ObjectIdentifier: [PDFAnnotation]] = [:]
    private var importedViews: [ObjectIdentifier: ImportedInkView] = [:]
    private var ownEraser: [ObjectIdentifier: UILongPressGestureRecognizer] = [:]
    /// the eraser's width (PencilKit shows its own circle at the pen's tip; the page's own strokes are erased within the same circle)
    private let eraserSize: CGFloat = 22
    /// the page's own strokes as they are now (erased ones gone); the page's annotations are made to match when the file is saved,
    /// not while erasing (changing the annotations moved the page under the pen)
    private var ownInkModel: [ObjectIdentifier: [ImportedInkView.Stroke]] = [:]
    private var ownInkEdited = Set<ObjectIdentifier>()
    /// the page's text boxes (FreeText annotations) drawn by the same view, in a real font (PDFKit draws them thin and soft); hidden in the page meanwhile
    private var hiddenText: [ObjectIdentifier: [PDFAnnotation]] = [:]
    private var ownTexts: [ObjectIdentifier: [ImportedInkView.TextItem]] = [:]
    private var ownParsed = Set<ObjectIdentifier>()
    /// text boxes erased: taken off the page's annotations at the next save (not while erasing: that moved the page)
    private var deletedTexts: [ObjectIdentifier: [PDFAnnotation]] = [:]
    private var textFont: UIFont { textFont(size: 16, bold: false) }
    private func textFont(size: CGFloat, bold: Bool) -> UIFont {
        UIFont(name: bold ? "AppleSDGothicNeo-Bold" : "AppleSDGothicNeo-Medium", size: size) ?? UIFont.systemFont(ofSize: size, weight: bold ? .bold : .medium)
    }
    private var textMover: [ObjectIdentifier: UILongPressGestureRecognizer] = [:]
    private var zoomHeight: NSLayoutConstraint!
    private var zoomOnTop = false
    private var zoomEdge: NSLayoutConstraint?
    private var pdfTopC: NSLayoutConstraint?
    private var zoomHeightStart: CGFloat = 330
    private var movingText: (item: ImportedInkView.TextItem, start: CGPoint, moved: Bool)?
    private enum LassoMode { case none, drawing, moving, turning }
    private var turnStart: CGFloat = 0
    private var lassoMode = LassoMode.none
    private var lassoStart = CGPoint.zero
    private var lassoPoints: [CGPoint] = []
    private var inkSelection: (id: ObjectIdentifier, idx: Set<Int>)?
    private var dirty = false
    /// a change the quick save cannot write (pages added, moved, turned or deleted, bookmarks, text marks, text boxes)
    private var structural = false
    /// the pages whose ink changed since the last save, and which page each canvas is
    private var inkChanged = Set<ObjectIdentifier>()
    private var canvasPage: [ObjectIdentifier: PDFPage] = [:]
    private var writing = true
    private var pencilOnly = (UserDefaults.standard.object(forKey: "pencilOnlyDefault") as? Bool) ?? true
    private var tool: Tool = .pen
    private var penColor = UIColor(red: 0.86, green: 0.22, blue: 0.18, alpha: 1)
    private var penWidth: CGFloat = 2
    private var markerColor = UIColor(red: 1, green: 0.85, blue: 0.2, alpha: 1)
    private var markerWidth: CGFloat = 14
    private var penColors: [UIColor] = [.black, UIColor(red: 0.86, green: 0.22, blue: 0.18, alpha: 1), UIColor(red: 0.16, green: 0.42, blue: 1, alpha: 1), UIColor(red: 0.13, green: 0.6, blue: 0.3, alpha: 1), UIColor(red: 1, green: 0.6, blue: 0, alpha: 1), UIColor(red: 0.1, green: 0.65, blue: 0.7, alpha: 1)]
    private var markerColors: [UIColor] = [UIColor(red: 1, green: 0.85, blue: 0.2, alpha: 1), UIColor(red: 0.5, green: 0.9, blue: 0.4, alpha: 1), UIColor(red: 1, green: 0.5, blue: 0.75, alpha: 1), UIColor(red: 0.45, green: 0.8, blue: 1, alpha: 1)]

    init(doc: PDFDocument, path: String, title: String, coordinated: Bool) {
        self.doc = doc; self.path = path; self.titleText = title; self.coordinated = coordinated
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(white: 0.16, alpha: 1)
        view.clipsToBounds = true
        buildTop()
        thumbs.translatesAutoresizingMaskIntoConstraints = false
        pdfView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(thumbs)
        view.addSubview(pdfView)
        thumbsWidth = thumbs.widthAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            thumbs.topAnchor.constraint(equalTo: top.bottomAnchor),
            thumbs.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            thumbs.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            thumbsWidth!,
            pdfTop,
            pdfView.leadingAnchor.constraint(equalTo: thumbs.trailingAnchor),
            pdfView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            pdfBottom,
        ])
        pdfView.backgroundColor = UIColor(white: 0.16, alpha: 1)
        pdfView.pageOverlayViewProvider = self
        pdfView.isInMarkupMode = true // the Pencil draws on the page overlays, a finger scrolls and zooms
        pdfView.displayMode = .singlePageContinuous
        pdfView.displayDirection = .vertical
        pdfView.pageShadowsEnabled = true
        bakeRotations(doc)
        pdfView.document = doc
        pdfView.autoScales = true
        pdfView.maxScaleFactor = 8
        // the page is not to move when the Pencil touches it (it moved as if to line itself up with the screen when it did not fit): the page's
        // position is held from the Pencil's touch down until a moment after it lifts
        let hold = PencilTouchHold(target: nil, action: nil)
        hold.began = { [weak self] in self?.holdPage() }
        hold.ended = { [weak self] in self?.releasePage() }
        hold.delegate = self
        pdfView.addGestureRecognizer(hold)
        thumbs.pdfView = pdfView
        thumbs.layoutMode = .vertical
        thumbs.thumbnailSize = CGSize(width: 90, height: 120)
        thumbs.backgroundColor = UIColor(white: 0.12, alpha: 1)
        thumbs.clipsToBounds = true // folded to no width it drew its pages beside itself (over the AI panel)
        thumbs.isHidden = true
        NotificationCenter.default.addObserver(self, selector: #selector(pageChanged), name: .PDFViewPageChanged, object: pdfView)
        NotificationCenter.default.addObserver(self, selector: #selector(selectionChanged), name: .PDFViewSelectionChanged, object: pdfView)
        NotificationCenter.default.addObserver(self, selector: #selector(scaleChanged), name: .PDFViewScaleChanged, object: pdfView)
        NotificationCenter.default.addObserver(self, selector: #selector(annotationHit(_:)), name: .PDFViewAnnotationHit, object: pdfView)
        pdfView.isFindInteractionEnabled = true // 🔍: the system's find bar over the PDF's text
        textTap.addTarget(self, action: #selector(textTapped(_:)))
        textTap.delegate = self
        textTap.cancelsTouchesInView = false
        pdfView.addGestureRecognizer(textTap)
        NotificationCenter.default.addObserver(self, selector: #selector(appLeaving), name: UIApplication.didEnterBackgroundNotification, object: nil)
        laser.translatesAutoresizingMaskIntoConstraints = false
        laser.isHidden = true
        view.addSubview(laser)
        NSLayoutConstraint.activate([laser.topAnchor.constraint(equalTo: pdfView.topAnchor), laser.leadingAnchor.constraint(equalTo: pdfView.leadingAnchor),
                                     laser.trailingAnchor.constraint(equalTo: pdfView.trailingAnchor), laser.bottomAnchor.constraint(equalTo: pdfView.bottomAnchor)])
        zoomFrame.layer.borderColor = UIColor.systemBlue.cgColor
        zoomFrame.layer.borderWidth = 2
        zoomFrame.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.08)
        // the blue frame on the page: dragged to move it, the handle at its lower right dragged to make it bigger or smaller
        zoomFrame.isUserInteractionEnabled = true
        let drag = UIPanGestureRecognizer(target: self, action: #selector(zoomFrameDragged(_:)))
        zoomFrame.addGestureRecognizer(drag)
        zoomHandle.image = UIImage(systemName: "arrow.up.left.and.arrow.down.right", withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .bold))
        zoomHandle.tintColor = .white
        zoomHandle.backgroundColor = UIColor.systemBlue
        zoomHandle.contentMode = .center
        zoomHandle.layer.cornerRadius = 6
        zoomHandle.isUserInteractionEnabled = true
        zoomHandle.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(zoomFrameResized(_:))))
        zoomFrame.addSubview(zoomHandle)
        buildTabs()
        pageChanged()
        applyTool()
    }

    // MARK: the tabs of the open notes

    private func buildTabs() {
        tabStrip.showsHorizontalScrollIndicator = false
        tabRow.axis = .horizontal
        tabRow.distribution = .fillEqually
        tabRow.translatesAutoresizingMaskIntoConstraints = false
        tabStrip.addSubview(tabRow)
        NSLayoutConstraint.activate([
            tabRow.topAnchor.constraint(equalTo: tabStrip.contentLayoutGuide.topAnchor), tabRow.bottomAnchor.constraint(equalTo: tabStrip.contentLayoutGuide.bottomAnchor),
            tabRow.leadingAnchor.constraint(equalTo: tabStrip.contentLayoutGuide.leadingAnchor), tabRow.trailingAnchor.constraint(equalTo: tabStrip.contentLayoutGuide.trailingAnchor),
            tabRow.heightAnchor.constraint(equalTo: tabStrip.frameLayoutGuide.heightAnchor),
            tabRow.widthAnchor.constraint(greaterThanOrEqualTo: tabStrip.frameLayoutGuide.widthAnchor),
        ])
        for t in tabs {
            let active = t.id == activeTab
            let cell = UIView()
            cell.backgroundColor = active ? UIColor(white: 0.2, alpha: 1) : UIColor(white: 0.16, alpha: 1)
            cell.widthAnchor.constraint(greaterThanOrEqualToConstant: 170).isActive = true
            var cc = UIButton.Configuration.plain()
            cc.image = UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .regular))
            cc.baseForegroundColor = UIColor(white: 0.7, alpha: 1)
            let close = UIButton(configuration: cc, primaryAction: UIAction { [weak self] _ in self?.tabAction(.close(t.id)) })
            var tc = UIButton.Configuration.plain()
            tc.title = t.title
            tc.baseForegroundColor = active ? .white : UIColor(white: 0.75, alpha: 1)
            tc.titleLineBreakMode = .byTruncatingMiddle
            tc.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { a in var a = a; a.font = .systemFont(ofSize: 15); return a }
            let title = UIButton(configuration: tc, primaryAction: UIAction { [weak self] _ in if !active { self?.tabAction(.select(t.id)) } })
            for v in [close, title] { v.translatesAutoresizingMaskIntoConstraints = false; cell.addSubview(v) }
            NSLayoutConstraint.activate([
                close.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4), close.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                close.widthAnchor.constraint(equalToConstant: 36),
                title.leadingAnchor.constraint(equalTo: close.trailingAnchor), title.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -36),
                title.topAnchor.constraint(equalTo: cell.topAnchor), title.bottomAnchor.constraint(equalTo: cell.bottomAnchor),
            ])
            tabRow.addArrangedSubview(cell)
        }
        tabHeight?.constant = tabs.count > 1 ? 40 : 0
        tabStrip.isHidden = tabs.count <= 1
    }

    /// a tab asked for: the note saved first
    private func tabAction(_ a: TabAction) {
        if listening { stopListening() }
        save { [weak self] ok in
            guard ok else { return }
            self?.onTab?(a)
        }
    }

    // MARK: the bars (GoodNotes' layout: navigation and document actions above, the tools under them)

    private func icon(_ symbol: String, _ label: String, _ action: Selector) -> UIButton {
        var c = UIButton.Configuration.plain()
        c.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 19, weight: .regular))
        c.baseForegroundColor = UIColor.systemBlue
        let b = UIButton(configuration: c)
        b.accessibilityLabel = label
        b.addTarget(self, action: action, for: .touchUpInside)
        b.widthAnchor.constraint(equalToConstant: 44).isActive = true
        return b
    }

    private func buildTop() {
        top.translatesAutoresizingMaskIntoConstraints = false
        top.backgroundColor = UIColor(red: 0.2, green: 0.25, blue: 0.35, alpha: 1)
        view.addSubview(top)
        let nav = UIView()
        nav.translatesAutoresizingMaskIntoConstraints = false
        let tools = toolsBar
        tools.translatesAutoresizingMaskIntoConstraints = false
        tools.backgroundColor = UIColor(white: 0.2, alpha: 1)
        toolsHeight = tools.heightAnchor.constraint(equalToConstant: 54)
        tabStrip.translatesAutoresizingMaskIntoConstraints = false
        tabStrip.backgroundColor = UIColor(white: 0.16, alpha: 1)
        tabHeight = tabStrip.heightAnchor.constraint(equalToConstant: 0)
        top.addSubview(nav); top.addSubview(tabStrip); top.addSubview(tools)
        NSLayoutConstraint.activate([
            top.topAnchor.constraint(equalTo: view.topAnchor),
            top.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            top.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            nav.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            nav.leadingAnchor.constraint(equalTo: top.safeAreaLayoutGuide.leadingAnchor, constant: 6),
            nav.trailingAnchor.constraint(equalTo: top.safeAreaLayoutGuide.trailingAnchor, constant: -6),
            nav.heightAnchor.constraint(equalToConstant: 50),
            tabStrip.topAnchor.constraint(equalTo: nav.bottomAnchor),
            tabStrip.leadingAnchor.constraint(equalTo: top.leadingAnchor),
            tabStrip.trailingAnchor.constraint(equalTo: top.trailingAnchor),
            tabHeight!,
            tools.topAnchor.constraint(equalTo: tabStrip.bottomAnchor),
            tools.leadingAnchor.constraint(equalTo: top.leadingAnchor),
            tools.trailingAnchor.constraint(equalTo: top.trailingAnchor),
            toolsHeight!,
            tools.bottomAnchor.constraint(equalTo: top.bottomAnchor),
        ])
        // left: back, pages, share · middle: the title (its menu) · right: undo, redo, add page, writing off, more
        let left = UIStackView(arrangedSubviews: [
            icon("chevron.left", "홈", #selector(closeTapped)),
            icon("square.grid.2x2", "페이지 목록", #selector(thumbsTapped)),
            icon("magnifyingglass", "검색", #selector(searchTapped)),
            exportButton(),
            icon("mic", "받아쓰기", #selector(micTapped)),
        ])
        ribbonRedundant = []
        let write = icon("pencil.slash", "쓰기 끄기", #selector(writeTapped))
        writeButton = write
        ribbonRedundant.append(write)
        let more = icon("ellipsis", "더 보기", #selector(noop))
        more.menu = UIMenu(title: "더 보기", children: [UIDeferredMenuElement.uncached { [weak self] done in done(self?.moreMenu() ?? []) }])
        more.showsMenuAsPrimaryAction = true
        status.textColor = UIColor(white: 0.85, alpha: 1)
        status.font = .systemFont(ofSize: 13)
        let right = UIStackView(arrangedSubviews: [status, icon("tray.and.arrow.down", "저장", #selector(saveTapped)),
                                                   icon("arrow.uturn.backward", "실행 취소", #selector(undoTapped)),
                                                   icon("arrow.uturn.forward", "다시 실행", #selector(redoTapped)),
                                                   bookmarkButton(), icon("doc.badge.plus", "페이지 추가", #selector(addPageTapped)), write, more])
        for r in [left, right] { r.axis = .horizontal; r.alignment = .center; r.spacing = 4; r.translatesAutoresizingMaskIntoConstraints = false; nav.addSubview(r) }
        var tc = UIButton.Configuration.plain()
        tc.title = titleText
        tc.baseForegroundColor = .white
        tc.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { a in var a = a; a.font = .systemFont(ofSize: 15, weight: .semibold); return a }
        tc.subtitleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { a in var a = a; a.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular); a.foregroundColor = UIColor(white: 0.8, alpha: 1); return a }
        tc.titleLineBreakMode = .byTruncatingMiddle
        tc.titleAlignment = .center
        titleButton.configuration = tc
        titleButton.translatesAutoresizingMaskIntoConstraints = false
        titleButton.titleLabel?.numberOfLines = 1
        titleButton.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] done in done(self?.moreMenu() ?? []) }])
        titleButton.showsMenuAsPrimaryAction = true
        nav.addSubview(titleButton)
        NSLayoutConstraint.activate([
            left.leadingAnchor.constraint(equalTo: nav.leadingAnchor), left.centerYAnchor.constraint(equalTo: nav.centerYAnchor),
            right.trailingAnchor.constraint(equalTo: nav.trailingAnchor), right.centerYAnchor.constraint(equalTo: nav.centerYAnchor),
            titleButton.centerXAnchor.constraint(equalTo: nav.centerXAnchor), titleButton.centerYAnchor.constraint(equalTo: nav.centerYAnchor),
            titleButton.leadingAnchor.constraint(greaterThanOrEqualTo: left.trailingAnchor, constant: 8),
            titleButton.trailingAnchor.constraint(lessThanOrEqualTo: right.leadingAnchor, constant: -8),
        ])
        // the tools, in GoodNotes' order: zoom window | pen, eraser, highlighter, shapes, lasso, text, text select, laser | colors, widths
        func toolConfig(_ symbol: String) -> UIButton.Configuration {
            var c = UIButton.Configuration.plain()
            c.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 22, weight: .regular))
            c.baseForegroundColor = .white
            c.background.cornerRadius = 8
            return c
        }
        zoomButton.configuration = toolConfig("rectangle.and.pencil.and.ellipsis")
        zoomButton.addTarget(self, action: #selector(zoomTapped), for: .touchUpInside)
        zoomButton.accessibilityLabel = "확대 쓰기 창"
        zoomButton.widthAnchor.constraint(equalToConstant: 50).isActive = true
        toolRow.addArrangedSubview(zoomButton)
        let zsep = UIView(); zsep.backgroundColor = UIColor(white: 0.4, alpha: 1)
        zsep.widthAnchor.constraint(equalToConstant: 1).isActive = true
        zsep.heightAnchor.constraint(equalToConstant: 26).isActive = true
        toolRow.addArrangedSubview(zsep)
        func addTool(_ t: Tool, _ symbol: String, _ label: String) {
            let b = UIButton(configuration: toolConfig(symbol), primaryAction: UIAction { [weak self] _ in self?.choose(t) })
            b.accessibilityLabel = label
            b.widthAnchor.constraint(equalToConstant: 50).isActive = true
            toolButtons[t] = b
            toolRow.addArrangedSubview(b)
        }
        addTool(.pen, "pencil.tip", "펜")
        addTool(.eraser, "eraser", "지우개")
        addTool(.marker, "highlighter", "형광펜")
        let shapes = UIButton(configuration: toolConfig("square.on.triangle"))
        shapes.accessibilityLabel = "도형"
        shapes.menu = UIMenu(title: "도형", children: [
            UIAction(title: "직선", image: UIImage(systemName: "line.diagonal")) { [weak self] _ in self?.insertShape(.line) },
            UIAction(title: "화살표", image: UIImage(systemName: "arrow.right")) { [weak self] _ in self?.insertShape(.arrow) },
            UIAction(title: "사각형", image: UIImage(systemName: "rectangle")) { [weak self] _ in self?.insertShape(.rect) },
            UIAction(title: "원", image: UIImage(systemName: "circle")) { [weak self] _ in self?.insertShape(.ellipse) },
            UIAction(title: "삼각형", image: UIImage(systemName: "triangle")) { [weak self] _ in self?.insertShape(.triangle) },
        ])
        shapes.showsMenuAsPrimaryAction = true
        shapes.widthAnchor.constraint(equalToConstant: 50).isActive = true
        toolRow.addArrangedSubview(shapes)
        addTool(.lasso, "lasso", "올가미")
        addTool(.text, "textbox", "글상자")
        addTool(.select, "character.cursor.ibeam", "글자 선택 (형광펜·밑줄·취소선)")
        addTool(.laser, "dot.radiowaves.left.and.right", "레이저 포인터")
        let sep = UIView(); sep.backgroundColor = UIColor(white: 0.4, alpha: 1)
        sep.widthAnchor.constraint(equalToConstant: 1).isActive = true
        sep.heightAnchor.constraint(equalToConstant: 26).isActive = true
        let row = UIStackView(arrangedSubviews: [toolRow, sep, optionRow])
        for r in [toolRow, optionRow, row] { r.axis = .horizontal; r.alignment = .center; r.spacing = 10 }
        row.spacing = 16
        row.translatesAutoresizingMaskIntoConstraints = false
        tools.addSubview(row)
        NSLayoutConstraint.activate([row.centerXAnchor.constraint(equalTo: tools.centerXAnchor), row.centerYAnchor.constraint(equalTo: tools.centerYAnchor),
                                     row.leadingAnchor.constraint(greaterThanOrEqualTo: tools.leadingAnchor, constant: 8)])
    }

    /// the chosen tool's colors and widths beside the tools (as GoodNotes shows them)
    private func buildOptions() {
        for v in optionRow.arrangedSubviews { optionRow.removeArrangedSubview(v); v.removeFromSuperview() }
        if tool == .select {
            // the selected text marked as the editor marks it: real text markup other PDF apps show too
            let has = pdfView.currentSelection.map { !($0.string ?? "").isEmpty } ?? false
            let hint = UILabel()
            hint.text = has ? "" : "손가락이나 펜슬로 글자를 선택하세요"
            hint.textColor = UIColor(white: 0.8, alpha: 1); hint.font = .systemFont(ofSize: 14)
            if !has { optionRow.addArrangedSubview(hint); return }
            for (title, kind, color) in [("형광펜", PDFAnnotationSubtype.highlight, UIColor(red: 1, green: 0.85, blue: 0.2, alpha: 0.5)),
                                         ("밑줄", .underline, UIColor(red: 0.16, green: 0.42, blue: 1, alpha: 1)),
                                         ("취소선", .strikeOut, UIColor(red: 0.86, green: 0.22, blue: 0.18, alpha: 1))] {
                var c = UIButton.Configuration.filled()
                c.title = title
                c.baseBackgroundColor = UIColor(white: 1, alpha: 0.15)
                c.baseForegroundColor = .white
                optionRow.addArrangedSubview(UIButton(configuration: c, primaryAction: UIAction { [weak self] _ in self?.markSelection(kind, color) }))
            }
            var c = UIButton.Configuration.plain()
            c.title = "복사"; c.baseForegroundColor = .white
            optionRow.addArrangedSubview(UIButton(configuration: c, primaryAction: UIAction { [weak self] _ in
                UIPasteboard.general.string = self?.pdfView.currentSelection?.string
                self?.pdfView.clearSelection()
            }))
            return
        }
        if tool == .text {
            let hint = UILabel()
            hint.text = "글을 넣을 곳을 탭하세요"
            hint.textColor = UIColor(white: 0.8, alpha: 1); hint.font = .systemFont(ofSize: 14)
            optionRow.addArrangedSubview(hint)
        }
        guard tool == .pen || tool == .marker || tool == .text else { return }
        let colors = tool == .marker ? markerColors : penColors
        let current = tool == .marker ? markerColor : penColor
        for col in colors {
            let b = UIButton(primaryAction: UIAction { [weak self] _ in
                guard let self else { return }
                if self.tool == .marker { self.markerColor = col } else { self.penColor = col }
                self.applyTool()
            })
            b.backgroundColor = col
            b.layer.cornerRadius = 13
            b.layer.borderWidth = col.isEqual(current) ? 3 : 1
            b.layer.borderColor = col.isEqual(current) ? UIColor.white.cgColor : UIColor(white: 0.5, alpha: 1).cgColor
            b.widthAnchor.constraint(equalToConstant: 26).isActive = true
            b.heightAnchor.constraint(equalToConstant: 26).isActive = true
            optionRow.addArrangedSubview(b)
        }
        var plus = UIButton.Configuration.plain()
        plus.image = UIImage(systemName: "plus.circle", withConfiguration: UIImage.SymbolConfiguration(pointSize: 24, weight: .regular))
        plus.baseForegroundColor = .systemBlue
        let plusButton = UIButton(configuration: plus, primaryAction: UIAction { [weak self] _ in
            guard let self else { return }
            let picker = UIColorPickerViewController()
            picker.selectedColor = self.tool == .marker ? self.markerColor : self.penColor
            picker.supportsAlpha = false
            picker.delegate = self
            self.present(picker, animated: true)
        })
        optionRow.addArrangedSubview(plusButton)
        if tool == .text { return } // a text box takes the pen's color; its size is the text's
        let widths: [CGFloat] = tool == .pen ? [1, 2, 4] : [8, 14, 22]
        let now = tool == .pen ? penWidth : markerWidth
        for (n, w) in widths.enumerated() {
            var c = UIButton.Configuration.plain()
            c.background.cornerRadius = 8
            c.background.backgroundColor = w == now ? UIColor(white: 1, alpha: 0.18) : .clear
            let b = UIButton(configuration: c, primaryAction: UIAction { [weak self] _ in
                guard let self else { return }
                if self.tool == .pen { self.penWidth = w } else { self.markerWidth = w }
                self.applyTool()
            })
            let bar = UIView(); bar.backgroundColor = .white; bar.isUserInteractionEnabled = false
            bar.layer.cornerRadius = CGFloat(2 + n * 2) / 2
            bar.translatesAutoresizingMaskIntoConstraints = false
            b.addSubview(bar)
            NSLayoutConstraint.activate([bar.centerXAnchor.constraint(equalTo: b.centerXAnchor), bar.centerYAnchor.constraint(equalTo: b.centerYAnchor),
                                         bar.widthAnchor.constraint(equalToConstant: 22), bar.heightAnchor.constraint(equalToConstant: CGFloat(2 + n * 2))])
            b.widthAnchor.constraint(equalToConstant: 38).isActive = true
            b.heightAnchor.constraint(equalToConstant: 34).isActive = true
            optionRow.addArrangedSubview(b)
        }
    }

    // MARK: the 이음오피스 ribbon drives this screen (HANDOFF-PDF §9; its buttons are mapped in shim/runtime/native-host.ts)

    /// the ribbon is shown above this screen: its tools replace the second bar here, its AI buttons the ✨
    func setRibbonHosted(_ on: Bool) {
        ribbonHosted = on
        toolsHeight?.constant = on ? 0 : 54
        toolsBar.isHidden = on
        for v in ribbonRedundant { v.isHidden = on }
        if on { startWatching() } else { stopWatching() }
        view.layoutIfNeeded()
        reportState()
    }

    private func toolName() -> String {
        switch tool {
        case .pen: return "pen"
        case .eraser: return "eraser"
        case .marker: return "marker"
        case .lasso: return "lasso"
        case .select: return "select"
        case .text: return "text"
        case .laser: return "laser"
        }
    }

    /// what the ribbon shows as pressed: the tool, its color and width, the page, undo/redo, unsaved
    func reportState() {
        guard embedded, ribbonHosted else { return }
        let col = tool == .marker ? markerColor : penColor
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        col.getRed(&r, green: &g, blue: &b, alpha: &a)
        let page = pdfView.currentPage.map { doc.index(for: $0) + 1 } ?? 1
        let um = activeCanvas()?.undoManager
        // the ribbon's widths are the pen's 1 · 2 · 4; the highlighter's 8 · 14 · 22 are told as the same three steps
        let width: Double = tool == .marker ? (markerWidth <= 8 ? 1 : markerWidth <= 14 ? 2 : 4) : Double(penWidth)
        AEPdfNative.post(["type": "ae-native-pdf", "action": "state", "id": hostId, "tool": toolName(), "writing": writing,
                          "color": [Double(r), Double(g), Double(b)], "width": width,
                          "page": page, "pages": doc.pageCount, "canUndo": (um?.canUndo ?? false) || !ownUndo.isEmpty, "canRedo": (um?.canRedo ?? false) || !ownRedo.isEmpty, "dirty": dirty])
    }

    /// a ribbon button pressed in the tab: {cmd:'tool'|'text'|'stop'|'color'|'width'|'mark'|'save'|'undo'|'redo', …}
    func ribbon(_ cmd: String, _ m: [String: Any]) {
        switch cmd {
        case "tool":
            switch m["tool"] as? String {
            case "pen": choose(.pen)
            case "marker": choose(.marker)
            case "eraser": choose(.eraser)
            case "lasso": choose(.lasso)
            case "select": choose(.select)
            case "text": choose(.text)
            default: break
            }
        case "text": choose(.text)
        case "stop": writeTapped()
        case "color":
            guard let v = (m["rgb"] as? [NSNumber])?.map({ $0.doubleValue }), v.count == 3 else { break }
            let k: Double = v.contains(where: { $0 > 1 }) ? 255 : 1
            let c = UIColor(red: CGFloat(v[0] / k), green: CGFloat(v[1] / k), blue: CGFloat(v[2] / k), alpha: 1)
            if tool == .marker { markerColor = c } else {
                penColor = c
                // as in GoodNotes: a color picked while another tool is out means "write with it"
                if tool == .eraser || tool == .lasso || tool == .select { tool = .pen }
            }
            writing = true
            applyTool()
        case "width":
            guard let w = (m["w"] as? NSNumber)?.doubleValue else { break }
            if tool == .marker { markerWidth = w <= 1 ? 8 : w <= 2 ? 14 : 22 } else { penWidth = CGFloat(w); if tool != .pen { tool = .pen } }
            writing = true
            applyTool()
        case "mark":
            // with text selected the markup goes on it; with none the highlighter is a pen, the others ask for a selection
            let kind = (m["kind"] as? String) ?? "highlight"
            let hasSelection = pdfView.currentSelection.map { !($0.string ?? "").isEmpty } ?? false
            let red = UIColor(red: 0.86, green: 0.22, blue: 0.18, alpha: 1)
            switch kind {
            case "underline": if hasSelection { markSelection(.underline, UIColor(red: 0.16, green: 0.42, blue: 1, alpha: 1)) } else { choose(.select) }
            // PDFKit has no squiggly subtype: a red underline stands in for the ribbon's 물결 밑줄
            case "squiggly": if hasSelection { markSelection(.underline, red) } else { choose(.select) }
            case "strikeout": if hasSelection { markSelection(.strikeOut, red) } else { choose(.select) }
            default: if hasSelection { markSelection(.highlight, UIColor(red: 1, green: 0.85, blue: 0.2, alpha: 0.5)) } else { choose(.marker) }
            }
        case "rotate":
            if let p = pdfView.currentPage { rotate(p, (m["deg"] as? NSNumber)?.intValue ?? 90) }
        case "rotateAll":
            let deg = (m["deg"] as? NSNumber)?.intValue ?? 90
            for n in 0..<doc.pageCount { if let p = doc.page(at: n) { rotate(p, deg) } }
        case "deletePage":
            if let p = pdfView.currentPage { deletePage(p) }
        case "addPage": addPageTapped()
        case "importPdf": importPdf()
        case "find": searchTapped()
        case "outline": showOutline()
        case "forms": showForms()
        case "formNext": focusField(1)
        case "formPrev": focusField(-1)
        case "sign": signTapped()
        case "organize": showOrganizer()
        case "thumbs": thumbsTapped()
        case "zoom":
            pdfView.autoScales = false
            if ((m["by"] as? NSNumber)?.intValue ?? 1) > 0 { pdfView.zoomIn(nil) } else { pdfView.zoomOut(nil) }
        case "fit":
            if (m["mode"] as? String) == "page", let p = pdfView.currentPage {
                var b = box(p)
                if p.rotation % 180 != 0 { b = CGRect(x: 0, y: 0, width: b.height, height: b.width) }
                let avail = pdfView.bounds.insetBy(dx: 16, dy: 16)
                if b.width > 0, b.height > 0 {
                    pdfView.autoScales = false
                    pdfView.scaleFactor = max(pdfView.minScaleFactor, min(pdfView.maxScaleFactor, min(avail.width / b.width, avail.height / b.height)))
                    pdfView.go(to: p)
                }
            } else { pdfView.autoScales = true }
        case "save": save { _ in }
        case "undo": undoTapped()
        case "redo": redoTapped()
        default: break
        }
        reportState()
    }

    // MARK: the file changed under the screen (a web command saved it): read it again (HANDOFF-PDF §9.4)

    private var saving = false
    private var stamp: (Int, Date)?
    private var watchTimer: Timer?

    private func fileStamp() -> (Int, Date)? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: path), let size = (a[.size] as? NSNumber)?.intValue,
              let when = a[.modificationDate] as? Date else { return nil }
        return (size, when)
    }

    /// the ribbon is up: the editor behind it may save this file (AI, convert, edit text, forms…)
    private func startWatching() {
        stamp = fileStamp()
        watchTimer?.invalidate()
        watchTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in self?.checkFile() }
    }

    private func stopWatching() { watchTimer?.invalidate(); watchTimer = nil }

    private func checkFile() {
        guard !saving, !dirty, let now = fileStamp() else { return } // unsaved work here wins until it is saved
        if let s = stamp, s.0 == now.0, s.1 == now.1 { return }
        stamp = now
        reloadDocument()
    }

    /// the document read again from the file: same page and zoom, the ink taken from the new file when its pages show
    private func reloadDocument() {
        let t0 = CACurrentMediaTime()
        let url = URL(fileURLWithPath: path)
        let size = stamp?.0 ?? 0
        let fresh: PDFDocument?
        if size > 0 && size <= 400 * 1024 * 1024, let data = try? Data(contentsOf: url) { fresh = PDFDocument(data: data) } else { fresh = PDFDocument(url: url) }
        guard let next = fresh, !next.isLocked, next.pageCount > 0 else { return }
        let pageIndex = pdfView.currentPage.map { doc.index(for: $0) } ?? 0
        let scale = pdfView.scaleFactor, auto = pdfView.autoScales
        canvases.removeAll(); drawings.removeAll(); taken.removeAll(); inkChanged.removeAll(); canvasPage.removeAll(); settled.removeAll(); hiddenInk.removeAll(); importedViews.removeAll(); ownInkModel.removeAll(); ownInkEdited.removeAll(); hiddenText.removeAll(); ownTexts.removeAll(); ownParsed.removeAll(); deletedTexts.removeAll()
        structural = false
        bakeRotations(next)
        doc = next
        pdfView.document = next
        if !auto { pdfView.scaleFactor = scale }
        if let p = next.page(at: min(pageIndex, next.pageCount - 1)) { pdfView.go(to: p) }
        pageChanged()
        AEPdfNative.note("필기 화면 다시 읽기: \(next.pageCount)쪽, \(Int((CACurrentMediaTime() - t0) * 1000)) ms")
    }

    /// the tab asks for the screen's work to be in the file before the editor runs a command
    func flushForWeb() {
        save { [weak self] ok in
            guard let self else { return }
            AEPdfNative.post(["type": "ae-native-pdf", "action": "flushed", "id": self.hostId, "ok": ok])
        }
    }

    private func choose(_ t: Tool) {
        tool = t
        if !writing { writeTapped() }
        applyTool()
    }

    private func currentPKTool() -> PKTool {
        switch tool {
        case .pen: return PKInkingTool(.pen, color: penColor, width: penWidth * 1.6)
        // the highlighter: a see-through pen (PencilKit's marker blends with what is under it, and on its own layer
        // over the page that came out a dark olive)
        case .marker: return PKInkingTool(.pen, color: markerColor.withAlphaComponent(0.4), width: markerWidth)
        case .eraser:
            // the eraser takes away what it passes over (GoodNotes' way); the vector eraser took a whole stroke
            if #available(iOS 16.4, *) { return PKEraserTool(.bitmap, width: eraserSize) }
            return PKEraserTool(.bitmap)
        case .lasso: return PKLassoTool()
        case .select, .text, .laser: return PKInkingTool(.pen, color: penColor, width: penWidth * 1.6)
        }
    }

    private func applyTool() {
        let t = currentPKTool()
        let ink = writing && inking
        for c in canvases.values { c.tool = t; c.isUserInteractionEnabled = ink; c.drawingPolicy = pencilOnly ? .pencilOnly : .anyInput }
        for er in ownEraser.values { configureEraser(er) }
        for mv in textMover.values { configureEraser(mv) }
        if tool == .lasso && writing {
            for c in canvases.values { if let page = canvasPage[ObjectIdentifier(c)] { canvasStrokesToOwn(c, page: page) } }
        }
        if takesInkNow {
            for (id, c) in canvases {
                guard let page = canvasPage[ObjectIdentifier(c)], !taken.contains(id) else { continue }
                var d = c.drawing
                d.strokes = takeInk(of: page).strokes + d.strokes
                c.drawing = d
                importedViews[ObjectIdentifier(c)]?.removeFromSuperview()
                importedViews[ObjectIdentifier(c)] = nil
                hiddenInk[id] = nil
            }
        }
        pdfView.isInMarkupMode = ink // off: text can be selected
        textTap.isEnabled = writing && tool == .text
        laser.isHidden = tool != .laser
        zoomView?.canvas.tool = (tool == .marker) ? currentPKTool() : PKInkingTool(.pen, color: penColor, width: penWidth * 1.6)
        zoomView?.eraserOn = writing && tool == .eraser
        zoomView?.eraserSize = eraserSize
        zoomView?.canvas.isUserInteractionEnabled = !(writing && tool == .eraser) // the eraser works on the page's strokes by a gesture of its own
        zoomView?.canvas.drawingPolicy = pencilOnly ? .pencilOnly : .anyInput
        zoomButton.configuration?.background.backgroundColor = zoomView != nil ? UIColor(white: 1, alpha: 0.2) : .clear
        for (k, b) in toolButtons {
            b.configuration?.background.backgroundColor = (k == tool && writing) ? UIColor(white: 1, alpha: 0.2) : .clear
            if k == .pen { b.configuration?.baseForegroundColor = penColor == .black ? .white : penColor }
            if k == .marker { b.configuration?.baseForegroundColor = markerColor }
        }
        writeButton?.configuration?.baseForegroundColor = writing ? UIColor.systemBlue : UIColor.systemRed
        buildOptions()
        reportState()
    }

    @objc private func micTapped() { toggleListening() }

    // MARK: 확대 쓰기 창 (zoom window)

    @objc private func zoomTapped() {
        if zoomView != nil { closeZoom(); return }
        guard let page = pdfView.currentPage else { return }
        if !writing { writing = true }
        if tool != .pen && tool != .marker { tool = .pen }
        let z = ZoomWritingView()
        z.translatesAutoresizingMaskIntoConstraints = false
        zoomHeight = z.heightAnchor.constraint(equalToConstant: zoomHeight?.constant ?? 330)
        zoomPage = page
        z.pageBox = { [weak self] in
            guard let self, let p = self.zoomPage else { return .zero }
            return self.box(p)
        }
        z.inkProvider = { [weak self] in
            guard let self, let p = self.zoomPage else { return PKDrawing() }
            return self.canvases[ObjectIdentifier(p)]?.drawing ?? self.drawings[ObjectIdentifier(p)] ?? PKDrawing()
        }
        z.ownProvider = { [weak self] in
            guard let self, let p = self.zoomPage else { return ([], []) }
            let id = ObjectIdentifier(p)
            return (self.ownInkModel[id] ?? [], self.ownTexts[id] ?? [])
        }
        z.commit = { [weak self] strokes in if let self, let p = self.zoomPage { self.appendStrokes(strokes, to: p) } }
        z.windowChanged = { [weak self] r in
            guard let self, let p = self.zoomPage else { return }
            if let c = self.canvases[ObjectIdentifier(p)] {
                if self.zoomFrame.superview !== c { self.zoomFrame.removeFromSuperview(); c.addSubview(self.zoomFrame) }
                self.zoomFrame.frame = r
                self.placeZoomHandle()
            } else { self.zoomFrame.removeFromSuperview() }
        }
        z.onClose = { [weak self] in self?.closeZoom() }
        z.onErase = { [weak self] p, reach in
            guard let self, let pg = self.zoomPage, let c = self.canvases[ObjectIdentifier(pg)], let v = self.importedViews[ObjectIdentifier(c)] else { return }
            self.eraseOwn(at: p, reach: reach, view: v, page: pg, canvasToo: true)
            self.zoomView?.refresh()
        }
        view.addSubview(z)
        NSLayoutConstraint.activate([
            z.leadingAnchor.constraint(equalTo: view.leadingAnchor), z.trailingAnchor.constraint(equalTo: view.trailingAnchor), zoomHeight,
        ])
        zoomView = z
        dockZoom(onTop: zoomOnTop)
        z.onResize = { [weak self] dy, state in
            guard let self else { return }
            if state == .began { self.zoomHeightStart = self.zoomHeight.constant }
            let maxH = max(240, self.view.bounds.height * 0.65)
            // on the bottom the strip grows when the grip goes up, on the top when it goes down
            self.zoomHeight.constant = min(maxH, max(200, self.zoomHeightStart + (self.zoomOnTop ? dy : -dy)))
            self.view.layoutIfNeeded()
        }
        z.onMove = { [weak self] in self?.dockZoom(onTop: !(self?.zoomOnTop ?? false)) }
        view.layoutIfNeeded()
        z.start(on: page)
        applyTool()
    }

    /// the zoom strip under the page (the page's bottom edge on its top) or over it (under the bar of tools, the page's top edge on its bottom)
    private func dockZoom(onTop: Bool) {
        guard let z = zoomView else { return }
        zoomOnTop = onTop
        zoomEdge?.isActive = false
        pdfBottom.isActive = false
        pdfTop.isActive = false
        if onTop {
            zoomEdge = z.topAnchor.constraint(equalTo: top.bottomAnchor)
            pdfTop = pdfView.topAnchor.constraint(equalTo: z.bottomAnchor)
            pdfBottom = pdfView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        } else {
            zoomEdge = z.bottomAnchor.constraint(equalTo: view.bottomAnchor)
            pdfTop = pdfView.topAnchor.constraint(equalTo: top.bottomAnchor)
            pdfBottom = pdfView.bottomAnchor.constraint(equalTo: z.topAnchor)
        }
        zoomEdge?.isActive = true
        pdfTop.isActive = true
        pdfBottom.isActive = true
        z.setDockedOnTop(onTop)
        view.layoutIfNeeded()
    }

    /// the handle stays the same size on the screen whatever the page's zoom
    private func placeZoomHandle() {
        let side = 34 / max(0.2, pdfView.scaleFactor)
        zoomHandle.bounds = CGRect(x: 0, y: 0, width: side, height: side)
        zoomHandle.layer.cornerRadius = side / 6
        zoomHandle.center = CGPoint(x: zoomFrame.bounds.maxX - side / 2, y: zoomFrame.bounds.maxY - side / 2)
        zoomFrame.bringSubviewToFront(zoomHandle)
    }

    @objc private func zoomFrameDragged(_ g: UIPanGestureRecognizer) {
        guard let z = zoomView, let host = zoomFrame.superview else { return }
        let t = g.translation(in: host)
        switch g.state {
        case .began: zoomRectStart = z.zoomRect; z.beginManualAdjust(); pdfScroll?.isScrollEnabled = false
        case .changed: z.move(to: zoomRectStart.offsetBy(dx: t.x, dy: t.y))
        default: pdfScroll?.isScrollEnabled = true
        }
    }

    @objc private func zoomFrameResized(_ g: UIPanGestureRecognizer) {
        guard let z = zoomView, let host = zoomFrame.superview else { return }
        let t = g.translation(in: host)
        switch g.state {
        case .began: zoomRectStart = z.zoomRect; z.beginManualAdjust(); pdfScroll?.isScrollEnabled = false
        case .changed: z.resizeFrame(width: zoomRectStart.width + t.x)
        default: pdfScroll?.isScrollEnabled = true
        }
    }

    private func closeZoom() {
        zoomFrame.removeFromSuperview()
        zoomView?.removeFromSuperview()
        zoomView = nil; zoomPage = nil
        zoomEdge?.isActive = false
        pdfBottom.isActive = false
        pdfTop.isActive = false
        pdfTop = pdfView.topAnchor.constraint(equalTo: top.bottomAnchor)
        pdfBottom = pdfView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        pdfTop.isActive = true
        pdfBottom.isActive = true
        applyTool()
    }

    /// strokes added to a page's ink (as if drawn there)
    private func appendStrokes(_ strokes: [PKStroke], to page: PDFPage) {
        let id = ObjectIdentifier(page)
        if let c = canvases[id] {
            var d = c.drawing
            d.strokes.append(contentsOf: strokes)
            c.drawing = d
            settled.insert(ObjectIdentifier(c))
            inkDirty(c)
            scheduleConvert()
        } else {
            var d = drawings[id] ?? takeInk(of: page)
            d.strokes.append(contentsOf: strokes)
            drawings[id] = d
            inkChanged.insert(id)
            markDirty(structural: false)
        }
    }

    // MARK: shapes (a drawn shape in the pen's color, in the middle of the page; the lasso then moves and sizes it)

    private enum Shape { case line, arrow, rect, ellipse, triangle }

    private func insertShape(_ shape: Shape) {
        guard let page = pdfView.currentPage else { return }
        let b = box(page)
        let w = min(240, b.width * 0.4), h = w * 0.7
        let c = CGPoint(x: b.width / 2, y: b.height / 2)
        let l = CGPoint(x: c.x - w / 2, y: c.y), r = CGPoint(x: c.x + w / 2, y: c.y)
        var corners: [CGPoint]
        switch shape {
        case .line: corners = [l, r]
        case .arrow: corners = [l, r, CGPoint(x: r.x - 18, y: r.y - 12), r, CGPoint(x: r.x - 18, y: r.y + 12)]
        case .rect:
            let a = CGPoint(x: c.x - w / 2, y: c.y - h / 2), z = CGPoint(x: c.x + w / 2, y: c.y + h / 2)
            corners = [a, CGPoint(x: z.x, y: a.y), z, CGPoint(x: a.x, y: z.y), a]
        case .triangle:
            let top = CGPoint(x: c.x, y: c.y - h / 2), bl = CGPoint(x: c.x - w / 2, y: c.y + h / 2), br = CGPoint(x: c.x + w / 2, y: c.y + h / 2)
            corners = [top, br, bl, top]
        case .ellipse:
            corners = (0...64).map { k in
                let t = Double(k) / 64 * 2 * .pi
                return CGPoint(x: c.x + CGFloat(cos(t)) * w / 2, y: c.y + CGFloat(sin(t)) * h / 2)
            }
        }
        // many close points keep straight sides straight
        var pts: [CGPoint] = []
        for (n, q) in corners.enumerated() {
            guard n > 0 else { pts.append(q); continue }
            let p = corners[n - 1]
            let steps = max(1, Int(hypot(q.x - p.x, q.y - p.y) / 3))
            for k in 1...steps { let t = CGFloat(k) / CGFloat(steps); pts.append(CGPoint(x: p.x + (q.x - p.x) * t, y: p.y + (q.y - p.y) * t)) }
        }
        let width = max(1, penWidth * 1.6)
        let points = pts.enumerated().map { (n, q) in
            PKStrokePoint(location: q, timeOffset: TimeInterval(n) * 0.01, size: CGSize(width: width, height: width), opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
        }
        let stroke = PKStroke(ink: PKInk(.pen, color: penColor), path: PKStrokePath(controlPoints: points, creationDate: Date()))
        appendStrokes([stroke], to: page)
        choose(.lasso)
    }

    // MARK: a color picked with the + button

    func colorPickerViewController(_ viewController: UIColorPickerViewController, didSelect color: UIColor, continuously: Bool) {
        if tool == .marker {
            markerColor = color.withAlphaComponent(1)
            if !continuously, !markerColors.contains(where: { $0.isEqual(markerColor) }) { markerColors.insert(markerColor, at: 0); markerColors.removeLast() }
        } else {
            penColor = color
            if tool == .eraser || tool == .lasso || tool == .select || tool == .laser { tool = .pen }
            if !continuously, !penColors.contains(where: { $0.isEqual(color) }) { penColors.insert(color, at: 0); penColors.removeLast() }
        }
        writing = true
        applyTool()
    }

    @objc private func noop() {}

    @objc private func pageChanged() {
        guard let page = pdfView.currentPage else { return }
        let i = doc.index(for: page)
        titleButton.configuration?.subtitle = "\(i + 1) / \(doc.pageCount)"
        if let z = zoomView, zoomPage !== page { zoomFrame.removeFromSuperview(); zoomPage = page; z.start(on: page) }
        reportState()
    }

    @objc private func writeTapped() {
        writing.toggle()
        applyTool()
    }

    @objc private func thumbsTapped() {
        guard let w = thumbsWidth else { return }
        let open = w.constant == 0
        w.constant = open ? 120 : 0
        if open { thumbs.isHidden = false }
        UIView.animate(withDuration: 0.2, animations: { self.view.layoutIfNeeded() }) { _ in if !open { self.thumbs.isHidden = true } }
    }

    @objc private func undoTapped() { if !undoOwn() { activeCanvas()?.undoManager?.undo() }; reportState() }
    @objc private func redoTapped() { if !redoOwn() { activeCanvas()?.undoManager?.redo() }; reportState() }

    private func activeCanvas() -> PKCanvasView? {
        guard let page = pdfView.currentPage else { return canvases.values.first }
        return canvases[ObjectIdentifier(page)] ?? canvases.values.first
    }

    // MARK: 더 보기 (GoodNotes' menu: the page, then the settings, then the document)

    /// the ⋯ menu as GoodNotes has it: the page's items (copy, rotate, add to outline, go to, erase, trash), then the settings (scroll direction,
    /// no stylus and palm, document edit); what GoodNotes does not have here comes last, in a menu of its own
    private func moreMenu() -> [UIMenuElement] {
        guard let page = pdfView.currentPage else { return [] }
        let i = doc.index(for: page)
        let pageItems = UIMenu(title: "페이지 \(i + 1)", options: .displayInline, children: [
            UIAction(title: "페이지 복사", image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in self?.duplicatePage(page) },
            UIMenu(title: "페이지 회전", image: UIImage(systemName: "rotate.right"), children: [
                UIAction(title: "오른쪽으로 90°", image: UIImage(systemName: "rotate.right")) { [weak self] _ in self?.rotate(page, 90) },
                UIAction(title: "왼쪽으로 90°", image: UIImage(systemName: "rotate.left")) { [weak self] _ in self?.rotate(page, -90) },
                UIAction(title: "180°", image: UIImage(systemName: "arrow.triangle.2.circlepath")) { [weak self] _ in self?.rotate(page, 180) },
            ]),
            UIAction(title: "개요에 페이지 추가", image: UIImage(systemName: "list.bullet.indent")) { [weak self] _ in self?.addBookmark() },
            UIAction(title: "페이지로 이동", subtitle: "(1 – \(doc.pageCount))", image: UIImage(systemName: "arrow.right.doc.on.clipboard")) { [weak self] _ in self?.askGoTo() },
            UIAction(title: "페이지 지우기", image: UIImage(systemName: "xmark.circle.fill"), attributes: .destructive) { [weak self] _ in self?.deletePage(page) },
            UIAction(title: "페이지를 휴지통으로 이동하기", image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in self?.deletePage(page) },
        ])
        let settings = UIMenu(title: "설정", options: .displayInline, children: [
            UIMenu(title: "스크롤 방향", subtitle: pdfView.displayDirection == .vertical ? "수직" : "수평", image: UIImage(systemName: "arrow.up.and.down.and.arrow.left.and.right"), children: [
                UIAction(title: "수직", state: pdfView.displayDirection == .vertical ? .on : .off) { [weak self] _ in self?.setDirection(.vertical) },
                UIAction(title: "수평", state: pdfView.displayDirection == .horizontal ? .on : .off) { [weak self] _ in self?.setDirection(.horizontal) },
            ]),
            UIAction(title: "스타일러스 및 손바닥 인식 방지", image: UIImage(systemName: "applepencil"), state: pencilOnly ? .on : .off) { [weak self] _ in
                guard let self else { return }
                self.pencilOnly.toggle(); self.applyTool()
            },
            UIAction(title: "문서 편집", image: UIImage(systemName: "slider.horizontal.3")) { [weak self] _ in self?.showOrganizer() },
        ])
        let more = UIMenu(title: "그 밖의 도구", image: UIImage(systemName: "ellipsis.circle"), children: [
            UIAction(title: "목차", image: UIImage(systemName: "list.bullet.indent")) { [weak self] _ in self?.showOutline() },
            UIAction(title: "양식 칸 채우기", image: UIImage(systemName: "list.bullet.rectangle")) { [weak self] _ in self?.showForms() },
            UIAction(title: "서명", image: UIImage(systemName: "signature")) { [weak self] _ in self?.signTapped() },
            UIAction(title: "페이지를 앞으로 옮기기", image: UIImage(systemName: "arrow.up.doc"), attributes: i == 0 ? .disabled : []) { [weak self] _ in self?.movePage(page, -1) },
            UIAction(title: "페이지를 뒤로 옮기기", image: UIImage(systemName: "arrow.down.doc"), attributes: i + 1 >= doc.pageCount ? .disabled : []) { [weak self] _ in self?.movePage(page, 1) },
            UIAction(title: "다른 PDF 가져오기 (이 페이지 뒤)", image: UIImage(systemName: "doc.badge.arrow.up")) { [weak self] _ in self?.importPdf() },
        ])
        let diag = UIMenu(title: "", options: .displayInline, children: [
            UIAction(title: "진단 (성능·상태)", image: UIImage(systemName: "stethoscope")) { [weak self] _ in self?.showDiagnostics() },
        ])
        return [pageItems, settings, more, diag]
    }

    /// what the page and the file are like now, and how long drawing and saving took: for finding what is slow
    private func showDiagnostics() {
        var lines: [String] = []
        var rotated = 0, inkPages = 0, inkTotal = 0
        for n in 0..<doc.pageCount {
            guard let p = doc.page(at: n) else { continue }
            if p.rotation % 360 != 0 { rotated += 1 }
            let k = p.annotations.filter { ($0.type ?? "").lowercased().contains("ink") }.count
            if k > 0 { inkPages += 1; inkTotal += k }
        }
        if let page = pdfView.currentPage {
            let id = ObjectIdentifier(page)
            lines.append("현재 \(doc.index(for: page) + 1)쪽: 가져온 획 \(ownInkModel[id]?.count ?? 0), 새 획 \(canvases[id]?.drawing.strokes.count ?? drawings[id]?.strokes.count ?? 0), 글상자 \(ownTexts[id]?.count ?? 0), 회전 \(page.rotation)°")
        }
        lines.append("문서: \(doc.pageCount)쪽, 필기 있는 쪽 \(inkPages), 필기 주석 \(inkTotal)개, 돌아간 쪽 \(rotated)")
        lines.append("마지막 그리기 \(String(format: "%.1f", Perf.lastDrawMs)) ms, 가장 오래 \(String(format: "%.1f", Perf.maxDrawMs)) ms")
        lines.append(Perf.lastSaveMs > 0 ? "마지막 저장 \(Int(Perf.lastSaveMs)) ms, 파일 \(ByteCountFormatter.string(fromByteCount: Int64(Perf.lastSaveBytes), countStyle: .file))" : "저장한 적 없음")
        lines.append("확대 \(String(format: "%.2f", pdfView.scaleFactor))배, 도구 \(tool), 펜슬 전용 \(pencilOnly ? "예" : "아니오")")
        lines.append("빌드 \(ImportModel.buildTag)")
        let a = UIAlertController(title: "진단", message: lines.joined(separator: "\n"), preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "복사", style: .default) { _ in UIPasteboard.general.string = lines.joined(separator: "\n") })
        a.addAction(UIAlertAction(title: "닫기", style: .cancel))
        present(a, animated: true)
    }

    private func setDirection(_ d: PDFDisplayDirection) {
        let page = pdfView.currentPage
        pdfView.displayDirection = d
        pdfView.usePageViewController(d == .horizontal) // 가로: one page at a time, swiped like a book
        if let page { pdfView.go(to: page) }
    }

    private func askGoTo() {
        let a = UIAlertController(title: "페이지로 이동", message: "1 – \(doc.pageCount)", preferredStyle: .alert)
        a.addTextField { $0.keyboardType = .numberPad }
        a.addAction(UIAlertAction(title: "취소", style: .cancel))
        a.addAction(UIAlertAction(title: "이동", style: .default) { [weak self, weak a] _ in
            guard let self, let n = Int(a?.textFields?.first?.text ?? ""), let p = self.doc.page(at: max(0, min(self.doc.pageCount - 1, n - 1))) else { return }
            self.pdfView.go(to: p)
        })
        present(a, animated: true)
    }

    @objc private func addPageTapped() {
        guard let cur = pdfView.currentPage else { return }
        let i = doc.index(for: cur)
        let blank = PDFPage()
        blank.setBounds(cur.bounds(for: .mediaBox), for: .mediaBox)
        doc.insert(blank, at: i + 1)
        markDirty()
        pdfView.go(to: blank)
        pageChanged()
    }

    private func duplicatePage(_ page: PDFPage) {
        flushCanvases()
        guard let copy = page.copy() as? PDFPage else { return }
        doc.insert(copy, at: doc.index(for: page) + 1)
        // the copy has the page's own content; its ink (in the canvas) goes with it
        let id = ObjectIdentifier(page)
        if let d = drawings[id] { drawings[ObjectIdentifier(copy)] = d; taken.insert(ObjectIdentifier(copy)) }
        markDirty()
        pdfView.go(to: copy)
        pageChanged()
    }

    private func deletePage(_ page: PDFPage) {
        guard doc.pageCount > 1 else { return }
        let a = UIAlertController(title: "페이지를 지울까요?", message: "저장하면 파일에서도 지워집니다.", preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "취소", style: .cancel))
        a.addAction(UIAlertAction(title: "지우기", style: .destructive) { [weak self] _ in self?.removePageNow(page) })
        present(a, animated: true)
    }

    func removePageNow(_ page: PDFPage) {
        guard doc.pageCount > 1 else { return }
        let id = ObjectIdentifier(page)
        drawings[id] = nil; taken.remove(id); canvases[id] = nil
        doc.removePage(at: doc.index(for: page))
        markDirty()
        pageChanged()
    }

    /// a turned page: its ink goes back onto the page as annotations first (the canvas follows the page unturned)
    private func rotate(_ page: PDFPage, _ deg: Int) {
        flushCanvases()
        let id = ObjectIdentifier(page)
        if taken.contains(id), let d = drawings[id] { _ = writeInk(d, to: page) }
        drawings[id] = nil; taken.remove(id)
        page.rotation = ((page.rotation + deg) % 360 + 360) % 360
        let np = bakeRotation(page, in: doc)
        if zoomPage === page { zoomPage = np }
        markDirty()
        pdfView.layoutDocumentView()
    }

    /// a turned page drawn again as it is shown (turned by 0), with its pen strokes and text boxes carried over: the canvas, the text boxes
    /// and the zoom window all work on the page as shown
    @discardableResult
    private func bakeRotation(_ page: PDFPage, in doc: PDFDocument) -> PDFPage {
        let rot = ((page.rotation % 360) + 360) % 360
        guard rot != 0, let np = GoodNotesConverter.independentCopy(of: page) else { return page }
        let b = page.bounds(for: .cropBox)
        let W = b.width, H = b.height
        let nb = np.bounds(for: .cropBox)
        // a point of the unturned page (from its crop box's corner, y up) → the page as shown (y down)
        func shown(_ u: CGFloat, _ v: CGFloat) -> CGPoint {
            switch rot {
            case 90: return CGPoint(x: v, y: u)
            case 180: return CGPoint(x: W - u, y: v)
            default: return CGPoint(x: H - v, y: W - u)
            }
        }
        for it in inkItems(of: page) {
            let pts = it.points.map { shown($0.x, H - $0.y) }
            np.addAnnotation(makeInk(ImportedInkView.Stroke(points: pts, width: it.width, color: it.color, marker: it.marker), page: np))
        }
        for a in page.annotations where (a.type ?? "").lowercased().contains("freetext") {
            let r = a.bounds
            let p1 = shown(r.minX - b.minX, r.minY - b.minY), p2 = shown(r.maxX - b.minX, r.maxY - b.minY)
            let x = min(p1.x, p2.x), y = min(p1.y, p2.y), w = abs(p1.x - p2.x), h = abs(p1.y - p2.y)
            page.removeAnnotation(a)
            a.bounds = CGRect(x: nb.minX + x, y: nb.maxY - y - h, width: w, height: h)
            np.addAnnotation(a)
        }
        let i = doc.index(for: page)
        doc.removePage(at: i)
        doc.insert(np, at: i)
        return np
    }

    private func bakeRotations(_ d: PDFDocument) {
        for i in 0..<d.pageCount { if let p = d.page(at: i), p.rotation % 360 != 0 { bakeRotation(p, in: d) } }
    }

    // MARK: search, bookmarks, text markup, text boxes, page order, import

    @objc private func searchTapped() {
        pdfView.findInteraction.presentFindNavigator(showingReplace: false)
    }

    private func bookmarkButton() -> UIButton {
        let b = icon("bookmark", "책갈피", #selector(noop))
        b.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] done in done(self?.bookmarkMenu() ?? []) }])
        b.showsMenuAsPrimaryAction = true
        return b
    }

    /// 🔖: a bookmark for the page on screen, and the document's outline (its top two levels) to go to
    private func bookmarkMenu() -> [UIMenuElement] {
        var items: [UIMenuElement] = [
            UIAction(title: "이 페이지에 책갈피", image: UIImage(systemName: "bookmark.fill")) { [weak self] _ in self?.addBookmark() },
            UIAction(title: "목차 전체 보기 · 고치기", image: UIImage(systemName: "list.bullet.indent")) { [weak self] _ in self?.showOutline() },
        ]
        guard let root = doc.outlineRoot, root.numberOfChildren > 0 else { return items }
        func entry(_ o: PDFOutline) -> UIMenuElement {
            let label = o.label ?? "—"
            if o.numberOfChildren > 0 {
                var kids: [UIMenuElement] = [UIAction(title: label) { [weak self] _ in self?.go(o) }]
                for k in 0..<min(o.numberOfChildren, 60) { if let c = o.child(at: k) { kids.append(UIAction(title: c.label ?? "—") { [weak self] _ in self?.go(c) }) } }
                return UIMenu(title: label, children: kids)
            }
            return UIAction(title: label) { [weak self] _ in self?.go(o) }
        }
        var outline: [UIMenuElement] = []
        for k in 0..<min(root.numberOfChildren, 80) { if let o = root.child(at: k) { outline.append(entry(o)) } }
        items.append(UIMenu(title: "목차", options: .displayInline, children: outline))
        return items
    }

    private func go(_ o: PDFOutline) {
        if let d = o.destination { pdfView.go(to: d) } else if let a = o.action as? PDFActionGoTo { pdfView.go(to: a.destination) }
    }

    private func addBookmark() {
        guard let page = pdfView.currentPage else { return }
        let root = doc.outlineRoot ?? PDFOutline()
        if doc.outlineRoot == nil { doc.outlineRoot = root }
        let o = PDFOutline()
        o.label = "책갈피 · \(doc.index(for: page) + 1)쪽"
        o.destination = PDFDestination(page: page, at: CGPoint(x: 0, y: page.bounds(for: .mediaBox).maxY))
        root.insertChild(o, at: root.numberOfChildren)
        markDirty()
        status.text = "책갈피를 넣었습니다"
    }

    @objc private func selectionChanged() { if tool == .select { buildOptions() } }

    private func markSelection(_ kind: PDFAnnotationSubtype, _ color: UIColor) {
        guard let sel = pdfView.currentSelection else { return }
        for line in sel.selectionsByLine() {
            for page in line.pages {
                let a = PDFAnnotation(bounds: line.bounds(for: page), forType: kind, withProperties: nil)
                a.color = color
                page.addAnnotation(a)
            }
        }
        pdfView.clearSelection()
        markDirty()
        buildOptions()
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    /// 글상자: the text typed goes where the page was tapped
    @objc private func textTapped(_ g: UITapGestureRecognizer) {
        let at = g.location(in: pdfView)
        guard let page = pdfView.page(for: at, nearest: true) else { return }
        let p = pdfView.convert(at, to: page)
        textPlace = (page, p)
        parseOwn(page)
        // a tap on a text box already there: take it off
        if let hit = ownTexts[ObjectIdentifier(page)]?.last(where: { $0.annotation.bounds.contains(p) }) {
            editText(hit, on: page, from: at)
            return
        }
        holdPage() // the keyboard comes and goes: the page stays where it is
        let a = UIAlertController(title: "글상자", message: nil, preferredStyle: .alert)
        a.addTextField { $0.placeholder = "넣을 글" }
        a.addAction(UIAlertAction(title: "취소", style: .cancel) { [weak self] _ in self?.releasePage(after: 0.9) })
        a.addAction(UIAlertAction(title: "넣기", style: .default) { [weak self, weak a] _ in
            guard let self else { return }
            defer { self.releasePage(after: 0.9) }
            guard let text = a?.textFields?.first?.text, !text.isEmpty else { return }
            let font = self.textFont
            let size = (text as NSString).boundingRect(with: CGSize(width: 320, height: 2000), options: [.usesLineFragmentOrigin], attributes: [.font: font], context: nil).size
            let note = PDFAnnotation(bounds: CGRect(x: p.x, y: p.y - size.height - 6, width: size.width + 12, height: size.height + 8), forType: .freeText, withProperties: nil)
            note.contents = text
            note.font = font
            note.fontColor = self.penColor
            note.userName = TextTag.encode(color: self.penColor, size: font.pointSize, bold: false, alignment: .left)
            note.color = .clear
            page.addAnnotation(note)
            self.adoptText(note, on: page)
            self.markDirty()
        })
        present(a, animated: true)
    }

    /// a tap on a highlight, underline, text box, note or shape: it can be taken off (Ink is in the canvas)
    @objc private func annotationHit(_ n: Notification) {
        guard let a = n.userInfo?["PDFAnnotationHit"] as? PDFAnnotation, let page = a.page else { return }
        // a form field tapped on the page: its value is the page's now (checkboxes toggle, text is typed): the file needs a full save
        if a.type == "Widget" { markDirty(); return }
        guard a.type != "Link", !(a.type ?? "").lowercased().contains("ink") else { return }
        let sheet = UIAlertController(title: nil, message: nil, preferredStyle: .actionSheet)
        sheet.addAction(UIAlertAction(title: "지우기", style: .destructive) { [weak self] _ in page.removeAnnotation(a); self?.markDirty() })
        sheet.addAction(UIAlertAction(title: "취소", style: .cancel))
        let r = pdfView.convert(a.bounds, from: page)
        sheet.popoverPresentationController?.sourceView = pdfView
        sheet.popoverPresentationController?.sourceRect = r
        present(sheet, animated: true)
    }

    private func movePage(_ page: PDFPage, _ by: Int) {
        let i = doc.index(for: page), j = i + by
        guard j >= 0, j < doc.pageCount else { return }
        doc.exchangePage(at: i, withPageAt: j)
        markDirty()
        pdfView.go(to: page)
        pageChanged()
    }

    private func importPdf() {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.pdf], asCopy: true)
        picker.delegate = self
        present(picker, animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first, let other = PDFDocument(url: url), let cur = pdfView.currentPage else { return }
        var at = doc.index(for: cur) + 1
        for k in 0..<other.pageCount { if let p = other.page(at: k) { doc.insert(p, at: at); at += 1 } }
        markDirty()
        status.text = "\(other.pageCount)쪽을 가져왔습니다"
        pageChanged()
    }

    @objc private func saveTapped() {
        status.text = "저장 중…"
        save { [weak self] ok in if ok { self?.status.text = "저장됨" } }
    }

    /// the export button: the file as it is (strokes as annotations: other apps can edit them), the pages with everything burnt in (looks the same
    /// in any app), the page on screen as a picture
    private func exportButton() -> UIButton {
        let b = icon("square.and.arrow.up", "내보내기", #selector(noop))
        b.menu = UIMenu(title: "내보내기", children: [
            UIAction(title: "PDF · 필기 포함 (편집 가능)", subtitle: "필기가 주석으로 남습니다", image: UIImage(systemName: "doc.text")) { [weak self] _ in self?.shareTapped() },
            UIAction(title: "PDF · 병합 (보기용)", subtitle: "필기를 쪽에 합쳐 어디서나 똑같이 보입니다", image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in self?.exportFlat() },
            UIAction(title: "현재 쪽 이미지 (PNG)", image: UIImage(systemName: "photo")) { [weak self] _ in self?.exportPageImage() },
        ])
        b.showsMenuAsPrimaryAction = true
        return b
    }

    private func presentShare(_ items: [Any]) {
        let vc = UIActivityViewController(activityItems: items, applicationActivities: nil)
        vc.popoverPresentationController?.sourceView = top
        vc.popoverPresentationController?.sourceRect = CGRect(x: 120, y: top.bounds.height - 60, width: 1, height: 1)
        present(vc, animated: true)
    }

    /// the saved file's pages drawn one by one with their annotations: a PDF with the strokes and text boxes burnt into the pages
    private func exportFlat() {
        status.text = "내보내는 중…"
        save { [weak self] ok in
            guard let self, ok else { return }
            let src = URL(fileURLWithPath: self.path)
            let name = src.deletingPathExtension().lastPathComponent + " (병합).pdf"
            let out = FileManager.default.temporaryDirectory.appendingPathComponent(name)
            DispatchQueue.global(qos: .userInitiated).async {
                guard let d = PDFDocument(url: src) else { DispatchQueue.main.async { self.status.text = "내보내기 실패" }; return }
                let renderer = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 612, height: 792))
                try? renderer.writePDF(to: out) { ctx in
                    for n in 0..<d.pageCount {
                        guard let page = d.page(at: n) else { continue }
                        var b = page.bounds(for: .cropBox)
                        if page.rotation % 180 != 0 { b = CGRect(x: 0, y: 0, width: b.height, height: b.width) }
                        ctx.beginPage(withBounds: CGRect(origin: .zero, size: b.size), pageInfo: [:])
                        let cg = ctx.cgContext
                        cg.saveGState()
                        cg.translateBy(x: 0, y: b.height)
                        cg.scaleBy(x: 1, y: -1)
                        page.draw(with: .cropBox, to: cg)
                        cg.restoreGState()
                    }
                }
                DispatchQueue.main.async { self.status.text = ""; self.presentShare([out]) }
            }
        }
    }

    private func exportPageImage() {
        guard let page = pdfView.currentPage else { return }
        status.text = "내보내는 중…"
        save { [weak self] ok in
            guard let self, ok, let d = PDFDocument(url: URL(fileURLWithPath: self.path)), let p = d.page(at: self.doc.index(for: page)) else { return }
            let b = p.bounds(for: .cropBox)
            let img = UIGraphicsImageRenderer(size: b.size, format: { let f = UIGraphicsImageRendererFormat(); f.scale = 3; return f }()).image { ctx in
                UIColor.white.set(); ctx.fill(CGRect(origin: .zero, size: b.size))
                let cg = ctx.cgContext
                cg.translateBy(x: 0, y: b.height); cg.scaleBy(x: 1, y: -1)
                p.draw(with: .cropBox, to: cg)
            }
            guard let data = img.pngData() else { return }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(URL(fileURLWithPath: self.path).deletingPathExtension().lastPathComponent + " \(self.doc.index(for: page) + 1)쪽.png")
            try? data.write(to: url)
            self.status.text = ""
            self.presentShare([url])
        }
    }

    @objc private func shareTapped() {
        save { [weak self] ok in
            guard let self, ok else { return }
            let vc = UIActivityViewController(activityItems: [URL(fileURLWithPath: self.path)], applicationActivities: nil)
            vc.popoverPresentationController?.sourceView = self.top
            vc.popoverPresentationController?.sourceRect = CGRect(x: 120, y: self.top.bounds.height - 60, width: 1, height: 1)
            self.present(vc, animated: true)
        }
    }

    @objc private func closeTapped() {
        save { [weak self] ok in
            guard let self, ok else { return }
            self.onClose?()
        }
    }


    /// a message to the tab (and the home page): {type:'ae-native-pdf', action, id, size}
    private func tell(_ action: String) {
        let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.intValue ?? 0
        AEPdfNative.post(["type": "ae-native-pdf", "action": action, "id": hostId, "size": size])
    }

    /// the tab closed or reopened as the editor: saved, then gone
    func closeHosted() {
        if listening { stopListening() }
        save { [weak self] _ in self?.removeHosted() }
    }

    func removeHosted() {
        stopWatching()
        if AEPdfNative.hosts[hostId] === self { AEPdfNative.hosts[hostId] = nil }
        willMove(toParent: nil)
        view.removeFromSuperview()
        removeFromParent()
    }

    // MARK: 받아쓰기 (the app's own speech recognition, AllEditorDictation.swift): the words become a text box

    /// what is heard, shown over the pages while listening (the app's own 받아쓰기 box is under this screen)
    private let listenBox = UIView()
    private let listenLabel = UILabel()

    private func showListenBox(_ text: String) {
        if listenBox.superview == nil {
            listenBox.backgroundColor = UIColor(white: 0.1, alpha: 0.92)
            listenBox.layer.cornerRadius = 14
            listenBox.translatesAutoresizingMaskIntoConstraints = false
            listenLabel.textColor = .white
            listenLabel.font = .systemFont(ofSize: 17)
            listenLabel.numberOfLines = 3
            listenLabel.translatesAutoresizingMaskIntoConstraints = false
            var c = UIButton.Configuration.filled()
            c.title = "완료 · 넣기"
            let done = UIButton(configuration: c, primaryAction: UIAction { [weak self] _ in self?.stopListening() })
            var cc = UIButton.Configuration.plain()
            cc.title = "취소"; cc.baseForegroundColor = .white
            let cancel = UIButton(configuration: cc, primaryAction: UIAction { [weak self] _ in self?.cancelListening() })
            let row = UIStackView(arrangedSubviews: [listenLabel, cancel, done])
            row.axis = .horizontal; row.spacing = 12; row.alignment = .center
            row.translatesAutoresizingMaskIntoConstraints = false
            listenBox.addSubview(row)
            view.addSubview(listenBox)
            NSLayoutConstraint.activate([
                row.leadingAnchor.constraint(equalTo: listenBox.leadingAnchor, constant: 16),
                row.trailingAnchor.constraint(equalTo: listenBox.trailingAnchor, constant: -12),
                row.topAnchor.constraint(equalTo: listenBox.topAnchor, constant: 12),
                row.bottomAnchor.constraint(equalTo: listenBox.bottomAnchor, constant: -12),
                listenBox.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                listenBox.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -28),
                listenBox.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -32),
                listenBox.widthAnchor.constraint(greaterThanOrEqualToConstant: 360),
            ])
        }
        listenLabel.text = "🎤 " + text
        listenBox.isHidden = false
        view.bringSubviewToFront(listenBox)
    }

    private var listenCancelled = false

    /// the app's 받아쓰기 button (shim/home/home.ts → native-host.ts → 'dictate'): start, or finish and put the text in
    func toggleListening() {
        if listening { stopListening(); return }
        listening = true
        listenCancelled = false
        showListenBox("듣는 중… 말씀하세요")
        AEDictation.shared.nativeListener = { [weak self] text, final in
            guard let self else { return }
            if !text.isEmpty { self.showListenBox(text) }
            if final {
                let cancelled = self.listenCancelled
                self.endListening()
                if !text.isEmpty && !cancelled { self.putText(text) }
            }
        }
        AEDictation.shared.start(lang: Locale.preferredLanguages.first?.hasPrefix("en") == true ? "en-US" : "ko-KR") { [weak self] err in
            guard let err else { return }
            DispatchQueue.main.async {
                self?.endListening()
                self?.status.text = err == "speech-denied" || err == "mic-denied" ? "마이크·음성 인식 허용이 필요합니다" : "받아쓰기 안 됨: \(err)"
            }
        }
    }

    private func stopListening() { AEDictation.shared.stop() } // the last words come as final, then endListening
    private func cancelListening() { listenCancelled = true; AEDictation.shared.stop(); endListening() }

    private func endListening() {
        listening = false
        AEDictation.shared.nativeListener = nil
        listenBox.isHidden = true
    }

    /// text as a text box: where 글상자 last tapped, else in the middle of the page on screen
    private func putText(_ text: String) {
        var target = textPlace
        if target == nil, let page = pdfView.currentPage {
            let mid = CGPoint(x: pdfView.bounds.midX, y: pdfView.bounds.midY)
            target = (page, pdfView.convert(mid, to: page))
        }
        guard let place = target else { return }
        let page = place.0, p = place.1
        let font = textFont
        parseOwn(page)
        let size = (text as NSString).boundingRect(with: CGSize(width: 320, height: 4000), options: [.usesLineFragmentOrigin], attributes: [.font: font], context: nil).size
        let note = PDFAnnotation(bounds: CGRect(x: p.x, y: p.y - size.height - 6, width: size.width + 12, height: size.height + 8), forType: .freeText, withProperties: nil)
        note.contents = text
        note.font = font
        note.fontColor = penColor
        note.userName = TextTag.encode(color: penColor, size: font.pointSize, bold: false, alignment: .left)
        note.color = .clear
        page.addAnnotation(note)
        adoptText(note, on: page)
        // the next one goes under it
        textPlace = (page, CGPoint(x: p.x, y: p.y - size.height - 14))
        markDirty()
        status.text = "받아쓴 글을 넣었습니다"
    }

    @objc private func appLeaving() { if dirty { save { _ in } } }

    // MARK: the ink on each page

    func pdfView(_ view: PDFView, overlayViewFor page: PDFPage) -> UIView? {
        let id = ObjectIdentifier(page)
        if let c = canvases[id] { return c }
        let c = PKCanvasView()
        c.overrideUserInterfaceStyle = .light // 쪽은 늘 흰색: 어두운 모드면 PencilKit이 글씨 색을 밝게 바꿔 흰 쪽에서 안 보임
        c.backgroundColor = .clear
        c.isOpaque = false
        c.contentInsetAdjustmentBehavior = .never
        c.drawingPolicy = pencilOnly ? .pencilOnly : .anyInput // a finger scrolls the pages and pinches them
        c.isScrollEnabled = false
        c.isUserInteractionEnabled = writing && inking
        c.tool = currentPKTool()
        // the page's own pen strokes stay as PDF annotations, drawn by PDFKit (sharp and even), until the eraser or the lasso needs them in the canvas
        c.drawing = drawings[id] ?? (takesInkNow ? takeInk(of: page) : PKDrawing())
        if !taken.contains(id) { showOwnInk(on: c, page: page) }
        if tool == .lasso && writing { canvasStrokesToOwn(c, page: page); canvasPage[ObjectIdentifier(c)] = page }
        // the eraser takes the page's own strokes (they are not in the canvas) off: a stroke goes when the eraser passes over it
        let er = UILongPressGestureRecognizer(target: self, action: #selector(eraseOwnInk(_:)))
        er.minimumPressDuration = 0
        er.allowableMovement = .greatestFiniteMagnitude
        er.cancelsTouchesInView = false
        er.delegate = self
        configureEraser(er)
        c.addGestureRecognizer(er)
        ownEraser[ObjectIdentifier(c)] = er
        let mv = UILongPressGestureRecognizer(target: self, action: #selector(moveOwnText(_:)))
        mv.minimumPressDuration = 0
        mv.allowableMovement = .greatestFiniteMagnitude
        mv.cancelsTouchesInView = false
        mv.delegate = self
        configureEraser(mv)
        c.addGestureRecognizer(mv)
        textMover[ObjectIdentifier(c)] = mv
        c.delegate = self
        canvases[id] = c
        canvasPage[ObjectIdentifier(c)] = page
        sharpen(c)
        return c
    }

    func pdfView(_ pdfView: PDFView, willEndDisplayingOverlayView overlayView: UIView, for page: PDFPage) {
        guard let c = overlayView as? PKCanvasView else { return }
        let id = ObjectIdentifier(page)
        drawings[id] = c.drawing
        canvases[id] = nil
        canvasPage[ObjectIdentifier(c)] = nil
        importedViews[ObjectIdentifier(c)] = nil
        ownEraser[ObjectIdentifier(c)] = nil
        textMover[ObjectIdentifier(c)] = nil
    }

    // the pen layer drawn at the zoom the page is shown at (it was drawn at the page's own size and stretched: blurry)
    @objc private func scaleChanged() { for c in canvases.values { sharpen(c) }; if zoomView != nil { placeZoomHandle() } }

    private func sharpen(_ c: PKCanvasView) {
        let screen = UIScreen.main.scale
        var k = screen * max(1, pdfView.scaleFactor)
        let area = max(1, c.bounds.width * c.bounds.height)
        if area * k * k > 48_000_000 { k = (48_000_000 / area).squareRoot() } // at most ~48 MP per page
        k = max(screen, k)
        func apply(_ v: UIView) {
            v.contentScaleFactor = k
            v.layer.contentsScale = k
            v.layer.rasterizationScale = k
            for s in v.subviews { apply(s) }
        }
        apply(c)
        c.setNeedsDisplay()
    }

    func canvasViewDidBeginUsingTool(_ canvasView: PKCanvasView) { convertTimer?.invalidate() }
    func canvasViewDidEndUsingTool(_ canvasView: PKCanvasView) { inkDirty(canvasView); reportState(); scheduleConvert() }

    // what is written is shown by the page's own crisp view (PencilKit draws it soft when the page is magnified): a moment after the pen rests, the new strokes
    // are taken from the canvas into it. Undo and redo of them are kept here.
    private var convertTimer: Timer?
    private var ownUndo: [(id: ObjectIdentifier, strokes: [ImportedInkView.Stroke])] = []
    private var ownRedo: [(id: ObjectIdentifier, strokes: [ImportedInkView.Stroke])] = []

    private func scheduleConvert() {
        convertTimer?.invalidate()
        guard writing, tool == .pen || tool == .marker else { return }
        convertTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: false) { [weak self] _ in self?.convertPending() }
    }

    private func convertPending() {
        for c in canvases.values where !c.drawing.strokes.isEmpty {
            if let page = canvasPage[ObjectIdentifier(c)] { canvasStrokesToOwn(c, page: page) }
        }
        reportState()
    }

    private func undoOwn() -> Bool {
        guard let c = activeCanvas(), c.drawing.strokes.isEmpty, let last = ownUndo.last, let page = canvasPage[ObjectIdentifier(c)], ObjectIdentifier(page) == last.id,
              var model = ownInkModel[last.id], model.count >= last.strokes.count else { return false }
        model.removeLast(last.strokes.count)
        ownInkModel[last.id] = model; ownInkEdited.insert(last.id)
        ownUndo.removeLast(); ownRedo.append(last)
        refreshOwnView(c, page); markDirty(structural: false); zoomView?.refresh()
        return true
    }

    private func redoOwn() -> Bool {
        guard let c = activeCanvas(), let last = ownRedo.last, let page = canvasPage[ObjectIdentifier(c)], ObjectIdentifier(page) == last.id else { return false }
        ownInkModel[last.id, default: []].append(contentsOf: last.strokes); ownInkEdited.insert(last.id)
        ownRedo.removeLast(); ownUndo.append(last)
        refreshOwnView(c, page); markDirty(structural: false); zoomView?.refresh()
        return true
    }
    func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
        // a change by the user (a stroke, undo, erase, lasso); setting the page's ink at first is not one
        if canvasView.window != nil, settled.contains(ObjectIdentifier(canvasView)) { inkDirty(canvasView) }
        settled.insert(ObjectIdentifier(canvasView))
    }
    private var settled = Set<ObjectIdentifier>()

    private func markDirty(structural s: Bool = true) {
        if s { structural = true }
        if !dirty { dirty = true; status.text = "저장 안 됨" }
        reportState()
    }

    private func inkDirty(_ canvas: PKCanvasView) {
        if let page = canvasPage[ObjectIdentifier(canvas)] { inkChanged.insert(ObjectIdentifier(page)) }
        markDirty(structural: false)
    }

    private func flushCanvases() {
        for (id, c) in canvases { drawings[id] = c.drawing }
    }

    /// the page's box as shown (crop box)
    private func box(_ page: PDFPage) -> CGRect { page.bounds(for: pdfView.displayBox) }

    /// a page's pen strokes (Ink annotations) taken into its canvas: drawn by PencilKit, erasable and movable; they go
    /// back into the file as Ink annotations when it is saved
    /// one pen stroke read from an Ink annotation, in the canvas' coordinates (the page's box, y down)
    private struct InkItem { let points: [CGPoint]; let width: CGFloat; let color: UIColor; let marker: Bool; let annotation: PDFAnnotation }

    /// the Ink annotations of a page read, whatever shape PDFKit hands the ink list over in: arrays of numbers (x, y, x, y…) or of points
    private func inkItems(of page: PDFPage) -> [InkItem] {
        let b = box(page)
        var out: [InkItem] = []
        for a in page.annotations where (a.type ?? "").lowercased().contains("ink") {
            let width = max(1.2, a.border?.lineWidth ?? 1)
            var color = a.color
            if let raw = a.value(forAnnotationKey: .color) as? [NSNumber], raw.count >= 3 {
                color = UIColor(red: CGFloat(truncating: raw[0]), green: CGFloat(truncating: raw[1]), blue: CGFloat(truncating: raw[2]), alpha: 1)
            }
            // a wide stroke is the highlighter's (AllEditor writes its see-through only in the appearance)
            let marker = width >= 8 || color.cgColor.alpha < 0.99
            var lists: [[CGPoint]] = []
            if let raw = a.value(forAnnotationKey: .inklist) as? [Any] {
                for item in raw {
                    var pts: [CGPoint] = []
                    if let l = item as? [Any] {
                        var nums: [CGFloat] = []
                        for e in l {
                            if let n = e as? NSNumber { nums.append(CGFloat(truncating: n)) }
                            else if let v = e as? NSValue { pts.append(v.cgPointValue) }
                        }
                        var k = 0
                        while k + 1 < nums.count { pts.append(CGPoint(x: nums[k], y: nums[k + 1])); k += 2 }
                    }
                    if pts.count >= 2 { lists.append(pts) }
                }
            }
            if lists.isEmpty {
                for p in a.paths ?? [] {
                    var pts: [CGPoint] = []
                    p.cgPath.applyWithBlock { el in
                        let e = el.pointee
                        let n: Int
                        switch e.type { case .moveToPoint, .addLineToPoint: n = 1; case .addQuadCurveToPoint: n = 2; case .addCurveToPoint: n = 3; default: n = 0 }
                        if n > 0 { let q = e.points[n - 1]; pts.append(CGPoint(x: q.x + a.bounds.minX, y: q.y + a.bounds.minY)) }
                    }
                    if pts.count >= 2 { lists.append(pts) }
                }
            }
            for pts in lists {
                // PDF space (y up) → the canvas (the page's box, y down)
                let points = pts.map { CGPoint(x: $0.x - b.minX, y: b.maxY - $0.y) }
                out.append(InkItem(points: points, width: width, color: color, marker: marker, annotation: a))
            }
        }
        return out
    }

    /// the eraser over the page's own strokes listens only while the eraser is the tool, and only to the touches that write (the pencil; a finger too if it writes):
    /// a finger that scrolls is left alone
    private func configureEraser(_ er: UILongPressGestureRecognizer) {
        er.isEnabled = writing && (textMover.values.contains { $0 === er } ? tool == .lasso : tool == .eraser)
        let pencil = NSNumber(value: UITouch.TouchType.pencil.rawValue), finger = NSNumber(value: UITouch.TouchType.direct.rawValue)
        let mouse = NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)
        er.allowedTouchTypes = pencilOnly ? [pencil, mouse] : [finger, pencil, mouse]
        if !er.isEnabled { pdfScroll?.isScrollEnabled = true }
    }

    private var heldOffset: CGPoint?
    private var holdObserver: NSKeyValueObservation?
    private var holdToken = 0

    private func holdPage() {
        holdToken += 1
        guard let sv = pdfScroll else { return }
        heldOffset = sv.contentOffset
        holdObserver = sv.observe(\.contentOffset, options: [.new]) { [weak self] sv, _ in
            guard let self, let o = self.heldOffset, sv.contentOffset != o else { return }
            sv.contentOffset = o
        }
    }

    private func releasePage(after delay: TimeInterval = 0.35) {
        let token = holdToken
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.holdToken == token else { return }
            self.holdObserver = nil
            self.heldOffset = nil
        }
    }

    /// the page's scroll view (the page must not move under the eraser)
    private var pdfScroll: UIScrollView? {
        var queue: [UIView] = [pdfView]
        while !queue.isEmpty {
            let v = queue.removeFirst()
            if let s = v as? UIScrollView, s !== v.superview { return s }
            queue.append(contentsOf: v.subviews)
        }
        return nil
    }

    /// the eraser over the page's own strokes: what it passes over goes, as in GoodNotes, the rest of a stroke stays (as strokes of its own)
    /// the eraser over the page's own strokes: what it passes over goes, as in GoodNotes, the rest of a stroke stays (as strokes of its own).
    /// Only the strokes drawn in the view change here; the page's annotations are made to match at the save
    @objc private func eraseOwnInk(_ g: UILongPressGestureRecognizer) {
        switch g.state {
        case .ended, .cancelled, .failed: pdfScroll?.isScrollEnabled = true; if zoomView != nil { zoomView?.refresh() }; return
        case .began: if tool == .eraser { pdfScroll?.isScrollEnabled = false }
        case .changed: break
        default: return
        }
        guard tool == .eraser, let c = g.view as? PKCanvasView,
              let v = importedViews[ObjectIdentifier(c)], let page = canvasPage[ObjectIdentifier(c)] else { return }
        // the circle PencilKit shows at the pen's tip stays the same size on the screen: the same reach on the page
        eraseOwn(at: g.location(in: v), reach: eraserSize / 2 / max(0.2, pdfView.scaleFactor), view: v, page: page)
    }

    /// what the eraser at p (page points) passes over goes: the page's own strokes (cut), text boxes (whole) and, with `canvasToo`, the canvas' strokes (whole)
    func eraseOwn(at p: CGPoint, reach: CGFloat, view v: ImportedInkView, page: PDFPage, canvasToo: Bool = false) {
        func dist(_ a: CGPoint, _ b: CGPoint) -> CGFloat { // the point to the segment
            let dx = b.x - a.x, dy = b.y - a.y, l2 = dx * dx + dy * dy
            let t = l2 > 0 ? max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / l2)) : 0
            return hypot(p.x - (a.x + dx * t), p.y - (a.y + dy * t))
        }
        var result: [ImportedInkView.Stroke] = []
        var changed = false
        for s in v.strokes {
            let r = reach + s.width / 2
            var runs: [[CGPoint]] = []
            var cur: [CGPoint] = []
            var hit = false
            for k in 1..<max(1, s.points.count) {
                if dist(s.points[k - 1], s.points[k]) <= r {
                    hit = true
                    if cur.count >= 2 { runs.append(cur) }
                    cur = []
                } else {
                    if cur.isEmpty { cur = [s.points[k - 1]] }
                    cur.append(s.points[k])
                }
            }
            if cur.count >= 2 { runs.append(cur) }
            guard hit else { result.append(s); continue }
            changed = true
            for pts in runs { result.append(ImportedInkView.Stroke(points: pts, width: s.width, color: s.color, marker: s.marker)) }
        }
        let id = ObjectIdentifier(page)
        // a text box: only the letters the eraser passes over go (the rest stay where they are); with none left the box goes
        var textChanged = false
        for t in ownTexts[id] ?? [] where t.rect.insetBy(dx: -reach, dy: -reach).contains(p) {
            let chars = Array(t.text)
            let para = NSMutableParagraphStyle()
            para.alignment = t.alignment
            let inner = t.rect.insetBy(dx: 2, dy: 2)
            let storage = NSTextStorage(string: t.text, attributes: [.font: t.font, .paragraphStyle: para])
            let layout = NSLayoutManager()
            let container = NSTextContainer(size: CGSize(width: inner.width, height: .greatestFiniteMagnitude))
            container.lineFragmentPadding = 0
            layout.addTextContainer(container)
            storage.addLayoutManager(layout)
            layout.ensureLayout(for: container)
            var out = chars
            var hit = false
            let ns = t.text as NSString
            var idx = 0
            for (k, ch) in chars.enumerated() {
                let len = String(ch).utf16.count
                defer { idx += len }
                if ch == " " || ch == "\n" || ch == "\t" { continue }
                let glyphs = layout.glyphRange(forCharacterRange: NSRange(location: idx, length: min(len, ns.length - idx)), actualCharacterRange: nil)
                var r = layout.boundingRect(forGlyphRange: glyphs, in: container)
                r = r.offsetBy(dx: inner.minX, dy: inner.minY)
                if r.insetBy(dx: -reach, dy: -reach).contains(p), hypot(max(0, abs(p.x - r.midX) - r.width / 2), max(0, abs(p.y - r.midY) - r.height / 2)) <= reach {
                    out[k] = " "; hit = true
                }
            }
            guard hit else { continue }
            textChanged = true
            let newText = String(out)
            if newText.allSatisfy({ $0 == " " || $0 == "\n" || $0 == "\t" }) {
                ownTexts[id]?.removeAll { $0.annotation === t.annotation }
                deletedTexts[id, default: []].append(t.annotation)
            } else if let i = ownTexts[id]?.firstIndex(where: { $0.annotation === t.annotation }) {
                t.annotation.contents = newText
                ownTexts[id]?[i] = ImportedInkView.TextItem(rect: t.rect, text: newText, font: t.font, color: t.color, alignment: t.alignment, annotation: t.annotation)
            }
        }
        if textChanged { v.texts = ownTexts[id] ?? []; markDirty(structural: false) }
        if canvasToo, let c = canvases[id] {
            var d = c.drawing
            let before = d.strokes.count
            d.strokes.removeAll { st in
                st.path.interpolatedPoints(by: .distance(2)).contains { hypot($0.location.applying(st.transform).x - p.x, $0.location.applying(st.transform).y - p.y) <= reach + $0.size.width / 2 }
            }
            if d.strokes.count != before { c.drawing = d; inkDirty(c) }
        }
        guard changed else { return }
        inkSelection = nil; v.selection = []
        v.strokes = result
        ownInkModel[id] = result
        ownInkEdited.insert(id)
        markDirty(structural: false)
    }

    /// an Ink annotation for one of the page's own strokes (they are written back as annotations)
    private func makeInk(_ st: ImportedInkView.Stroke, page: PDFPage) -> PDFAnnotation {
        let pageBox = box(page)
        let a = PDFAnnotation(bounds: pageBox, forType: .ink, withProperties: nil)
        let path = UIBezierPath()
        path.move(to: CGPoint(x: st.points[0].x, y: pageBox.height - st.points[0].y))
        for q in st.points.dropFirst() { path.addLine(to: CGPoint(x: q.x, y: pageBox.height - q.y)) }
        a.add(path)
        a.color = st.marker ? st.color.withAlphaComponent(0.4) : st.color
        let border = PDFBorder()
        border.lineWidth = st.width
        a.border = border
        return a
    }

    /// a page's own pen strokes drawn crisply by a view of their own (PencilKit draws some of them faint, PDFKit's own drawing of them is soft):
    /// the annotations stay in the page, hidden, so that a save writes them back
    private func showOwnInk(on c: PKCanvasView, page: PDFPage) {
        parseOwn(page)
        refreshOwnView(c, page)
    }

    /// the text box's format sheet: the text, size, bold, color, alignment, and taking it off
    private func editText(_ item: ImportedInkView.TextItem, on page: PDFPage, from at: CGPoint) {
        let bold = item.font.fontName.lowercased().contains("bold")
        let vc = TextFormatController(format: TextFormat(text: item.text, size: item.font.pointSize, bold: bold, color: item.color, alignment: item.alignment),
                                      colors: penColors)
        var current = item
        vc.onChange = { [weak self] f in
            guard let self else { return }
            current = self.applyTextFormat(current, on: page, f)
        }
        vc.onDelete = { [weak self] in
            guard let self else { return }
            let id = ObjectIdentifier(page)
            page.removeAnnotation(current.annotation)
            self.hiddenText[id]?.removeAll { $0 === current.annotation }
            self.ownTexts[id]?.removeAll { $0.annotation === current.annotation }
            if let c = self.canvases[id] { self.refreshOwnView(c, page) }
            self.markDirty()
        }
        vc.modalPresentationStyle = .popover
        vc.preferredContentSize = CGSize(width: 380, height: 430)
        vc.popoverPresentationController?.sourceView = pdfView
        vc.popoverPresentationController?.sourceRect = CGRect(x: at.x, y: at.y, width: 1, height: 1)
        present(vc, animated: true)
    }

    /// the text box changed to the format: its annotation and what the page's view draws
    private func applyTextFormat(_ item: ImportedInkView.TextItem, on page: PDFPage, _ f: TextFormat) -> ImportedInkView.TextItem {
        let id = ObjectIdentifier(page)
        let b = box(page)
        let a = item.annotation
        let font = textFont(size: f.size, bold: f.bold)
        let width = max(60, a.bounds.width)
        let h = ceil((f.text as NSString).boundingRect(with: CGSize(width: width - 12, height: 4000), options: [.usesLineFragmentOrigin], attributes: [.font: font], context: nil).height) + 8
        let top = a.bounds.maxY
        a.contents = f.text
        a.font = font
        a.fontColor = f.color
        a.alignment = f.alignment
        a.userName = TextTag.encode(color: f.color, size: f.size, bold: f.bold, alignment: f.alignment)
        a.bounds = CGRect(x: a.bounds.minX, y: top - h, width: width, height: h)
        let r = a.bounds
        let new = ImportedInkView.TextItem(rect: CGRect(x: r.minX - b.minX, y: b.maxY - r.maxY, width: r.width, height: r.height), text: f.text, font: font,
                                           color: f.color, alignment: f.alignment, annotation: a)
        if let i = ownTexts[id]?.firstIndex(where: { $0.annotation === a }) { ownTexts[id]?[i] = new }
        if let c = canvases[id] { refreshOwnView(c, page) }
        zoomView?.refresh()
        markDirty()
        return new
    }

    /// the lasso on a text box: dragging moves it, a tap opens its format sheet
    @objc private func moveOwnText(_ g: UILongPressGestureRecognizer) {
        guard let c = g.view as? PKCanvasView, let page = canvasPage[ObjectIdentifier(c)] else { return }
        let id = ObjectIdentifier(page)
        let p = g.location(in: c)
        switch g.state {
        case .began:
            movingText = nil; lassoMode = .none
            guard tool == .lasso else { return }
            guard let hit = ownTexts[id]?.last(where: { $0.rect.contains(p) }) else {
                // not on a text box: the page's own strokes — drag the chosen ones, or draw a lasso round some
                guard let v = importedViews[ObjectIdentifier(c)] else { return }
                lassoStart = p
                if let sel = inkSelection, sel.id == id, let h = v.handlePoint, hypot(p.x - h.x, p.y - h.y) <= 26 / max(0.3, pdfView.scaleFactor) + 10 {
                    let b = v.selectionBounds
                    turnStart = atan2(p.y - b.midY, p.x - b.midX)
                    lassoMode = .turning
                } else if let sel = inkSelection, sel.id == id, selectionRect(sel.idx, in: v).insetBy(dx: -14, dy: -14).contains(p) {
                    lassoMode = .moving
                } else {
                    inkSelection = nil; v.selection = []
                    lassoMode = .drawing; lassoPoints = [p]
                }
                pdfScroll?.isScrollEnabled = false
                return
            }
            movingText = (hit, p, false)
            pdfScroll?.isScrollEnabled = false
        case .changed where lassoMode != .none:
            guard let v = importedViews[ObjectIdentifier(c)] else { return }
            if lassoMode == .drawing { lassoPoints.append(p); v.lassoPath = lassoPoints }
            else if lassoMode == .turning { let b = v.selectionBounds; v.selectionRotation = atan2(p.y - b.midY, p.x - b.midX) - turnStart }
            else { v.selectionOffset = CGPoint(x: p.x - lassoStart.x, y: p.y - lassoStart.y) }
        case .ended where lassoMode != .none, .cancelled where lassoMode != .none, .failed where lassoMode != .none:
            pdfScroll?.isScrollEnabled = true
            let mode = lassoMode; lassoMode = .none
            guard let v = importedViews[ObjectIdentifier(c)] else { return }
            let ok = g.state == .ended
            if mode == .drawing {
                v.lassoPath = []
                guard ok, lassoPoints.count > 4 else { return }
                let chosen = Set(v.strokes.enumerated().filter { e in
                    let s = e.element
                    let inside = s.points.filter { Self.inside($0, polygon: lassoPoints) }.count
                    return !s.points.isEmpty && inside * 2 >= s.points.count
                }.map { $0.offset })
                if !chosen.isEmpty { inkSelection = (id, chosen); v.selection = chosen }
            } else if mode == .turning, let sel = inkSelection {
                let angle = v.selectionRotation
                let b = v.selectionBounds, c = CGPoint(x: b.midX, y: b.midY)
                v.selectionRotation = 0
                if ok, abs(angle) > 0.02 {
                    var all = v.strokes
                    let co = cos(angle), si = sin(angle)
                    for i in sel.idx where i < all.count {
                        let s = all[i]
                        all[i] = ImportedInkView.Stroke(points: s.points.map { q in CGPoint(x: c.x + (q.x - c.x) * co - (q.y - c.y) * si, y: c.y + (q.x - c.x) * si + (q.y - c.y) * co) }, width: s.width, color: s.color, marker: s.marker)
                    }
                    v.strokes = all; ownInkModel[id] = all; ownInkEdited.insert(id)
                    markDirty(structural: false); zoomView?.refresh()
                }
            } else if let sel = inkSelection {
                let dx = p.x - lassoStart.x, dy = p.y - lassoStart.y
                v.selectionOffset = .zero
                if ok, hypot(dx, dy) > 4 {
                    var all = v.strokes
                    for i in sel.idx where i < all.count {
                        let s = all[i]
                        all[i] = ImportedInkView.Stroke(points: s.points.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }, width: s.width, color: s.color, marker: s.marker)
                    }
                    v.strokes = all; ownInkModel[id] = all; ownInkEdited.insert(id)
                    markDirty(structural: false); zoomView?.refresh()
                } else if ok {
                    selectionMenu(sel, page: page, view: v, at: g.location(in: pdfView))
                }
            }
        case .changed:
            guard var m = movingText, let v = importedViews[ObjectIdentifier(c)] else { return }
            let dx = p.x - m.start.x, dy = p.y - m.start.y
            if hypot(dx, dy) > 4 { m.moved = true; movingText = m }
            guard m.moved else { return }
            let moved = ImportedInkView.TextItem(rect: m.item.rect.offsetBy(dx: dx, dy: dy), text: m.item.text, font: m.item.font, color: m.item.color, alignment: m.item.alignment, annotation: m.item.annotation)
            v.texts = (ownTexts[id] ?? []).map { $0.annotation === m.item.annotation ? moved : $0 }
        case .ended, .cancelled, .failed:
            pdfScroll?.isScrollEnabled = true
            guard let m = movingText else { return }
            movingText = nil
            if g.state == .ended, m.moved {
                let b = box(page)
                let dx = p.x - m.start.x, dy = p.y - m.start.y
                let r = m.item.rect.offsetBy(dx: dx, dy: dy)
                m.item.annotation.bounds = CGRect(x: r.minX + b.minX, y: b.maxY - r.maxY, width: r.width, height: r.height)
                let new = ImportedInkView.TextItem(rect: r, text: m.item.text, font: m.item.font, color: m.item.color, alignment: m.item.alignment, annotation: m.item.annotation)
                if let i = ownTexts[id]?.firstIndex(where: { $0.annotation === m.item.annotation }) { ownTexts[id]?[i] = new }
                markDirty()
            } else if g.state == .ended {
                editText(m.item, on: page, from: g.location(in: pdfView))
            }
            if let c = canvases[id] { refreshOwnView(c, page) }
        default: break
        }
    }

    /// the strokes written in the canvas taken into the page's own strokes: the lasso (of a Pencil or a mouse) then works on all of them alike
    private func canvasStrokesToOwn(_ c: PKCanvasView, page: PDFPage) {
        let id = ObjectIdentifier(page)
        let d = c.drawing
        guard !d.strokes.isEmpty else { return }
        parseOwn(page)
        var model = ownInkModel[id] ?? []
        for st in d.strokes {
            let pts = st.path.interpolatedPoints(by: .distance(1.5)).map { $0.location.applying(st.transform) }
            guard pts.count >= 2 else { continue }
            let sizes = st.path.map { $0.size.width }
            let width = max(0.5, sizes.isEmpty ? 2 : sizes.reduce(0, +) / CGFloat(sizes.count))
            let marker = st.ink.inkType == .marker || st.ink.color.cgColor.alpha < 0.99
            model.append(ImportedInkView.Stroke(points: pts, width: width, color: marker ? st.ink.color.withAlphaComponent(1) : st.ink.color, marker: marker))
        }
        let addedCount = model.count - (ownInkModel[id]?.count ?? 0)
        if addedCount > 0 {
            ownUndo.append((id, Array(model.suffix(addedCount))))
            if ownUndo.count > 200 { ownUndo.removeFirst() }
            ownRedo.removeAll()
        }
        ownInkModel[id] = model
        ownInkEdited.insert(id)
        drawings[id] = PKDrawing()
        c.undoManager?.removeAllActions() // PencilKit's own undo steps are for strokes that are no longer in it
        c.drawing = PKDrawing()
        refreshOwnView(c, page)
        markDirty(structural: false)
    }

    private func selectionRect(_ idx: Set<Int>, in v: ImportedInkView) -> CGRect {
        var r = CGRect.null
        for i in idx where i < v.strokes.count { for q in v.strokes[i].points { r = r.union(CGRect(x: q.x, y: q.y, width: 0, height: 0)) } }
        return r
    }

    private static func inside(_ p: CGPoint, polygon: [CGPoint]) -> Bool {
        var c = false
        var j = polygon.count - 1
        for i in 0..<polygon.count {
            let a = polygon[i], b = polygon[j]
            if (a.y > p.y) != (b.y > p.y), p.x < (b.x - a.x) * (p.y - a.y) / (b.y - a.y) + a.x { c.toggle() }
            j = i
        }
        return c
    }

    /// a tap on the chosen strokes: delete, copy, or let go
    private func selectionMenu(_ sel: (id: ObjectIdentifier, idx: Set<Int>), page: PDFPage, view v: ImportedInkView, at pt: CGPoint) {
        let sheet = UIAlertController(title: nil, message: "선택한 필기 \(sel.idx.count)획", preferredStyle: .actionSheet)
        sheet.addAction(UIAlertAction(title: "삭제", style: .destructive) { [weak self] _ in
            guard let self else { return }
            let rest = v.strokes.enumerated().filter { !sel.idx.contains($0.offset) }.map { $0.element }
            self.inkSelection = nil; v.selection = []
            v.strokes = rest; self.ownInkModel[sel.id] = rest; self.ownInkEdited.insert(sel.id)
            self.markDirty(structural: false); self.zoomView?.refresh()
        })
        sheet.addAction(UIAlertAction(title: "복제", style: .default) { [weak self] _ in
            guard let self else { return }
            var all = v.strokes
            let n = all.count
            for i in sel.idx.sorted() where i < n {
                let s = all[i]
                all.append(ImportedInkView.Stroke(points: s.points.map { CGPoint(x: $0.x + 16, y: $0.y + 16) }, width: s.width, color: s.color, marker: s.marker))
            }
            v.strokes = all; self.ownInkModel[sel.id] = all; self.ownInkEdited.insert(sel.id)
            let added = Set(n..<all.count)
            self.inkSelection = (sel.id, added); v.selection = added
            self.markDirty(structural: false); self.zoomView?.refresh()
        })
        sheet.addAction(UIAlertAction(title: "선택 해제", style: .cancel) { [weak self] _ in self?.inkSelection = nil; v.selection = [] })
        sheet.popoverPresentationController?.sourceView = pdfView
        sheet.popoverPresentationController?.sourceRect = CGRect(x: pt.x, y: pt.y, width: 1, height: 1)
        present(sheet, animated: true)
    }

    /// the page's own strokes and text boxes read once from its annotations; the annotations are hidden (they stay in the page so that a save writes them back)
    private func parseOwn(_ page: PDFPage) {
        let id = ObjectIdentifier(page)
        guard !ownParsed.contains(id) else { return }
        ownParsed.insert(id)
        let items = inkItems(of: page)
        if !items.isEmpty {
            for it in items { it.annotation.shouldDisplay = false }
            var seen = Set<ObjectIdentifier>()
            hiddenInk[id] = items.map { $0.annotation }.filter { seen.insert(ObjectIdentifier($0)).inserted }
            ownInkModel[id] = items.map { ImportedInkView.Stroke(points: $0.points, width: $0.width, color: $0.color, marker: $0.marker) }
        }
        let b = box(page)
        var texts: [ImportedInkView.TextItem] = []
        for a in page.annotations where (a.type ?? "").lowercased().contains("freetext") {
            guard let text = a.contents, !text.isEmpty else { continue }
            let r = a.bounds
            // what PDFKit gives back of the font and color after a save is not what was set: the format is also kept in the annotation's name
            let tag = TextTag.decode(a.userName)
            texts.append(ImportedInkView.TextItem(rect: CGRect(x: r.minX - b.minX, y: b.maxY - r.maxY, width: r.width, height: r.height), text: text,
                                                  font: tag.map { textFont(size: $0.size, bold: $0.bold) } ?? a.font ?? UIFont.systemFont(ofSize: 14),
                                                  color: tag?.color ?? a.fontColor ?? .black, alignment: tag?.alignment ?? a.alignment, annotation: a))
            a.shouldDisplay = false
        }
        if !texts.isEmpty { ownTexts[id] = texts; hiddenText[id] = texts.map { $0.annotation } }
    }

    /// the view that draws the page's own strokes and text boxes brought up to date (made if there is something to draw)
    private func refreshOwnView(_ c: PKCanvasView, _ page: PDFPage) {
        let id = ObjectIdentifier(page)
        let strokes = ownInkModel[id] ?? [], texts = ownTexts[id] ?? []
        if let v = importedViews[ObjectIdentifier(c)] { v.strokes = strokes; v.texts = texts; return }
        guard !strokes.isEmpty || !texts.isEmpty else { return }
        let v = ImportedInkView(frame: CGRect(origin: .zero, size: box(page).size))
        v.strokes = strokes
        v.texts = texts
        c.insertSubview(v, at: 0)
        importedViews[ObjectIdentifier(c)] = v
        status.text = "이 쪽 필기 \(strokes.count)획, 글상자 \(texts.count)개를 그대로 표시"
    }

    /// a text box just added to a page: drawn by the page's own view from now on
    private func adoptText(_ note: PDFAnnotation, on page: PDFPage) {
        let id = ObjectIdentifier(page)
        let b = box(page), r = note.bounds
        note.shouldDisplay = false
        ownTexts[id, default: []].append(ImportedInkView.TextItem(rect: CGRect(x: r.minX - b.minX, y: b.maxY - r.maxY, width: r.width, height: r.height),
                                                                  text: note.contents ?? "", font: note.font ?? textFont, color: note.fontColor ?? .black,
                                                                  alignment: note.alignment, annotation: note))
        hiddenText[id, default: []].append(note)
        if let c = canvases[id] { refreshOwnView(c, page) }
    }

    /// a page's pen strokes (Ink annotations) taken into its canvas: drawn by PencilKit, erasable and movable; they go
    private func takeInk(of page: PDFPage) -> PKDrawing {
        guard page.rotation % 360 == 0 else { return PKDrawing() } // a turned page keeps its ink as it is
        var strokes: [PKStroke] = []
        var taking = Set<ObjectIdentifier>()
        let all = inkItems(of: page)
        for it in all {
            // PencilKit lightens a pen line the faster it was drawn: the time of each point follows the distance from the one before
            var t: TimeInterval = 0
            var prev = it.points[0]
            let points = it.points.enumerated().map { (n, q) -> PKStrokePoint in
                if n > 0 { t += max(0.002, Double(hypot(q.x - prev.x, q.y - prev.y)) / 60) }
                prev = q
                return PKStrokePoint(location: q, timeOffset: t, size: CGSize(width: it.width, height: it.width), opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
            }
            let ink = PKInk(.pen, color: it.color.withAlphaComponent(it.marker ? 0.4 : 1))
            strokes.append(PKStroke(ink: ink, path: PKStrokePath(controlPoints: points, creationDate: Date())))
            taking.insert(ObjectIdentifier(it.annotation))
        }
        for it in all where taking.remove(ObjectIdentifier(it.annotation)) != nil { page.removeAnnotation(it.annotation) }
        taken.insert(ObjectIdentifier(page))
        return PKDrawing(strokes: strokes)
    }

    /// a drawing put onto its page as Ink annotations (the ones added, to take off again after a save)
    private func writeInk(_ drawing: PKDrawing, to page: PDFPage) -> [PDFAnnotation] {
        let b = box(page)
        var added: [PDFAnnotation] = []
        for s in drawing.strokes {
            let pts = s.path.interpolatedPoints(by: .distance(1.5)).map { $0.location.applying(s.transform) }
            guard pts.count >= 2 else { continue }
            let sizes = s.path.map { $0.size.width }
            let width = max(0.5, sizes.isEmpty ? 2 : sizes.reduce(0, +) / CGFloat(sizes.count))
            let a = PDFAnnotation(bounds: b, forType: .ink, withProperties: nil)
            let path = UIBezierPath()
            // the canvas (y down) → PDF space relative to the annotation's bounds
            path.move(to: CGPoint(x: pts[0].x, y: b.height - pts[0].y))
            for q in pts.dropFirst() { path.addLine(to: CGPoint(x: q.x, y: b.height - q.y)) }
            a.add(path)
            let marker = s.ink.inkType == .marker || s.ink.color.cgColor.alpha < 0.99
            a.color = marker ? s.ink.color.withAlphaComponent(0.35) : s.ink.color
            let border = PDFBorder()
            border.lineWidth = width
            a.border = border
            page.addAnnotation(a)
            added.append(a)
        }
        return added
    }

    // MARK: saving

    /// every touched page's ink written as Ink annotations, the file written aside and put in place
    private func save(_ done: @escaping (Bool) -> Void) {
        flushCanvases()
        guard dirty else { done(true); return }
        fullSave(done)
    }

    /// pen strokes only: the changed pages' ink as an update at the end of the file (shim/home/home.ts
    /// __aeNativeSaveInk → pdf-append.ts), a few kilobytes instead of the whole file; the whole write if that fails
    private func fullSave(_ done: @escaping (Bool) -> Void) {
        saving = true
        status.text = "저장 중…"
        view.isUserInteractionEnabled = false
        // a moment for the label to show: the write holds the screen (PDFKit is not to be written while it draws)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [self] in
            let t0 = CACurrentMediaTime()
            var added: [(PDFPage, PDFAnnotation)] = []
            for n in 0..<doc.pageCount {
                guard let page = doc.page(at: n), let drawing = drawings[ObjectIdentifier(page)] else { continue }
                for a in writeInk(drawing, to: page) { added.append((page, a)) }
            }
            let url = URL(fileURLWithPath: path)
            let aside = FileManager.default.temporaryDirectory.appendingPathComponent("ae-\(UUID().uuidString)-\(url.lastPathComponent)")
            // the pages whose own strokes were erased: the page's annotations made to match what is left
            var rebuilt: [ObjectIdentifier: [PDFAnnotation]] = [:]
            for n in 0..<doc.pageCount {
                guard let page = doc.page(at: n) else { continue }
                let id = ObjectIdentifier(page)
                for a in deletedTexts[id] ?? [] { page.removeAnnotation(a); hiddenText[id]?.removeAll { $0 === a } }
                deletedTexts[id] = nil
                guard ownInkEdited.contains(id), let model = ownInkModel[id] else { continue }
                for a in hiddenInk[id] ?? [] { page.removeAnnotation(a) }
                var list: [PDFAnnotation] = []
                for st in model where st.points.count >= 2 { let a = makeInk(st, page: page); page.addAnnotation(a); list.append(a) }
                rebuilt[id] = list
                hiddenInk[id] = list
            }
            ownInkEdited.removeAll()
            for list in hiddenInk.values { for a in list { a.shouldDisplay = true } } // the file keeps them visible
            for list in hiddenText.values { for a in list { a.shouldDisplay = true } }
            var ok = doc.write(to: aside)
            for list in hiddenInk.values { for a in list { a.shouldDisplay = false } }
            for list in hiddenText.values { for a in list { a.shouldDisplay = false } }
            let tw = CACurrentMediaTime()
            if ok {
                do { try AEPdfNative.replace(aside, url, coordinated: coordinated) } catch {
                    ok = false
                    AEPdfNative.note("필기 화면 저장 실패: \(error.localizedDescription)")
                }
            } else { try? FileManager.default.removeItem(at: aside) }
            // the strokes stay the canvases' (drawn once, still erasable): out of the pages again
            for (page, a) in added { page.removeAnnotation(a) }
            view.isUserInteractionEnabled = true
            saving = false
            stamp = fileStamp()
            if ok { dirty = false; structural = false; inkChanged.removeAll(); status.text = "저장됨"; tell("saved"); reportState() } else { status.text = "저장 실패" }
            Perf.lastSaveMs = (CACurrentMediaTime() - t0) * 1000
            Perf.lastSaveBytes = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0
            AEPdfNative.note("필기 화면 저장: \(added.count)획, 쓰기 \(Int((tw - t0) * 1000)) ms · 바꾸기 \(Int((CACurrentMediaTime() - tw) * 1000)) ms")
            if !ok {
                let alert = UIAlertController(title: "저장하지 못했습니다", message: "다시 시도하거나 편집기에서 저장해 보세요.", preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "확인", style: .default))
                present(alert, animated: true)
            }
            done(ok)
        }
    }
}

// MARK: 목차 · 양식 · 서명 · 페이지 순서 (the panels are in AllEditorPdfPanels.swift)

@available(iOS 16.0, *)
extension NoteController {
    private func presentPanel(_ vc: UIViewController) {
        let nav = UINavigationController(rootViewController: vc)
        nav.modalPresentationStyle = .formSheet
        present(nav, animated: true)
    }

    private func currentIndex() -> Int { pdfView.currentPage.map { doc.index(for: $0) } ?? 0 }

    // 목차: the whole outline, to go to, add to (the page on screen), rename and take out of
    func showOutline() {
        let o = AEOutlineController(doc: doc, currentPage: currentIndex())
        o.onGo = { [weak self] node in self?.go(node) }
        o.onChanged = { [weak self] in self?.markDirty() }
        o.onAdd = { [weak self] title in self?.addOutline(title) }
        presentPanel(o)
    }

    private func addOutline(_ title: String) {
        guard let page = pdfView.currentPage else { return }
        let root = doc.outlineRoot ?? PDFOutline()
        if doc.outlineRoot == nil { doc.outlineRoot = root }
        let o = PDFOutline()
        o.label = title
        o.destination = PDFDestination(page: page, at: CGPoint(x: 0, y: page.bounds(for: .mediaBox).maxY))
        // in page order among the top-level entries
        let idx = doc.index(for: page)
        var at = root.numberOfChildren
        for k in 0..<root.numberOfChildren {
            guard let c = root.child(at: k) else { continue }
            let p = c.destination?.page ?? (c.action as? PDFActionGoTo)?.destination.page
            if let p, doc.index(for: p) > idx { at = k; break }
        }
        root.insertChild(o, at: at)
        markDirty()
    }

    // 양식: the fields in a list to fill, and ◀ ▶ through them on the page
    func showForms() {
        let f = AEFormsController(doc: doc)
        f.onGo = { [weak self] page, a in self?.goField(page, a) }
        f.onChanged = { [weak self] in self?.markDirty(); self?.pdfView.setNeedsDisplay() }
        presentPanel(f)
    }

    private func goField(_ page: PDFPage, _ a: PDFAnnotation) {
        formFocus?.isHighlighted = false
        formFocus = a
        a.isHighlighted = true
        pdfView.go(to: a.bounds.insetBy(dx: -40, dy: -60), on: page)
        pdfView.setNeedsDisplay()
    }

    func focusField(_ dir: Int) {
        guard let cur = pdfView.currentPage, doc.pageCount > 0 else { return }
        var n = doc.index(for: cur)
        var after: PDFAnnotation? = (formFocus?.page === cur) ? formFocus : nil
        for _ in 0..<min(doc.pageCount, 300) {
            guard let p = doc.page(at: n) else { break }
            var list = AEFormsController.widgets(on: p)
            if dir < 0 { list.reverse() }
            if let a = after, let i = list.firstIndex(where: { $0 === a }) { list = Array(list.dropFirst(i + 1)) }
            if let hit = list.first { goField(p, hit); return }
            after = nil
            n = (n + (dir < 0 ? -1 : 1) + doc.pageCount) % doc.pageCount
        }
        status.text = "양식 칸이 없습니다"
    }

    // 서명: written once and kept, put on the page shown as pen strokes (the lasso moves and resizes it)
    func signTapped() {
        guard let saved = AESignatureController.saved() else { newSignature(); return }
        let s = UIAlertController(title: "서명", message: "손글씨 서명을 지금 보는 쪽에 넣습니다.", preferredStyle: .actionSheet)
        s.addAction(UIAlertAction(title: "저장한 서명 넣기", style: .default) { [weak self] _ in self?.placeSignature(saved) })
        s.addAction(UIAlertAction(title: "새 서명 쓰기", style: .default) { [weak self] _ in self?.newSignature() })
        s.addAction(UIAlertAction(title: "취소", style: .cancel))
        s.popoverPresentationController?.sourceView = pdfView
        s.popoverPresentationController?.sourceRect = CGRect(x: pdfView.bounds.midX, y: pdfView.bounds.midY, width: 1, height: 1)
        present(s, animated: true)
    }

    private func newSignature() {
        let c = AESignatureController()
        c.onUse = { [weak self] d in self?.placeSignature(d) }
        presentPanel(c)
    }

    private func placeSignature(_ d: PKDrawing) {
        guard let page = pdfView.currentPage, !d.strokes.isEmpty else { return }
        let b = box(page)
        let src = d.bounds
        guard src.width > 1, src.height > 1 else { return }
        let k = min(b.width * 0.3, 220) / src.width
        // the middle of what is on screen, in the canvas' coordinates (the page's box, y down)
        let mid = pdfView.convert(CGPoint(x: pdfView.bounds.midX, y: pdfView.bounds.midY), to: page)
        let ox = (mid.x - b.minX) - src.width * k / 2, oy = (b.maxY - mid.y) - src.height * k / 2
        var strokes: [PKStroke] = []
        for s in d.strokes {
            let pts = s.path.map { p -> PKStrokePoint in
                let q = p.location.applying(s.transform)
                return PKStrokePoint(location: CGPoint(x: ox + (q.x - src.minX) * k, y: oy + (q.y - src.minY) * k), timeOffset: p.timeOffset,
                                     size: CGSize(width: max(1.2, p.size.width * k), height: max(1.2, p.size.height * k)),
                                     opacity: p.opacity, force: p.force, azimuth: p.azimuth, altitude: p.altitude)
            }
            strokes.append(PKStroke(ink: s.ink, path: PKStrokePath(controlPoints: pts, creationDate: Date())))
        }
        let add = PKDrawing(strokes: strokes)
        let id = ObjectIdentifier(page)
        if let c = canvases[id] {
            var cur = c.drawing
            cur.append(add)
            c.drawing = cur
            inkDirty(c)
        } else {
            var cur = drawings[id] ?? takeInk(of: page)
            cur.append(add)
            drawings[id] = cur
            inkChanged.insert(id)
            markDirty(structural: false)
        }
        status.text = "서명을 넣었습니다 — 올가미로 옮기고 크기를 바꿀 수 있습니다"
        reportState()
    }

    // 페이지 순서: the pages as pictures, dragged into order
    func showOrganizer() {
        flushCanvases()
        let o = AEPageOrganizer(doc: doc, current: currentIndex())
        o.onMoved = { [weak self] in self?.markDirty(); self?.pageChanged() }
        o.onGo = { [weak self] page in self?.pdfView.go(to: page) }
        o.onRotate = { [weak self] page, deg in self?.rotate(page, deg) }
        o.onDuplicate = { [weak self] page in self?.duplicatePage(page) }
        o.onRemove = { [weak self] page in self?.removePageNow(page) }
        presentPanel(o)
    }
}


/// a page's own pen strokes, drawn with Core Graphics at the scale the page is shown at: sharp, in their own colors
/// numbers for the 진단 screen
enum Perf {
    static var lastDrawMs = 0.0, maxDrawMs = 0.0
    static var lastSaveMs = 0.0, lastSaveBytes = 0
}

final class ImportedInkView: UIView {
    struct Stroke { let points: [CGPoint]; let width: CGFloat; let color: UIColor; let marker: Bool }
    /// each stroke's box, found once when the strokes change: what lies outside the part being drawn is skipped
    private var boxes: [CGRect] = []
    var strokes: [Stroke] = [] {
        didSet {
            boxes = strokes.map { s in
                var r = CGRect.null
                for q in s.points { r = r.union(CGRect(x: q.x, y: q.y, width: 0, height: 0)) }
                return r.isNull ? r : r.insetBy(dx: -s.width - 1, dy: -s.width - 1)
            }
            setNeedsDisplay()
        }
    }
    struct TextItem { let rect: CGRect; let text: String; let font: UIFont; let color: UIColor; let alignment: NSTextAlignment; let annotation: PDFAnnotation }
    var texts: [TextItem] = [] { didSet { setNeedsDisplay() } }
    /// the lasso: the strokes chosen (by index), how far they are being dragged, and the path being drawn
    var selection = Set<Int>() { didSet { setNeedsDisplay() } }
    var selectionOffset = CGPoint.zero { didSet { setNeedsDisplay() } }
    var lassoPath: [CGPoint] = [] { didSet { setNeedsDisplay() } }
    var selectionRotation: CGFloat = 0 { didSet { setNeedsDisplay() } }
    /// the chosen strokes' box (before they are moved or turned)
    var selectionBounds: CGRect {
        var r = CGRect.null
        for i in selection where i < strokes.count { for q in strokes[i].points { r = r.union(CGRect(x: q.x, y: q.y, width: 0, height: 0)) } }
        return r
    }
    /// a point of a chosen stroke as it is shown now (turned about the box's middle, then moved)
    func shown(_ q: CGPoint, center c: CGPoint) -> CGPoint {
        let co = cos(selectionRotation), si = sin(selectionRotation)
        let dx = q.x - c.x, dy = q.y - c.y
        return CGPoint(x: c.x + dx * co - dy * si + selectionOffset.x, y: c.y + dx * si + dy * co + selectionOffset.y)
    }
    /// the round handle above the chosen strokes: dragging it turns them
    var handlePoint: CGPoint? {
        let b = selectionBounds
        guard !b.isNull else { return nil }
        return shown(CGPoint(x: b.midX, y: b.minY - 40), center: CGPoint(x: b.midX, y: b.midY))
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
        contentMode = .redraw
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        let t0 = CACurrentMediaTime()
        defer { Perf.lastDrawMs = (CACurrentMediaTime() - t0) * 1000; Perf.maxDrawMs = max(Perf.maxDrawMs, Perf.lastDrawMs) }
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        let sb = selectionBounds
        let center = CGPoint(x: sb.midX, y: sb.midY)
        // strokes of one color and width are put into one path (a few calls instead of thousands); the ones outside the drawn part are left out
        var pending: [Int] = []
        func flush() {
            guard let f = pending.first else { return }
            ctx.setStrokeColor(strokes[f].color.withAlphaComponent(strokes[f].marker ? 0.4 : 1).cgColor)
            ctx.setLineWidth(strokes[f].width)
            ctx.beginPath()
            for i in pending {
                let s = strokes[i]
                ctx.move(to: s.points[0])
                for q in s.points.dropFirst() { ctx.addLine(to: q) }
            }
            ctx.strokePath()
            pending = []
        }
        for (i, s) in strokes.enumerated() where s.points.count >= 2 {
            if selection.contains(i) {
                flush()
                ctx.setStrokeColor(s.color.withAlphaComponent(s.marker ? 0.4 : 1).cgColor)
                ctx.setLineWidth(s.width)
                ctx.beginPath()
                let pts = s.points.map { shown($0, center: center) }
                ctx.move(to: pts[0])
                for q in pts.dropFirst() { ctx.addLine(to: q) }
                ctx.strokePath()
                continue
            }
            if i < boxes.count, !boxes[i].intersects(rect) { continue }
            // a marker's see-through lines would darken where they cross inside one path: each goes alone
            if s.marker { flush(); pending = [i]; flush(); continue }
            if let f = pending.first, strokes[f].width != s.width || !strokes[f].color.isEqual(s.color) || strokes[f].marker { flush() }
            pending.append(i)
        }
        flush()
        let blue = UIColor.systemBlue
        if !sb.isNull {
            let r = sb.insetBy(dx: -6, dy: -6)
            let corners = [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY), CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY)].map { shown($0, center: center) }
            ctx.setStrokeColor(blue.cgColor); ctx.setLineWidth(1.2); ctx.setLineDash(phase: 0, lengths: [5, 4])
            ctx.beginPath(); ctx.move(to: corners[0]); for q in corners.dropFirst() { ctx.addLine(to: q) }; ctx.closePath(); ctx.strokePath()
            ctx.setLineDash(phase: 0, lengths: [])
            if let h = handlePoint {
                let top = shown(CGPoint(x: sb.midX, y: r.minY), center: center)
                ctx.setLineWidth(1.2); ctx.beginPath(); ctx.move(to: top); ctx.addLine(to: h); ctx.strokePath()
                ctx.setFillColor(UIColor.white.cgColor); ctx.fillEllipse(in: CGRect(x: h.x - 9, y: h.y - 9, width: 18, height: 18))
                ctx.setStrokeColor(blue.cgColor); ctx.setLineWidth(2); ctx.strokeEllipse(in: CGRect(x: h.x - 9, y: h.y - 9, width: 18, height: 18))
            }
        }
        if lassoPath.count >= 2 {
            ctx.setStrokeColor(blue.cgColor); ctx.setLineWidth(1.5); ctx.setLineDash(phase: 0, lengths: [6, 4])
            ctx.beginPath(); ctx.move(to: lassoPath[0])
            for q in lassoPath.dropFirst() { ctx.addLine(to: q) }
            ctx.strokePath()
            ctx.setLineDash(phase: 0, lengths: [])
        }
        for t in texts {
            let para = NSMutableParagraphStyle()
            para.alignment = t.alignment
            (t.text as NSString).draw(in: t.rect.insetBy(dx: 2, dy: 2), withAttributes: [.font: t.font, .foregroundColor: t.color, .paragraphStyle: para])
        }
    }
}


/// sees the Pencil touch the page (it never takes the touch): tells when it goes down and when it lifts
final class PencilTouchHold: UIGestureRecognizer {
    var began: () -> Void = {}
    var ended: () -> Void = {}

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        allowedTouchTypes = [NSNumber(value: UITouch.TouchType.pencil.rawValue)]
    }
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) { began() }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { ended() }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { ended() }
}


struct TextFormat { var text: String; var size: CGFloat; var bold: Bool; var color: UIColor; var alignment: NSTextAlignment }

/// the text box's format sheet: the text, size, bold, color, alignment; changes go through at once
final class TextFormatController: UIViewController, UITextViewDelegate {
    var onChange: (TextFormat) -> Void = { _ in }
    var onDelete: () -> Void = {}
    private var format: TextFormat
    private let colors: [UIColor]
    private let textView = UITextView()
    private let sizeLabel = UILabel()

    init(format: TextFormat, colors: [UIColor]) {
        self.format = format
        self.colors = colors
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        textView.text = format.text
        textView.font = .systemFont(ofSize: 17)
        textView.layer.borderColor = UIColor.separator.cgColor
        textView.layer.borderWidth = 1
        textView.layer.cornerRadius = 8
        textView.delegate = self
        let stepper = UIStepper()
        stepper.minimumValue = 8; stepper.maximumValue = 96; stepper.stepValue = 1
        stepper.value = Double(format.size)
        stepper.addAction(UIAction { [weak self] a in
            guard let self, let s = a.sender as? UIStepper else { return }
            self.format.size = CGFloat(s.value); self.sizeLabel.text = "크기 \(Int(s.value))"; self.onChange(self.format)
        }, for: .valueChanged)
        sizeLabel.text = "크기 \(Int(format.size))"
        let sizeRow = UIStackView(arrangedSubviews: [sizeLabel, UIView(), stepper]); sizeRow.alignment = .center
        let bold = UISwitch(); bold.isOn = format.bold
        bold.addAction(UIAction { [weak self] a in
            guard let self, let s = a.sender as? UISwitch else { return }
            self.format.bold = s.isOn; self.onChange(self.format)
        }, for: .valueChanged)
        let boldLabel = UILabel(); boldLabel.text = "굵게"
        let boldRow = UIStackView(arrangedSubviews: [boldLabel, UIView(), bold]); boldRow.alignment = .center
        let align = UISegmentedControl(items: ["왼쪽", "가운데", "오른쪽"])
        align.selectedSegmentIndex = format.alignment == .center ? 1 : (format.alignment == .right ? 2 : 0)
        align.addAction(UIAction { [weak self] a in
            guard let self, let s = a.sender as? UISegmentedControl else { return }
            self.format.alignment = [NSTextAlignment.left, .center, .right][s.selectedSegmentIndex]; self.onChange(self.format)
        }, for: .valueChanged)
        let colorRow = UIStackView(); colorRow.spacing = 10; colorRow.alignment = .center
        for col in colors {
            let b = UIButton(primaryAction: UIAction { [weak self] _ in
                guard let self else { return }
                self.format.color = col; self.onChange(self.format)
                colorRow.arrangedSubviews.forEach { $0.layer.borderWidth = 1 }
            })
            b.backgroundColor = col; b.layer.cornerRadius = 15; b.layer.borderWidth = 1; b.layer.borderColor = UIColor.systemGray.cgColor
            b.widthAnchor.constraint(equalToConstant: 30).isActive = true; b.heightAnchor.constraint(equalToConstant: 30).isActive = true
            colorRow.addArrangedSubview(b)
        }
        let delete = UIButton(configuration: { var c = UIButton.Configuration.tinted(); c.title = "글상자 지우기"; c.baseForegroundColor = .systemRed; c.baseBackgroundColor = .systemRed; return c }(),
                              primaryAction: UIAction { [weak self] _ in self?.onDelete(); self?.dismiss(animated: true) })
        let stack = UIStackView(arrangedSubviews: [textView, sizeRow, boldRow, align, colorRow, delete])
        stack.axis = .vertical; stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 18), stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -18),
            textView.heightAnchor.constraint(equalToConstant: 100),
        ])
    }

    func textViewDidChange(_ tv: UITextView) { format.text = tv.text; onChange(format) }
}


/// a text box's format kept in the annotation's name: PDFKit gives back a black default font after a save
enum TextTag {
    static func encode(color: UIColor, size: CGFloat, bold: Bool, alignment: NSTextAlignment) -> String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        return String(format: "MGN|c=%.4f,%.4f,%.4f,%.4f|s=%.1f|b=%d|a=%d", r, g, b, a, size, bold ? 1 : 0, alignment.rawValue)
    }

    static func decode(_ s: String?) -> (color: UIColor, size: CGFloat, bold: Bool, alignment: NSTextAlignment)? {
        guard let s, s.hasPrefix("MGN|") else { return nil }
        var color: UIColor?, size: CGFloat = 16, bold = false, align = NSTextAlignment.left
        for part in s.split(separator: "|").dropFirst() {
            let kv = part.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { continue }
            switch kv[0] {
            case "c":
                let v = kv[1].split(separator: ",").compactMap { Double($0) }
                if v.count == 4 { color = UIColor(red: v[0], green: v[1], blue: v[2], alpha: v[3]) }
            case "s": size = CGFloat(Double(kv[1]) ?? 16)
            case "b": bold = kv[1] == "1"
            case "a": align = NSTextAlignment(rawValue: Int(kv[1]) ?? 0) ?? .left
            default: break
            }
        }
        guard let color else { return nil }
        return (color, size, bold, align)
    }
}
