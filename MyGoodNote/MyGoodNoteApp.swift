import PDFKit
import SwiftUI
import PhotosUI
import ZIPFoundation
import UniformTypeIdentifiers

@main
struct MyGoodNoteApp: App {
    @StateObject private var library = Library()
    @StateObject private var ui = LibraryUI()
    @StateObject private var ocr = OCRIndex()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(library)
                .environmentObject(ui)
                .environmentObject(ocr)
                .preferredColorScheme(.dark)
                .onOpenURL { url in
                    // "Open in MyGoodNote" from Files, Mail, …
                    if url.isFileURL, url.pathExtension.lowercased() == "pdf", let item = library.importPDF(url) { ui.open(item, library) }
                }
        }
    }
}

/// what the library screens share: the note on screen, a rename or a move in progress
final class LibraryUI: ObservableObject {
    /// the notes open as tabs, the one on screen, and whether the writing screen is up
    @Published var tabs: [NoteItem] = []
    @Published var active: NoteItem?
    @Published var showEditor = false
    @Published var showImport = false
    @Published var firstRun = false
    /// 가져오기 화면이 열리자마자 무엇을 고르게 할지
    @Published var importStart: ImportStart = .none

    func openImport(_ start: ImportStart) { firstRun = false; importStart = start; showImport = true }
    @Published var renaming: NoteItem?
    @Published var newName = ""
    @Published var moving: NoteItem?
    @Published var movingGroup: MoveGroup?
    @Published var message: String?

    func open(_ n: NoteItem, _ lib: Library) {
        lib.opened(n)
        if !tabs.contains(where: { $0.url == n.url }) { tabs.append(n) }
        active = n
        showEditor = true
    }

    func closeTab(_ url: URL) {
        guard let i = tabs.firstIndex(where: { $0.url == url }) else { return }
        tabs.remove(at: i)
        if active?.url == url {
            active = tabs.isEmpty ? nil : tabs[min(i, tabs.count - 1)]
            if active == nil { showEditor = false }
        }
    }

    func select(_ url: URL) { if let n = tabs.first(where: { $0.url == url }) { active = n } }

    /// a note that was renamed or deleted is no longer the tab's file
    /// a note goes out as the PDF it is, a folder as a zip of what is in it: the system's share sheet (AirDrop, Files, mail …)
    func export(_ n: NoteItem) { export([n]) }

    func export(_ list: [NoteItem]) {
        DispatchQueue.global(qos: .userInitiated).async {
            var out: [URL] = []
            for n in list {
                if n.isFolder {
                    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("export-\(UUID().uuidString)")
                    try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
                    let zip = tmp.appendingPathComponent(n.title + ".zip")
                    do { try FileManager.default.zipItem(at: n.url, to: zip, shouldKeepParent: true) } catch {
                        DispatchQueue.main.async { self.message = "내보내지 못했습니다: \(error.localizedDescription)" }
                        return
                    }
                    out.append(zip)
                } else { out.append(n.url) }
            }
            DispatchQueue.main.async {
                guard let root = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first?.rootViewController else { return }
                var top = root
                while let p = top.presentedViewController { top = p }
                let vc = UIActivityViewController(activityItems: out, applicationActivities: nil)
                vc.popoverPresentationController?.sourceView = top.view
                vc.popoverPresentationController?.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 1, height: 1)
                vc.popoverPresentationController?.permittedArrowDirections = []
                top.present(vc, animated: true)
            }
        }
    }

    func forget(_ n: NoteItem) { tabs.removeAll { $0.url == n.url || $0.url.path.hasPrefix(n.url.path + "/") }; if let a = active, !tabs.contains(a) { active = tabs.first; if active == nil { showEditor = false } } }
}

enum LibTab: String, CaseIterable {
    case documents = "문서", search = "검색", favorites = "즐겨찾기"
    var symbol: String {
        switch self {
        case .documents: return "square.grid.3x3.fill"
        case .search: return "magnifyingglass"
        case .favorites: return "bookmark.fill"
        }
    }
}

let accent = Color(red: 0.2, green: 0.5, blue: 1)
let backdrop = Color(red: 0.11, green: 0.11, blue: 0.12)
let barFill = Color(white: 0.22)

struct RootView: View {
    @EnvironmentObject var library: Library
    @EnvironmentObject var ui: LibraryUI
    @State private var tab: LibTab = .documents

