import PDFKit
import SwiftUI
import UniformTypeIdentifiers

@main
struct MyGoodNoteApp: App {
    @StateObject private var library = Library()
    @State private var open: NoteItem?

    var body: some Scene {
        WindowGroup {
            LibraryView(open: $open)
                .environmentObject(library)
                .onOpenURL { url in
                    // "Open in MyGoodNote" from Files, Mail, …
                    if url.isFileURL, url.pathExtension.lowercased() == "pdf", let item = library.importPDF(url) { open = item }
                }
        }
    }
}

struct LibraryView: View {
    @EnvironmentObject var library: Library
    @Binding var open: NoteItem?
    @State private var picking = false
    @State private var creating = false
    @State private var paper: Paper = .lined
    @State private var landscape = false
    @State private var renaming: NoteItem?
    @State private var newName = ""
    @State private var message: String?

    private let columns = [GridItem(.adaptive(minimum: 150), spacing: 18)]

    var body: some View {
        NavigationStack {
            ScrollView {
                if library.items.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "applepencil.and.scribble").font(.system(size: 54)).foregroundStyle(.secondary)
                        Text("노트가 없습니다").font(.headline)
                        Text("＋ 로 새 필기 노트를 만들거나, PDF를 열어 쓰세요.").foregroundStyle(.secondary)
                    }.padding(.top, 120)
                }
                LazyVGrid(columns: columns, spacing: 22) {
                    ForEach(library.items) { item in
                        Button { open = item } label: {
                            VStack(spacing: 6) {
                                ZStack {
                                    Color(white: 0.94)
                                    if let t = library.thumbnail(item) { Image(uiImage: t).resizable().scaledToFit() }
                                }
                                .frame(height: 200).clipShape(RoundedRectangle(cornerRadius: 8))
                                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(.separator)))
                                Text(item.title).font(.subheadline).lineLimit(2).multilineTextAlignment(.center).foregroundStyle(.primary)
                                Text(item.modified.formatted(date: .abbreviated, time: .shortened)).font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button { newName = item.title; renaming = item } label: { Label("이름 바꾸기", systemImage: "pencil") }
                            ShareLink(item: item.url) { Label("공유", systemImage: "square.and.arrow.up") }
                            Button(role: .destructive) { library.delete(item) } label: { Label("지우기", systemImage: "trash") }
                        }
                    }
                }
                .padding(20)
                Text("MyGoodNote — Developed by JaiSung NOH MD 2026\n필기 화면은 AllEditor의 PDF 필기 화면을 가져왔습니다.")
                    .font(.caption2).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.vertical, 24)
            }
            .navigationTitle("MyGoodNote")
            .toolbar {
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    Button { picking = true } label: { Label("PDF 열기", systemImage: "folder") }
                    Button { creating = true } label: { Label("새 노트", systemImage: "plus") }
                }
            }
            .fileImporter(isPresented: $picking, allowedContentTypes: [.pdf]) { result in
                if case .success(let url) = result {
                    if let item = library.importPDF(url) { open = item } else { message = "PDF를 가져오지 못했습니다" }
                }
            }
            .sheet(isPresented: $creating) {
                NavigationStack {
                    Form {
                        Picker("종이", selection: $paper) { ForEach(Paper.allCases) { Text($0.label).tag($0) } }.pickerStyle(.inline)
                        Picker("방향", selection: $landscape) { Text("세로").tag(false); Text("가로").tag(true) }.pickerStyle(.segmented)
                    }
                    .navigationTitle("새 필기 노트")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("취소") { creating = false } }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("만들기") {
                                creating = false
                                if let item = library.newNotebook(paper: paper, landscape: landscape) { open = item }
                            }
                        }
                    }
                }
                .presentationDetents([.medium])
            }
            .alert("이름 바꾸기", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("이름", text: $newName)
                Button("바꾸기") { if let r = renaming { library.rename(r, to: newName) }; renaming = nil }
                Button("취소", role: .cancel) { renaming = nil }
            }
            .alert(message ?? "", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) { Button("확인") {} }
        }
        .fullScreenCover(item: $open, onDismiss: { library.reload() }) { item in
            NoteScreen(item: item) { open = nil }.ignoresSafeArea()
        }
    }
}

/// the writing screen (NoteController) as a SwiftUI view
struct NoteScreen: UIViewControllerRepresentable {
    let item: NoteItem
    let onClose: () -> Void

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
        return vc
    }

    func updateUIViewController(_ vc: UIViewController, context: Context) {}
}
