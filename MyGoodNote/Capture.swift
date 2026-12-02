import PDFKit
import PhotosUI
import SwiftUI
import UIKit
import VisionKit

/// 신규 메뉴의 이미지 · 문서 스캔 · 사진 찍기: the pictures become the pages of a new PDF note
extension Library {
    func newNote(from images: [UIImage], name: String, in dir: URL) -> NoteItem? {
        let pages = images.filter { $0.size.width > 0 && $0.size.height > 0 }
        guard !pages.isEmpty else { return nil }
        let width: CGFloat = 595
        let first = pages[0]
        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: width, height: width * first.size.height / first.size.width))
        let data = renderer.pdfData { ctx in
            for img in pages {
                let h = width * img.size.height / img.size.width
                ctx.beginPage(withBounds: CGRect(x: 0, y: 0, width: width, height: h), pageInfo: [:])
                img.draw(in: CGRect(x: 0, y: 0, width: width, height: h))
            }
        }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)").appendingPathComponent(name + ".pdf")
        do {
            try FileManager.default.createDirectory(at: tmp.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: tmp)
        } catch { return nil }
        defer { try? FileManager.default.removeItem(at: tmp.deletingLastPathComponent()) }
        return importPDF(tmp, into: dir)
    }

    static func stamp(_ prefix: String) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return "\(prefix) \(f.string(from: Date()))"
    }
}

/// the document scanner of the system (pages cut straight)
struct DocumentScanner: UIViewControllerRepresentable {
    let done: ([UIImage]) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(done) }
    func makeUIViewController(context: Context) -> VNDocumentCameraViewController {
        let vc = VNDocumentCameraViewController()
        vc.delegate = context.coordinator
        return vc
    }
    func updateUIViewController(_ vc: VNDocumentCameraViewController, context: Context) {}
    final class Coordinator: NSObject, VNDocumentCameraViewControllerDelegate {
        let done: ([UIImage]) -> Void
        init(_ done: @escaping ([UIImage]) -> Void) { self.done = done }
        func documentCameraViewController(_ c: VNDocumentCameraViewController, didFinishWith scan: VNDocumentCameraScan) {
            let imgs = (0..<scan.pageCount).map { scan.imageOfPage(at: $0) }
            c.dismiss(animated: true) { self.done(imgs) }
        }
        func documentCameraViewControllerDidCancel(_ c: VNDocumentCameraViewController) { c.dismiss(animated: true) }
        func documentCameraViewController(_ c: VNDocumentCameraViewController, didFailWithError error: Error) { c.dismiss(animated: true) }
    }
}

/// one photo from the camera
struct CameraPicker: UIViewControllerRepresentable {
    let done: (UIImage?) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(done) }
    func makeUIViewController(context: Context) -> UIImagePickerController {
        let vc = UIImagePickerController()
        vc.sourceType = UIImagePickerController.isSourceTypeAvailable(.camera) ? .camera : .photoLibrary
        vc.delegate = context.coordinator
        return vc
    }
    func updateUIViewController(_ vc: UIImagePickerController, context: Context) {}
    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let done: (UIImage?) -> Void
        init(_ done: @escaping (UIImage?) -> Void) { self.done = done }
        func imagePickerController(_ p: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            let img = info[.originalImage] as? UIImage
            p.dismiss(animated: true) { self.done(img) }
        }
        func imagePickerControllerDidCancel(_ p: UIImagePickerController) { p.dismiss(animated: true) }
    }
}