    var body: some View {
        ZStack(alignment: .bottom) {
            backdrop.ignoresSafeArea()
            Group {
                switch tab {
                case .documents: DocumentsTab()
                case .search: SearchTab()
                case .favorites: FavoritesTab()
                }
            }
            tabBar
        }
        .alert("이름 바꾸기", isPresented: Binding(get: { ui.renaming != nil }, set: { if !$0 { ui.renaming = nil } })) {
            TextField("이름", text: $ui.newName)
            Button("바꾸기") { if let r = ui.renaming { ui.forget(r); library.rename(r, to: ui.newName) }; ui.renaming = nil }
            Button("취소", role: .cancel) { ui.renaming = nil }
        }
        .alert(ui.message ?? "", isPresented: Binding(get: { ui.message != nil }, set: { if !$0 { ui.message = nil } })) { Button("확인") {} }
        .sheet(item: $ui.moving) { n in MoveSheet(items: [n]) }
        .sheet(item: $ui.movingGroup) { g in MoveSheet(items: g.items) }
        .sheet(isPresented: $ui.showImport, onDismiss: { UserDefaults.standard.set(true, forKey: "setupDone"); ui.firstRun = false; library.reload() }) {
            ImportSheet(firstRun: ui.firstRun, start: ui.importStart)
        }
        .onAppear {
            library.connectICloud()
            if !UserDefaults.standard.bool(forKey: "setupDone") { ui.firstRun = true; ui.importStart = .none; ui.showImport = true }
        }
        .fullScreenCover(isPresented: $ui.showEditor, onDismiss: { library.reload() }) {
            if let item = ui.active {
                NoteScreen(item: item, tabs: ui.tabs) { ui.showEditor = false }
                    .id(item.url)
                    .ignoresSafeArea()
            }
        }
    }

    /// GoodNotes' floating bar: 문서 · 검색 · 즐겨찾기
    private var tabBar: some View {
        HStack(spacing: 0) {
            ForEach(LibTab.allCases, id: \.self) { t in
                Button { tab = t } label: {
                    VStack(spacing: 3) {
                        Image(systemName: t.symbol).font(.system(size: 22))
                        Text(t.rawValue).font(.system(size: 12))
                    }
                    .foregroundStyle(tab == t ? accent : Color.white)
                    .frame(width: 78, height: 50)
                    .background(Capsule().fill(tab == t ? Color(white: 0.14) : .clear))
                }
            }
        }
        .padding(5)
        .background(Capsule().fill(barFill).shadow(radius: 8))
        .overlay(Capsule().stroke(Color(white: 0.3)))
        .padding(.bottom, 10)
    }
}

// MARK: shared pieces

struct ScreenTitle: View {
    let text: String
    var body: some View { Text(text).font(.system(size: 40, weight: .bold)).foregroundStyle(.white) }
}

/// the pill GoodNotes puts at the top right
struct TopPill<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        HStack(spacing: 22) { content }
            .font(.system(size: 20)).foregroundStyle(.white)
            .padding(.horizontal, 20).frame(height: 54)
            .background(Capsule().fill(barFill))
            .overlay(Capsule().stroke(Color(white: 0.3)))
    }
}

/// a cover: a notebook's brown cover with its spine, or the first page of a PDF
struct Cover: View {
    @EnvironmentObject var library: Library
    let item: NoteItem
    var height: CGFloat = 200

    var body: some View {
        Group {
            if item.isFolder {
                Image(systemName: "folder.fill").resizable().scaledToFit().foregroundStyle(Color(red: 0.5, green: 0.6, blue: 0.78)).padding(height * 0.12)
            } else if item.isNotebook {
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 6).fill(Color(red: 0.71, green: 0.63, blue: 0.52))
                    Rectangle().fill(Color(red: 0.22, green: 0.24, blue: 0.3)).frame(width: height * 0.05)
                    VStack(spacing: 0) {
                        Rectangle().fill(Color(red: 0.56, green: 0.49, blue: 0.4)).frame(height: 1).padding(.top, height * 0.27)
                        Spacer()
                        VStack(spacing: 4) { ForEach(0..<3) { _ in Rectangle().fill(Color(red: 0.62, green: 0.55, blue: 0.45)).frame(height: 1) } }
                            .frame(width: height * 0.3).padding(.bottom, height * 0.12).frame(maxWidth: .infinity, alignment: .trailing).padding(.trailing, height * 0.08)
                    }
                    .padding(.leading, height * 0.07)
                }
                .aspectRatio(0.8, contentMode: .fit)
            } else if let t = library.thumbnail(item) {
                Image(uiImage: t).resizable().scaledToFit().clipShape(RoundedRectangle(cornerRadius: 5))
            } else {
                RoundedRectangle(cornerRadius: 5).fill(Color(white: 0.9)).aspectRatio(0.75, contentMode: .fit)
            }
        }
        .frame(height: height)
    }
}

/// what can be done with a note or a folder (a long press, the ⌄ button)
struct ItemMenu: View {
    @EnvironmentObject var library: Library
    @EnvironmentObject var ui: LibraryUI
    let item: NoteItem

