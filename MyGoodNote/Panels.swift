import PDFKit
import PencilKit
import UIKit

// Panels of the native PDF writing screen (AllEditorPdfNative.swift): 목차, 양식 칸, 서명, 페이지 순서.
// They work on the PDFDocument the screen shows and tell it, through closures, what changed; the screen marks the file
// unsaved and writes it with its full save (PDFDocument.write keeps the outline and the form values).

// MARK: 목차 (outline)

final class AEOutlineController: UITableViewController {
    private struct Row { let node: PDFOutline; let depth: Int; let key: String }
    private let doc: PDFDocument
    private let currentPage: Int
    private var rows: [Row] = []
    private var open = Set<String>()
    var onGo: ((PDFOutline) -> Void)?
    var onChanged: (() -> Void)?
    var onAdd: ((String) -> Void)?

    init(doc: PDFDocument, currentPage: Int) {
        self.doc = doc
        self.currentPage = currentPage
        super.init(style: .insetGrouped)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "목차"
        navigationItem.leftBarButtonItem = UIBarButtonItem(title: "닫기", style: .done, target: self, action: #selector(closeTapped))
        navigationItem.rightBarButtonItem = UIBarButtonItem(image: UIImage(systemName: "plus"), style: .plain, target: self, action: #selector(addTapped))
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "c")
        if let root = doc.outlineRoot { for k in 0..<root.numberOfChildren { open.insert("\(k)") } } // the second level shows
        refresh()
    }

    private func refresh() {
        rows = []
        if let root = doc.outlineRoot {
            func walk(_ o: PDFOutline, _ depth: Int, _ prefix: String) {
                for k in 0..<o.numberOfChildren {
                    guard rows.count < 5000, let c = o.child(at: k) else { continue }
                    let key = prefix.isEmpty ? "\(k)" : "\(prefix).\(k)"
                    rows.append(Row(node: c, depth: depth, key: key))
                    if c.numberOfChildren > 0, open.contains(key) { walk(c, depth + 1, key) }
                }
            }
            walk(root, 0, "")
        }
        let empty = UILabel()
        empty.text = "목차가 없습니다.\n+ 로 지금 보는 쪽을 목차에 넣을 수 있습니다."
        empty.numberOfLines = 0
        empty.textAlignment = .center
        empty.textColor = .secondaryLabel
        tableView.backgroundView = rows.isEmpty ? empty : nil
        tableView.reloadData()
    }

    private func pageOf(_ o: PDFOutline) -> PDFPage? {
        if let d = o.destination { return d.page }
        if let a = o.action as? PDFActionGoTo { return a.destination.page }
        return nil
    }

    @objc private func closeTapped() { dismiss(animated: true) }

    @objc private func addTapped() {
        let a = UIAlertController(title: "목차에 넣기", message: "지금 보는 쪽(\(currentPage + 1)쪽)이 목차에 들어갑니다.", preferredStyle: .alert)
        a.addTextField { $0.text = "책갈피 · \(self.currentPage + 1)쪽" }
        a.addAction(UIAlertAction(title: "취소", style: .cancel))
        a.addAction(UIAlertAction(title: "넣기", style: .default) { [weak self, weak a] _ in
            let t = (a?.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespaces)
            guard let self, !t.isEmpty else { return }
            self.onAdd?(t)
            self.refresh()
        })
        present(a, animated: true)
    }

    @objc private func toggle(_ b: UIButton) {
        guard b.tag >= 0, b.tag < rows.count else { return }
        let key = rows[b.tag].key
        if open.contains(key) { open.remove(key) } else { open.insert(key) }
        refresh()
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { rows.count }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "c", for: indexPath)
        let r = rows[indexPath.row]
        var cfg = cell.defaultContentConfiguration()
        cfg.text = String(repeating: "      ", count: r.depth) + (r.node.label ?? "—")
        if let p = pageOf(r.node) { cfg.secondaryText = "\(doc.index(for: p) + 1)쪽" }
        cfg.prefersSideBySideTextAndSecondaryText = true
        cell.contentConfiguration = cfg
        if r.node.numberOfChildren > 0 {
            let b = UIButton(type: .system)
            b.setImage(UIImage(systemName: open.contains(r.key) ? "chevron.down" : "chevron.right"), for: .normal)
            b.frame = CGRect(x: 0, y: 0, width: 40, height: 40)
            b.tag = indexPath.row
            b.addTarget(self, action: #selector(toggle(_:)), for: .touchUpInside)
            cell.accessoryView = b
        } else {
            cell.accessoryView = nil
        }
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let node = rows[indexPath.row].node
        dismiss(animated: true) { [weak self] in self?.onGo?(node) }
    }

    override func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        let node = rows[indexPath.row].node
        let del = UIContextualAction(style: .destructive, title: "지우기") { [weak self] _, _, done in
            node.removeFromParent()
            self?.refresh()
            self?.onChanged?()
            done(true)
        }
        let ren = UIContextualAction(style: .normal, title: "이름") { [weak self] _, _, done in
            self?.rename(node)
            done(true)
        }
        ren.backgroundColor = .systemBlue
        return UISwipeActionsConfiguration(actions: [del, ren])
    }