    var body: some View {
        if !item.isFolder {
            Button { library.toggleFavorite(item) } label: {
                Label(library.favorites.contains(item.rel) ? "즐겨찾기 해제" : "즐겨찾기", systemImage: "star")
            }
        }
        Button { ui.newName = item.title; ui.renaming = item } label: { Label("이름 바꾸기", systemImage: "pencil") }
        Button { ui.moving = item } label: { Label("이동", systemImage: "folder") }
        Button { ui.export(item) } label: { Label("내보내기", systemImage: "square.and.arrow.up") }
        Button(role: .destructive) { ui.forget(item); if !library.delete(item) { ui.message = "휴지통으로 옮기지 못했습니다" } } label: { Label("지우기", systemImage: "trash") }
    }
}

struct CoverGrid: View {
    @EnvironmentObject var library: Library
    let items: [NoteItem]
    let onTap: (NoteItem) -> Void
    private let columns = [GridItem(.adaptive(minimum: 170), spacing: 24, alignment: .top)]

    var body: some View {
        LazyVGrid(columns: columns, spacing: 30) {
            ForEach(items) { n in
                Button { onTap(n) } label: {
                    VStack(spacing: 8) {
                        ZStack(alignment: .topTrailing) {
                            Cover(item: n)
                            if library.favorites.contains(n.rel) {
                                Image(systemName: "star.fill").foregroundStyle(Color(red: 0.93, green: 0.35, blue: 0.33)).padding(8)
                            }
                        }
                        Text(n.title).font(.system(size: 17, weight: .medium)).foregroundStyle(.white).lineLimit(2).multilineTextAlignment(.center)
                    }
                }
                .buttonStyle(.plain)
                .contextMenu { ItemMenu(item: n) }
            }
        }
        .padding(.horizontal, 24)
    }
}

// MARK: 문서

struct DocumentsTab: View {
    /// 가져오기 메뉴에서 먼저 켜 두면 폴더·파일 창이 바로 뜹니다 (가져오기 화면의 같은 스위치와 하나)
    @AppStorage("importOverwrite") private var importOverwrite = false
    @EnvironmentObject var library: Library
    @EnvironmentObject var ui: LibraryUI
    @State private var path: [URL] = []
    @State private var sort = 0 // 0 날짜, 1 이름, 2 유형
    @State private var grid = false
    @State private var picking = false
    @State private var creating = false
    @State private var naming = false
    @State private var folderName = ""
    @State private var pickingImages = false
    @State private var showTemplate = false
    @State private var selecting = false
    @State private var selected = Set<URL>()
    @State private var showSettings = false
    @State private var showTrash = false
    @State private var showAbout = false
    @State private var imageItems: [PhotosPickerItem] = []
    @State private var scanning = false
    @State private var shooting = false

    private var dir: URL { path.last ?? Library.folder }

    private var items: [NoteItem] {
        _ = library.version
        let all = library.contents(of: dir)
        switch sort {
        case 1: return all.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case 2: return all.sorted { ($0.isFolder ? 0 : 1, $0.title) < ($1.isFolder ? 0 : 1, $1.title) }
        default: return all.sorted { $0.modified > $1.modified }
        }
    }

    private func tap(_ n: NoteItem) {
        if selecting { if selected.contains(n.url) { selected.remove(n.url) } else { selected.insert(n.url) }; return }
        if n.isFolder { path.append(n.url) } else { ui.open(n, library) }
    }

    private var chosen: [NoteItem] { items.filter { selected.contains($0.url) } }

    /// 선택 mode (the dashed check button): the rows get circles; 보내기 · 복제 · 이동 · 휴지통 work on the chosen ones
    private var selectionBar: some View {
        VStack(spacing: 14) {
            HStack {
                Button { selected = selected.count == items.count ? [] : Set(items.map { $0.url }) } label: {
                    Text(selected.count == items.count && !items.isEmpty ? "선택 해제" : "전체 선택").font(.system(size: 18)).foregroundStyle(.white)
                        .padding(.horizontal, 18).frame(height: 44).background(Capsule().fill(barFill))
                }
                Spacer()
                Text(selected.isEmpty ? (path.last?.lastPathComponent ?? "문서") : "\(selected.count)개 선택").font(.system(size: 20, weight: .semibold))
                Spacer()
                Button { selecting = false; selected = [] } label: {
                    Image(systemName: "checkmark").font(.system(size: 22, weight: .bold)).foregroundStyle(.white).frame(width: 52, height: 52).background(Circle().fill(accent))
                }
            }
            HStack(spacing: 60) {
                actionButton("보내기", "square.and.arrow.up") { ui.export(chosen) }
                actionButton("복제", "plus.square.on.square") { for n in chosen { library.duplicate(n) }; selected = [] }
                actionButton("이동", "folder") { ui.movingGroup = MoveGroup(items: chosen); selected = [] }
                actionButton("휴지통", "trash") { for n in chosen { ui.forget(n); if !library.delete(n) { ui.message = "휴지통으로 옮기지 못했습니다" } }; selected = [] }
            }
        }
    }

    private func actionButton(_ title: String, _ symbol: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) { Image(systemName: symbol).font(.system(size: 24)); Text(title).font(.system(size: 13)) }
                .foregroundStyle(selected.isEmpty ? Color(white: 0.45) : Color.white).frame(width: 64)
        }
        .disabled(selected.isEmpty)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if selecting { selectionBar.padding(.top, 50) } else { HStack {
                    if !path.isEmpty {
                        Button { path.removeLast() } label: { Image(systemName: "chevron.left").font(.system(size: 22, weight: .semibold)) }.padding(.trailing, 8)
                    }
                    ScreenTitle(text: path.last?.lastPathComponent ?? "문서")
                    Spacer()
                    TopPill {
                        Menu {
                            Toggle(isOn: $importOverwrite) { Label("이미 가져온 문서도 다시 변환해서 덮어쓰기", systemImage: "arrow.triangle.2.circlepath") }
                            Button { ui.openImport(.folder) } label: { Label("폴더 가져오기 (PDF · GoodNotes 문서)", systemImage: "folder.badge.plus") }
                            Button { ui.openImport(.files) } label: { Label("파일 가져오기 (PDF · 압축 파일)", systemImage: "doc.zipper") }
                            Button { ui.openImport(.none) } label: { Label("GoodNotes 가져오기 안내", systemImage: "questionmark.circle") }
                            Divider()
                            Button { picking = true } label: { Label("PDF 한 개를 이 폴더로", systemImage: "doc.badge.plus") }
                        } label: { Image(systemName: "square.and.arrow.down") }
                        Button { folderName = ""; naming = true } label: { Image(systemName: "folder.badge.plus") }
                        Button { selecting = true; selected = [] } label: { Image(systemName: "checkmark.circle") }
                        Menu {
                            Button { showTemplate = true } label: { Label("노트북 템플릿", systemImage: "rectangle.on.rectangle.angled") }
                            Button { showSettings = true } label: { Label("설정", systemImage: "slider.horizontal.3") }
                            Button { showTrash = true } label: { Label("휴지통", systemImage: "trash") }
                            Button { ui.openImport(.none) } label: { Label("GoodNotes 4·5·6에서 데이터 불러오기", systemImage: "square.and.arrow.down") }
                            Button { showAbout = true } label: { Label("정보", systemImage: "square.and.pencil") }
                        } label: { Image(systemName: "gearshape") }
                    }
                }
                .padding(.top, 70) }
                if !selecting { HStack {
                    Spacer()
                    Picker("", selection: $sort) { Text("날짜").tag(0); Text("이름").tag(1); Text("유형").tag(2) }
                        .pickerStyle(.segmented).frame(width: 330)
                    Spacer()
                }
                .overlay(alignment: .trailing) {
                    Button { grid.toggle() } label: {
                        Image(systemName: grid ? "square.grid.2x2" : "list.bullet").font(.system(size: 20)).foregroundStyle(grid ? Color.white : accent)
                            .frame(width: 44, height: 36)
                    }
                } }
                if !selecting { newRow }
                if grid && !selecting {
                    CoverGrid(items: items, onTap: tap).padding(.horizontal, -24)
                } else {
                    ForEach(items) { n in row(n) }
                }
                if items.isEmpty {
                    Text("노트가 없습니다. 신규… 로 새 필기 노트를 만들거나 PDF를 가져오세요.").foregroundStyle(.secondary).padding(.top, 30)
                }
                Text("MyGoodNotes — Developed by JaiSung NOH MD 2026\n버전 \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?") · 빌드 \(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?") (\(ImportModel.buildTag))").multilineTextAlignment(.center).font(.caption2).foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 20)
                Color.clear.frame(height: 80)
            }
            .padding(.horizontal, 24)
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.pdf]) { result in
            if case .success(let url) = result {
                if let n = library.importPDF(url, into: dir) { ui.open(n, library) } else { ui.message = "PDF를 가져오지 못했습니다" }
            }
        }
        .sheet(isPresented: $creating) { NewNoteSheet(dir: dir) }
        .sheet(isPresented: $showTemplate) { NewNoteSheet(dir: dir, settingDefaults: true) }
        .sheet(isPresented: $showSettings) { SettingsSheet() }
        .sheet(isPresented: $showTrash) { TrashSheet() }
        .alert("MyGoodNotes", isPresented: $showAbout) { Button("확인") {} } message: {
            Text("버전 \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?") (\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"))\n빌드 \(ImportModel.buildTag)\nDeveloped by JaiSung NOH MD 2026")
        }
        .photosPicker(isPresented: $pickingImages, selection: $imageItems, matching: .images)
        .onChange(of: imageItems) { items in
            guard !items.isEmpty else { return }
            imageItems = []
            Task {
                var imgs: [UIImage] = []
                for it in items { if let d = try? await it.loadTransferable(type: Data.self), let i = UIImage(data: d) { imgs.append(i) } }
                if let n = library.newNote(from: imgs, name: Library.stamp("이미지"), in: dir) { ui.open(n, library) } else { ui.message = "이미지를 가져오지 못했습니다" }
            }
        }
        .fullScreenCover(isPresented: $scanning) {
            DocumentScanner { imgs in
                if let n = library.newNote(from: imgs, name: Library.stamp("스캔"), in: dir) { ui.open(n, library) }
            }.ignoresSafeArea()
        }
        .fullScreenCover(isPresented: $shooting) {
            CameraPicker { img in
                if let img, let n = library.newNote(from: [img], name: Library.stamp("사진"), in: dir) { ui.open(n, library) }
            }.ignoresSafeArea()
        }
        .alert("새 폴더", isPresented: $naming) {
            TextField("이름", text: $folderName)
            Button("만들기") { library.newFolder(folderName, in: dir) }
            Button("취소", role: .cancel) {}
        }
    }

    private var newRow: some View {
        Menu {
            // GoodNotes' order: 노트북 · 스터디 세트 · 폴더 · 이미지 · 문서 스캔 · 사진 찍기 · 불러오기 · QuickNote
            Button { creating = true } label: { Label("노트북", systemImage: "book.closed") }
            Button {} label: { Label("스터디 세트 (준비 중)", systemImage: "rectangle.on.rectangle") }.disabled(true)
            Button { folderName = ""; naming = true } label: { Label("폴더", systemImage: "folder") }
            Button { pickingImages = true } label: { Label("이미지", systemImage: "photo") }
            Button { scanning = true } label: { Label("문서 스캔", systemImage: "doc.viewfinder") }
            Button { shooting = true } label: { Label("사진 찍기", systemImage: "camera") }
            Menu {
                Toggle(isOn: $importOverwrite) { Label("이미 가져온 문서도 다시 변환해서 덮어쓰기", systemImage: "arrow.triangle.2.circlepath") }
                Button { ui.openImport(.folder) } label: { Label("폴더 가져오기", systemImage: "square.and.arrow.down.on.square") }
                Button { ui.openImport(.files) } label: { Label("파일 가져오기 (PDF · zip)", systemImage: "doc.zipper") }
                Button { picking = true } label: { Label("PDF 한 개 가져오기", systemImage: "doc.badge.plus") }
            } label: { Label("불러오기", systemImage: "square.and.arrow.down") }
            Button {
                if let n = library.newNotebook(paper: .plain, landscape: false, in: dir, name: Library.stamp("QuickNote")) { ui.open(n, library) }
            } label: { Label("QuickNote", systemImage: "square.and.pencil") }
        } label: {
            HStack(spacing: 16) {
                Image(systemName: "plus").font(.system(size: 30, weight: .medium)).frame(width: 88, height: 104)
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(accent, style: StrokeStyle(lineWidth: 1.5, dash: [4, 4])))
                Text("신규...").font(.system(size: 22))
                Spacer()
            }
            .foregroundStyle(accent)
        }
    }

    private func row(_ n: NoteItem) -> some View {
        VStack(spacing: 0) {
            Divider().overlay(Color(white: 0.25))
            HStack(spacing: 16) {
                if selecting {
                    Image(systemName: selected.contains(n.url) ? "checkmark.circle.fill" : "circle").font(.system(size: 28))
                        .foregroundStyle(selected.contains(n.url) ? accent : Color(white: 0.4))
                }
                Button { tap(n) } label: {
                    HStack(spacing: 16) {
                        Cover(item: n, height: 84).frame(width: 88)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(n.title).font(.system(size: 22)).foregroundStyle(accent).lineLimit(1)
                            Text(n.modified.formatted(date: .numeric, time: .shortened)).font(.system(size: 16)).foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if !selecting { Menu { ItemMenu(item: n) } label: { Image(systemName: "chevron.down").font(.system(size: 20, weight: .medium)).frame(width: 44, height: 44) } }
                if !n.isFolder && !selecting {
                    Button { library.toggleFavorite(n) } label: {
                        Image(systemName: library.favorites.contains(n.rel) ? "star.fill" : "star").font(.system(size: 22)).frame(width: 44, height: 44)
                    }
                }
                if n.isFolder { Image(systemName: "chevron.right").font(.system(size: 18)).foregroundStyle(.secondary).frame(width: 44, height: 44).contentShape(Rectangle()).onTapGesture { tap(n) } }
            }
            .foregroundStyle(accent)
            .padding(.vertical, 10)
            .contextMenu { ItemMenu(item: n) }
        }
    }
}

// MARK: 검색

struct SearchTab: View {
    @EnvironmentObject var library: Library
    @EnvironmentObject var ui: LibraryUI
    @EnvironmentObject var ocr: OCRIndex
    @State private var query = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    ScreenTitle(text: "검색")
                    Spacer()
                    HStack {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("검색", text: $query).textInputAutocapitalization(.never).autocorrectionDisabled()
                    }
                    .padding(.horizontal, 16).frame(width: 400, height: 54)
                    .background(Capsule().fill(barFill)).overlay(Capsule().stroke(Color(white: 0.3)))
                }
                .padding(.top, 70).padding(.horizontal, 24)
                if query.trimmingCharacters(in: .whitespaces).isEmpty {
                    HStack {
                        Text("최근 열어본 문서").font(.system(size: 26, weight: .bold))
                        Spacer()
                        Button("지우기") { library.clearRecents() }.foregroundStyle(accent)
                    }
                    .padding(.horizontal, 28)
                    CoverGrid(items: library.recentItems) { ui.open($0, library) }
                } else {
                    let found = library.allNotes().filter { $0.title.localizedCaseInsensitiveContains(query) }
                    let hits = ocr.hits(query)
                    if found.isEmpty && hits.isEmpty { Text("결과가 없습니다").foregroundStyle(.secondary).padding(.horizontal, 28) }
                    CoverGrid(items: found) { ui.open($0, library) }
                    if !hits.isEmpty {
                        Text("필기 안의 글자").font(.system(size: 22, weight: .bold)).padding(.horizontal, 28)
                        ForEach(Array(hits.prefix(60).enumerated()), id: \.offset) { _, h in
                            if let n = library.note(rel: h.rel) {
                                Button { ui.open(n, library) } label: {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text("\(n.title) · \(h.page + 1)쪽").foregroundStyle(accent)
                                        Text(h.text).font(.footnote).foregroundStyle(.secondary)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 28)
                                }
                            }
                        }
                    }
                }
                // the handwriting read once, so that the search finds it
                VStack(alignment: .leading, spacing: 6) {
                    if let p = ocr.progress {
                        HStack { ProgressView(); Text("필기 글자 읽는 중 · \(p)").font(.footnote).foregroundStyle(.secondary); Spacer(); Button("중지") { ocr.cancel() }.foregroundStyle(accent) }
                    } else {
                        Button { ocr.build(library.allNotes()) } label: {
                            Label(ocr.noteCount == 0 ? "필기 글자 검색 준비 (손글씨 읽기)" : "필기 글자 색인 새로 고침 (\(ocr.noteCount)개 노트)", systemImage: "text.viewfinder")
                        }.foregroundStyle(accent)
                        Text("손으로 쓴 쪽을 한 번 읽어 두면, 위 검색창에서 그 글자도 찾습니다. 노트가 많으면 오래 걸리니 충전 중에 해 두세요.").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 28)
                Color.clear.frame(height: 90)
            }
        }
    }
}