    private func rename(_ node: PDFOutline) {
        let a = UIAlertController(title: "이름 바꾸기", message: nil, preferredStyle: .alert)
        a.addTextField { $0.text = node.label }
        a.addAction(UIAlertAction(title: "취소", style: .cancel))
        a.addAction(UIAlertAction(title: "바꾸기", style: .default) { [weak self, weak a] _ in
            let t = (a?.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespaces)
            guard let self, !t.isEmpty else { return }
            node.label = t
            self.refresh()
            self.onChanged?()
        })
        present(a, animated: true)
    }
}

// MARK: 양식 칸 (form fields: a list to fill in, checkboxes and choices set with a tap)

final class AEFormsController: UITableViewController {
    private struct Field { let page: PDFPage; let annot: PDFAnnotation }
    private let doc: PDFDocument
    private var fields: [Field] = []
    private var scanned = 0
    var onGo: ((PDFPage, PDFAnnotation) -> Void)?
    var onChanged: (() -> Void)?

    init(doc: PDFDocument) {
        self.doc = doc
        super.init(style: .insetGrouped)
    }
    required init?(coder: NSCoder) { fatalError() }

    static func widgets(on page: PDFPage) -> [PDFAnnotation] {
        let list = page.annotations.filter { $0.type == "Widget" && $0.widgetFieldType != .signature }
        // reading order: top to bottom, then left to right
        return list.sorted { a, b in
            if abs(a.bounds.maxY - b.bounds.maxY) > 4 { return a.bounds.maxY > b.bounds.maxY }
            return a.bounds.minX < b.bounds.minX
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "양식 칸"
        navigationItem.leftBarButtonItem = UIBarButtonItem(title: "닫기", style: .done, target: self, action: #selector(closeTapped))
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "c")
        scanMore()
    }

    @objc private func closeTapped() { dismiss(animated: true) }

    /// the pages are looked through a few at a time (a book of thousands of pages must not hold the screen)
    private func scanMore() {
        let end = min(doc.pageCount, scanned + 25)
        if scanned < end {
            for n in scanned..<end {
                guard let p = doc.page(at: n) else { continue }
                for a in AEFormsController.widgets(on: p) { fields.append(Field(page: p, annot: a)) }
            }
        }
        scanned = end
        let more = scanned < doc.pageCount
        navigationItem.title = more ? "양식 칸 · \(fields.count)개 (\(scanned)/\(doc.pageCount)쪽 찾는 중)" : "양식 칸 · \(fields.count)개"
        let empty = UILabel()
        empty.text = more ? "찾는 중…" : "이 문서에는 채울 양식 칸이 없습니다."
        empty.textColor = .secondaryLabel
        empty.textAlignment = .center
        tableView.backgroundView = fields.isEmpty ? empty : nil
        tableView.reloadData()
        if more { DispatchQueue.main.async { [weak self] in self?.scanMore() } }
    }

    private func kind(_ a: PDFAnnotation) -> String {
        if a.widgetFieldType == .button {
            return a.widgetControlType == .radioButtonControl ? "선택" : a.widgetControlType == .checkBoxControl ? "체크" : "버튼"
        }
        if a.widgetFieldType == .choice { return "목록" }
        return "글"
    }

    private func value(_ a: PDFAnnotation) -> String {
        if a.widgetFieldType == .button { return a.buttonWidgetState == .onState ? "✓" : "" }
        return a.widgetStringValue ?? ""
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { fields.count }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "c", for: indexPath)
        let f = fields[indexPath.row]
        var cfg = cell.defaultContentConfiguration()
        cfg.text = "\(kind(f.annot)) · \(f.annot.fieldName ?? "(이름 없음)")"
        let v = value(f.annot)
        cfg.secondaryText = "\(doc.index(for: f.page) + 1)쪽" + (v.isEmpty ? "" : " · \(v)")
        cell.contentConfiguration = cfg
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let f = fields[indexPath.row]
        let a = f.annot
        if a.isReadOnly { return }
        if a.widgetFieldType == .button {
            switch a.widgetControlType {
            case .checkBoxControl:
                a.buttonWidgetState = a.buttonWidgetState == .onState ? .offState : .onState
            case .radioButtonControl:
                for o in fields where o.page === f.page && o.annot.widgetControlType == .radioButtonControl && o.annot.fieldName == a.fieldName {
                    o.annot.buttonWidgetState = .offState
                }
                a.buttonWidgetState = .onState
            default: return
            }
            tableView.reloadRows(at: [indexPath], with: .none)
            onChanged?()
        } else if a.widgetFieldType == .choice, let choices = a.choices, !choices.isEmpty {
            let s = UIAlertController(title: a.fieldName, message: nil, preferredStyle: .actionSheet)
            for c in choices {
                s.addAction(UIAlertAction(title: c, style: .default) { [weak self] _ in
                    a.widgetStringValue = c
                    self?.tableView.reloadRows(at: [indexPath], with: .none)
                    self?.onChanged?()
                })
            }
            s.addAction(UIAlertAction(title: "취소", style: .cancel))
            s.popoverPresentationController?.sourceView = tableView
            s.popoverPresentationController?.sourceRect = tableView.rectForRow(at: indexPath)
            present(s, animated: true)
        } else {
            let al = UIAlertController(title: a.fieldName ?? "양식 칸", message: "\(doc.index(for: f.page) + 1)쪽", preferredStyle: .alert)
            al.addTextField { $0.text = a.widgetStringValue }
            al.addAction(UIAlertAction(title: "취소", style: .cancel))
            al.addAction(UIAlertAction(title: "넣기", style: .default) { [weak self, weak al] _ in
                a.widgetStringValue = al?.textFields?.first?.text ?? ""
                self?.tableView.reloadRows(at: [indexPath], with: .none)
                self?.onChanged?()
            })
            present(al, animated: true)
        }
    }