// MARK: 즐겨찾기

struct FavoritesTab: View {
    @EnvironmentObject var library: Library
    @EnvironmentObject var ui: LibraryUI

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack { ScreenTitle(text: "즐겨찾기"); Spacer() }.padding(.top, 70).padding(.horizontal, 24)
                let favs = library.favoriteItems
                if favs.isEmpty { Text("별표(★)를 누른 노트가 여기에 모입니다").foregroundStyle(.secondary).padding(.horizontal, 28) }
                CoverGrid(items: favs) { ui.open($0, library) }
                Color.clear.frame(height: 90)
            }
        }
    }
}

// MARK: 새 노트 · 이동

struct NewNoteSheet: View {
    @EnvironmentObject var library: Library
    @EnvironmentObject var ui: LibraryUI
    @Environment(\.dismiss) var dismiss
    let dir: URL
    /// true: the sheet of the gear menu's 노트북 템플릿 — it sets what a new notebook starts with instead of making one
    var settingDefaults = false
    @AppStorage("tplPaper") private var tplPaper = Paper.lined.rawValue
    @AppStorage("tplTint") private var tplTint = PaperTint.cream.rawValue
    @AppStorage("tplLandscape") private var tplLandscape = false
    @State private var paper: Paper = .lined
    @State private var tint: PaperTint = .cream
    @State private var landscape = false
    @State private var name = ""
    @State private var thumbs: [String: UIImage] = [:]

    private func thumb(_ p: Paper) -> UIImage? {
        let key = "\(p.rawValue)-\(tint.rawValue)-\(landscape)"
        if let t = thumbs[key] { return t }
        guard let page = PDFDocument(data: Notebook.make(paper: p, landscape: landscape, tint: tint))?.page(at: 0) else { return nil }
        return page.thumbnail(of: CGSize(width: 200, height: 260), for: .mediaBox)
    }

    private func section(_ title: String, _ list: [Paper]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.subheadline).foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 22) {
                    ForEach(list) { p in
                        Button { paper = p } label: {
                            VStack(spacing: 8) {
                                Group {
                                    if let t = thumb(p) { Image(uiImage: t).resizable().scaledToFit() } else { Color.gray }
                                }
                                .frame(width: 120, height: landscape ? 90 : 160)
                                .overlay(RoundedRectangle(cornerRadius: 2).stroke(paper == p ? accent : Color(white: 0.3), lineWidth: paper == p ? 3 : 1))
                                Text(p.label).font(.system(size: 13)).foregroundStyle(paper == p ? accent : Color.white).frame(width: 130)
                            }
                        }
                    }
                }
                .padding(.vertical, 6)
            }
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    HStack(alignment: .top, spacing: 20) {
                        VStack(spacing: 6) {
                            Text("종이").font(.caption).foregroundStyle(.secondary)
                            Text(paper.label).font(.system(size: 14, weight: .semibold)).multilineTextAlignment(.center)
                            if let t = thumb(paper) { Image(uiImage: t).resizable().scaledToFit().frame(width: 110, height: landscape ? 80 : 140) }
                        }
                        .padding(10).frame(width: 150)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.black))
                        VStack(alignment: .leading, spacing: 18) {
                            if !settingDefaults { TextField("이름 없는 노트북", text: $name).textFieldStyle(.roundedBorder) }
                            else { Text("새 노트북이 처음에 쓸 종이").font(.footnote).foregroundStyle(.secondary) }
                            Button { create() } label: {
                                Text(settingDefaults ? "기본값으로 저장" : "생성").font(.system(size: 18, weight: .medium)).frame(maxWidth: .infinity).padding(.vertical, 12)
                                    .background(RoundedRectangle(cornerRadius: 10).fill(accent)).foregroundStyle(.white)
                            }
                        }
                    }
                    HStack {
                        Picker("종이 색", selection: $tint) { ForEach(PaperTint.allCases) { Text($0.label).tag($0) } }.pickerStyle(.menu)
                        Spacer()
                        Picker("방향", selection: $landscape) { Text("세로").tag(false); Text("가로").tag(true) }.pickerStyle(.segmented).frame(width: 160)
                    }
                    section("필수", Paper.allCases.filter { $0.essential })
                    section("필기용 종이", Paper.allCases.filter { !$0.essential })
                }
                .padding(20)
            }
            .navigationTitle(settingDefaults ? "노트북 템플릿" : "새로운 노트북")
            .onAppear {
                paper = Paper(rawValue: tplPaper) ?? .lined
                tint = PaperTint(rawValue: tplTint) ?? .cream
                landscape = tplLandscape
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("닫기") { dismiss() } } }
        }
        .presentationDetents([.large])
    }

    private func create() {
        if settingDefaults { tplPaper = paper.rawValue; tplTint = tint.rawValue; tplLandscape = landscape; dismiss(); return }
        dismiss()
        if let n = library.newNotebook(paper: paper, landscape: landscape, in: dir, name: name, tint: tint) { ui.open(n, library) }
    }
}