    override func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        let f = fields[indexPath.row]
        let go = UIContextualAction(style: .normal, title: "보기") { [weak self] _, _, done in
            self?.dismiss(animated: true) { self?.onGo?(f.page, f.annot) }
            done(true)
        }
        go.backgroundColor = .systemBlue
        return UISwipeActionsConfiguration(actions: [go])
    }
}

// MARK: 서명 (a handwritten signature: written once, kept, put on a page as pen strokes)

final class AESignatureController: UIViewController {
    private let canvas = PKCanvasView()
    private static let key = "ae.pdf.signature"
    var onUse: ((PKDrawing) -> Void)?

    static func saved() -> PKDrawing? {
        guard let d = UserDefaults.standard.data(forKey: key), let dr = try? PKDrawing(data: d), !dr.strokes.isEmpty else { return nil }
        return dr
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "서명 쓰기"
        view.backgroundColor = .systemBackground
        overrideUserInterfaceStyle = .light
        navigationItem.leftBarButtonItem = UIBarButtonItem(title: "취소", style: .plain, target: self, action: #selector(cancelTapped))
        navigationItem.rightBarButtonItems = [
            UIBarButtonItem(title: "사용", style: .done, target: self, action: #selector(useTapped)),
            UIBarButtonItem(title: "지우기", style: .plain, target: self, action: #selector(clearTapped)),
        ]
        let hint = UILabel()
        hint.text = "아래 칸에 서명을 쓰세요 (손가락이나 펜슬). 저장해 두었다가 다음에도 쓸 수 있습니다."
        hint.font = .systemFont(ofSize: 13)
        hint.textColor = .secondaryLabel
        hint.numberOfLines = 0
        let colors = UISegmentedControl(items: ["검정", "파랑"])
        colors.selectedSegmentIndex = 0
        colors.addTarget(self, action: #selector(colorChanged(_:)), for: .valueChanged)
        canvas.drawingPolicy = .anyInput
        canvas.backgroundColor = .white
        canvas.layer.cornerRadius = 10
        canvas.layer.borderWidth = 1
        canvas.layer.borderColor = UIColor.separator.cgColor
        canvas.tool = PKInkingTool(.pen, color: .black, width: 3)
        let stack = UIStackView(arrangedSubviews: [hint, colors, canvas])
        stack.axis = .vertical
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            stack.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -12),
            canvas.heightAnchor.constraint(greaterThanOrEqualToConstant: 220),
        ])
    }

    @objc private func colorChanged(_ s: UISegmentedControl) {
        canvas.tool = PKInkingTool(.pen, color: s.selectedSegmentIndex == 1 ? UIColor(red: 0.1, green: 0.2, blue: 0.7, alpha: 1) : .black, width: 3)
    }
    @objc private func cancelTapped() { dismiss(animated: true) }
    @objc private func clearTapped() { canvas.drawing = PKDrawing() }
    @objc private func useTapped() {
        let d = canvas.drawing
        guard !d.strokes.isEmpty else { return }
        UserDefaults.standard.set(d.dataRepresentation(), forKey: AESignatureController.key)
        dismiss(animated: true) { [weak self] in self?.onUse?(d) }
    }
}

// MARK: 페이지 순서 (the pages as pictures: press and drag to move, press-and-hold menu to turn, copy, delete)

final class AEOrganizerCell: UICollectionViewCell {
    let image = UIImageView()
    let number = UILabel()
    override init(frame: CGRect) {
        super.init(frame: frame)
        image.contentMode = .scaleAspectFit
        image.backgroundColor = UIColor(white: 0.93, alpha: 1)
        image.layer.borderWidth = 1
        image.layer.borderColor = UIColor.separator.cgColor
        number.font = .systemFont(ofSize: 12, weight: .medium)
        number.textAlignment = .center
        number.textColor = .secondaryLabel
        for v in [image, number] { v.translatesAutoresizingMaskIntoConstraints = false; contentView.addSubview(v) }
        NSLayoutConstraint.activate([
            image.topAnchor.constraint(equalTo: contentView.topAnchor),
            image.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            image.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            number.topAnchor.constraint(equalTo: image.bottomAnchor, constant: 2),
            number.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            number.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            number.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            number.heightAnchor.constraint(equalToConstant: 16),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
}

final class AEPageOrganizer: UIViewController, UICollectionViewDataSource, UICollectionViewDelegate {
    private let doc: PDFDocument
    private let current: Int
    private let thumbs = NSCache<PDFPage, UIImage>()
    private var grid: UICollectionView!
    var onMoved: (() -> Void)?
    var onGo: ((PDFPage) -> Void)?
    var onRotate: ((PDFPage, Int) -> Void)?
    var onDuplicate: ((PDFPage) -> Void)?
    var onRemove: ((PDFPage) -> Void)?

    init(doc: PDFDocument, current: Int) {
        self.doc = doc
        self.current = current
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        navigationItem.leftBarButtonItem = UIBarButtonItem(title: "닫기", style: .done, target: self, action: #selector(closeTapped))
        updateTitle()
        let layout = UICollectionViewFlowLayout()
        layout.itemSize = CGSize(width: 112, height: 166)
        layout.minimumInteritemSpacing = 14
        layout.minimumLineSpacing = 14
        layout.sectionInset = UIEdgeInsets(top: 16, left: 16, bottom: 24, right: 16)
        grid = UICollectionView(frame: .zero, collectionViewLayout: layout)
        grid.translatesAutoresizingMaskIntoConstraints = false
        grid.backgroundColor = .systemBackground
        grid.dataSource = self
        grid.delegate = self
        grid.register(AEOrganizerCell.self, forCellWithReuseIdentifier: "p")
        view.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: view.topAnchor),
            grid.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            grid.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            grid.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        grid.addGestureRecognizer(UILongPressGestureRecognizer(target: self, action: #selector(longPress(_:))))
        if current > 0, current < doc.pageCount {
            DispatchQueue.main.async { [weak self] in self?.grid.scrollToItem(at: IndexPath(item: self?.current ?? 0, section: 0), at: .centeredVertically, animated: false) }
        }
    }

    private func updateTitle() { navigationItem.title = "페이지 순서 · \(doc.pageCount)쪽 (길게 눌러 끌기)" }

    @objc private func closeTapped() { dismiss(animated: true) }

    @objc private func longPress(_ g: UILongPressGestureRecognizer) {
        switch g.state {
        case .began:
            guard let ip = grid.indexPathForItem(at: g.location(in: grid)) else { return }
            grid.beginInteractiveMovementForItem(at: ip)
        case .changed:
            grid.updateInteractiveMovementTargetPosition(g.location(in: grid))
        case .ended:
            grid.endInteractiveMovement()
        default:
            grid.cancelInteractiveMovement()
        }
    }

    private func thumb(_ page: PDFPage) -> UIImage {
        if let t = thumbs.object(forKey: page) { return t }
        let t = page.thumbnail(of: CGSize(width: 224, height: 332), for: .cropBox)
        thumbs.setObject(t, forKey: page)
        return t
    }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int { doc.pageCount }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "p", for: indexPath) as! AEOrganizerCell
        cell.number.text = "\(indexPath.item + 1)"
        cell.image.image = nil
        if let page = doc.page(at: indexPath.item) {
            if let t = thumbs.object(forKey: page) {
                cell.image.image = t
            } else {
                // one picture per turn of the run loop: a book of thousands of pages scrolls without a stall
                DispatchQueue.main.async { [weak self, weak cell] in
                    guard let self, let cell, let ip = collectionView.indexPath(for: cell), self.doc.page(at: ip.item) === page else { return }
                    cell.image.image = self.thumb(page)
                }
            }
        }
        return cell
    }

    func collectionView(_ collectionView: UICollectionView, canMoveItemAt indexPath: IndexPath) -> Bool { true }

    func collectionView(_ collectionView: UICollectionView, moveItemAt source: IndexPath, to destination: IndexPath) {
        guard source.item != destination.item, let page = doc.page(at: source.item) else { return }
        doc.removePage(at: source.item)
        doc.insert(page, at: destination.item)
        onMoved?()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.grid.reloadItems(at: self.grid.indexPathsForVisibleItems)
        }
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        guard let page = doc.page(at: indexPath.item) else { return }
        dismiss(animated: true) { [weak self] in self?.onGo?(page) }
    }

    func collectionView(_ collectionView: UICollectionView, contextMenuConfigurationForItemAt indexPath: IndexPath, point: CGPoint) -> UIContextMenuConfiguration? {
        guard let page = doc.page(at: indexPath.item) else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            guard let self else { return nil }
            let n = self.doc.pageCount
            return UIMenu(children: [
                UIAction(title: "오른쪽으로 회전", image: UIImage(systemName: "rotate.right")) { _ in
                    self.thumbs.removeObject(forKey: page)
                    self.onRotate?(page, 90)
                    self.grid.reloadItems(at: [indexPath])
                },
                UIAction(title: "왼쪽으로 회전", image: UIImage(systemName: "rotate.left")) { _ in
                    self.thumbs.removeObject(forKey: page)
                    self.onRotate?(page, -90)
                    self.grid.reloadItems(at: [indexPath])
                },
                UIAction(title: "복사", image: UIImage(systemName: "doc.on.doc")) { _ in
                    self.onDuplicate?(page)
                    self.grid.reloadData()
                    self.updateTitle()
                },
                UIAction(title: "맨 앞으로", image: UIImage(systemName: "arrow.up.to.line"), attributes: indexPath.item == 0 ? .disabled : []) { _ in
                    self.move(page, from: indexPath.item, to: 0)
                },
                UIAction(title: "맨 뒤로", image: UIImage(systemName: "arrow.down.to.line"), attributes: indexPath.item + 1 >= n ? .disabled : []) { _ in
                    self.move(page, from: indexPath.item, to: n - 1)
                },
                UIAction(title: "지우기", image: UIImage(systemName: "trash"), attributes: n > 1 ? .destructive : .disabled) { _ in
                    self.confirmRemove(page)
                },
            ])
        }
    }

    private func move(_ page: PDFPage, from: Int, to: Int) {
        doc.removePage(at: from)
        doc.insert(page, at: to)
        onMoved?()
        grid.reloadData()
    }

    private func confirmRemove(_ page: PDFPage) {
        let a = UIAlertController(title: "페이지를 지울까요?", message: "저장하면 파일에서도 지워집니다.", preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "취소", style: .cancel))
        a.addAction(UIAlertAction(title: "지우기", style: .destructive) { [weak self] _ in
            self?.onRemove?(page)
            self?.grid.reloadData()
            self?.updateTitle()
        })
        present(a, animated: true)
    }
}