struct MoveGroup: Identifiable { let id = UUID(); let items: [NoteItem] }

struct MoveSheet: View {
    @EnvironmentObject var library: Library
    @Environment(\.dismiss) var dismiss
    let items: [NoteItem]

    private var folders: [NoteItem] {
        var out: [NoteItem] = []
        let moving = Set(items.map { $0.url.standardizedFileURL.path })
        func walk(_ d: URL) {
            for i in library.contents(of: d) where i.isFolder && !moving.contains(i.url.standardizedFileURL.path) { out.append(i); walk(i.url) }
        }
        walk(Library.folder)
        return out
    }

    private func go(_ dir: URL?) { for n in items { library.move(n, to: dir) }; dismiss() }

    var body: some View {
        NavigationStack {
            List {
                Button { go(nil) } label: { Label("문서", systemImage: "square.grid.3x3.fill") }
                ForEach(folders) { f in
                    Button { go(f.url) } label: { Label(f.rel, systemImage: "folder") }
                }
            }
            .navigationTitle(items.count == 1 ? "\(items[0].title) 이동" : "\(items.count)개 이동")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("취소") { dismiss() } } }
        }
        .presentationDetents([.medium])
    }
}

/// the writing screen (NoteController) as a SwiftUI view
struct NoteScreen: UIViewControllerRepresentable {
    let item: NoteItem
    let tabs: [NoteItem]
    let onClose: () -> Void
    @EnvironmentObject var ui: LibraryUI

    func makeUIViewController(context: Context) -> UIViewController {
        let url = item.url
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        // read into memory, not from the file: PDFKit reads a URL-opened file lazily while it draws, and a save changes that file under it
        let opened: PDFDocument?
        if size > 0 && size <= 400 * 1024 * 1024, let data = try? Data(contentsOf: url) { opened = PDFDocument(data: data) } else { opened = PDFDocument(url: url) }
        guard let doc = opened, !doc.isLocked else {
            let a = UIViewController()
            a.view.backgroundColor = .systemBackground
            DispatchQueue.main.async { onClose() }
            return a
        }
        let vc = NoteController(doc: doc, path: url.path, title: item.title, coordinated: false)
        vc.onClose = onClose
        vc.tabs = tabs.map { NoteController.TabInfo(id: $0.url, title: $0.title) }
        vc.activeTab = url
        vc.onTab = { [ui] action in
            switch action {
            case .select(let u): ui.select(u)
            case .close(let u): ui.closeTab(u)
            case .new: break
            }
        }
        return vc
    }

    func updateUIViewController(_ vc: UIViewController, context: Context) {}
}

// MARK: 설정 · 휴지통

struct SettingsSheet: View {
    @EnvironmentObject var library: Library
    @EnvironmentObject var ui: LibraryUI
    @EnvironmentObject var ocr: OCRIndex
    @Environment(\.dismiss) var dismiss
    @AppStorage("pencilOnlyDefault") private var pencilOnly = true

    var body: some View {
        NavigationStack {
            List {
                Section("필기") {
                    Toggle("스타일러스 및 손바닥 인식 방지", isOn: $pencilOnly)
                    Text("켜면 애플 펜슬(과 마우스)로만 쓰고, 손가락은 스크롤과 확대에만 씁니다. 새로 여는 노트부터 적용됩니다.").font(.footnote).foregroundStyle(.secondary)
                }
                Section("필기 인식 · 검색 색인") {
                    if let p = ocr.progress {
                        HStack { ProgressView(); Text(p).font(.footnote); Spacer(); Button("중지") { ocr.cancel() } }
                    } else {
                        Button { ocr.build(library.allNotes()) } label: { Label(ocr.noteCount == 0 ? "손글씨 읽어 색인 만들기" : "색인 새로 고침 (\(ocr.noteCount)개 노트)", systemImage: "text.viewfinder") }
                    }
                    Text("손으로 쓴 쪽을 한 번 읽어 두면 검색 탭에서 그 글자도 찾습니다.").font(.footnote).foregroundStyle(.secondary)
                }
                Section("iCloud") {
                    Label(library.iCloudReady ? "연결됨" : "연결 안 됨", systemImage: library.iCloudReady ? "icloud" : "icloud.slash")
                    Text(Library.folder.path).font(.caption2).foregroundStyle(.secondary)
                    Button("기기의 설정 앱 열기") { if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) } }
                }
                Section("백업 데이터") {
                    Button { ui.export(NoteItem(url: Library.folder, modified: Date(), size: 0, isFolder: true)) } label: { Label("모든 문서를 zip으로 내보내기", systemImage: "externaldrive") }
                    Text("자료 폴더 전체를 하나의 zip으로 묶어 파일 앱·AirDrop 등으로 보냅니다. 문서가 많으면 오래 걸립니다.").font(.footnote).foregroundStyle(.secondary)
                }
                Section("문제 해결") {
                    Button { dismiss(); DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { ui.openImport(.none) } } label: { Label("가져오기 진단 보기", systemImage: "stethoscope") }
                    Button { library.clearThumbnails(); library.reload() } label: { Label("썸네일 다시 만들기", systemImage: "photo.on.rectangle") }
                }
            }
            .navigationTitle("설정")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("완료") { dismiss() } } }
        }
    }
}

struct TrashSheet: View {
    @EnvironmentObject var library: Library
    @Environment(\.dismiss) var dismiss
    @State private var confirmEmpty = false

    var body: some View {
        NavigationStack {
            let items = library.trashItems().sorted { $0.modified > $1.modified }
            Group {
                if items.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "trash").font(.system(size: 54)).foregroundStyle(.secondary)
                        Text("휴지통이 비어 있습니다").font(.headline)
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(items) { n in
                            HStack(spacing: 14) {
                                Cover(item: n, height: 60).frame(width: 64)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(n.title).lineLimit(2)
                                    Text(n.modified.formatted(date: .numeric, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("복원") { library.restore(n) }.buttonStyle(.borderless).foregroundStyle(accent)
                                Button("영구 삭제", role: .destructive) { library.deleteForever(n) }.buttonStyle(.borderless)
                            }
                        }
                    }
                }
            }
            .navigationTitle("휴지통")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("휴지통 비우기", role: .destructive) { confirmEmpty = true }.disabled(items.isEmpty) }
                ToolbarItem(placement: .confirmationAction) { Button("완료") { dismiss() } }
            }
            .alert("휴지통을 비울까요?", isPresented: $confirmEmpty) {
                Button("비우기", role: .destructive) { library.emptyTrash() }
                Button("취소", role: .cancel) {}
            } message: { Text("영구 삭제되며 되돌릴 수 없습니다.") }
        }
    }
}
