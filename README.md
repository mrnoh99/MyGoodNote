# MyGoodNotes

Apple Pencil로 PDF에 쓰는 iPad / iPhone 필기 앱. AllEditor의 PDF 필기 화면(PDFKit + PencilKit)을 웹 편집기에서 떼어 낸 단독 앱입니다.
화면과 메뉴가 모두 iOS 네이티브라서 큰 파일도 빠르게 열리고 넘어갑니다.

Developed by JaiSung NOH MD 2026

## 기능

- **서재**: 앱의 Documents 폴더(파일 앱에도 보임)의 PDF를 표지 그림으로 보여 줍니다. 열기 · 새 노트 · 이름 바꾸기 · 공유 · 지우기. 다른 앱에서 "MyGoodNotes로 열기"도 됩니다.
- **새 필기 노트**: 줄 노트 / 모눈 / 점 / 무지, 세로 / 가로.
- **쓰기**: 펜 · 지우개 · 형광펜 · 올가미(옮기기·크기·색), 색 5가지 · 굵기 3가지, 글상자, 받아쓰기(음성 → 글상자). 글은 PDF에 Ink 주석으로 저장되어 다른 PDF 앱에서도 보입니다.
- **글자 주석**: 글자를 골라 형광펜 · 밑줄 · 취소선.
- **페이지**: 썸네일, 페이지 순서 바꾸기(길게 눌러 끌기), 회전 · 복사 · 지우기 · 빈 쪽 넣기 · 다른 PDF 가져오기, 스크롤 방향(세로/가로).
- **목차 · 책갈피**: 전체 목차 보기 · 고치기 · 이름 바꾸기 · 지우기, 지금 쪽 넣기.
- **양식**: 양식 칸 목록(체크 · 선택 · 글 · 목록)과 ◀ ▶ 이동.
- **서명**: 손글씨 서명을 한 번 쓰면 저장되고, 쪽에 펜 획으로 넣습니다(올가미로 옮기고 크기 조절).
- 찾기(시스템 찾기 막대), 공유.

## Xcode에서 열기 (Mac)

```bash
git clone https://github.com/mrnoh99/MyGoodNote.git
cd MyGoodNote
open MyGoodNote.xcodeproj
```

`MyGoodNote.xcodeproj`는 CI(`.github/workflows/ios.yml`)가 `project.yml`(XcodeGen)에서 만들어 main에 올립니다.
직접 만들려면 `brew install xcodegen && xcodegen generate`.
Xcode에서 Signing & Capabilities의 Team을 고르고 기기에서 실행하세요. iPadOS/iOS 16 이상.

## 구조

| 파일 | 내용 |
|---|---|
| `MyGoodNote/MyGoodNoteApp.swift` | 앱, 서재 화면(SwiftUI), 필기 화면을 여는 `NoteScreen` |
| `MyGoodNote/NoteController.swift` | 필기 화면: PDFKit + 페이지마다 PencilKit 캔버스, 저장은 Ink 주석으로 |
| `MyGoodNote/Panels.swift` | 목차 · 양식 칸 · 서명 · 페이지 순서 화면 |
| `MyGoodNote/Library.swift` | 서재(파일 목록 · 표지 · 가져오기) |
| `MyGoodNote/Notebook.swift` | 새 노트의 종이를 PDF로 만듦 |
| `MyGoodNote/Dictation.swift` | 받아쓰기(Apple 음성 인식) |

## 알려진 한계 / 할 일

- Swift는 CI(macOS 러너)에서 컴파일만 확인됩니다. 실제 iPad에서의 동작은 아직 확인하지 못했습니다.
- 저장은 PDF 전체를 다시 씁니다. 200 MB급 큰 파일은 약 10초 걸립니다(AllEditor에서 잰 값). 파일 끝에 덧붙이는 저장(증분 저장)을 네이티브로 옮기는 것이 다음 할 일입니다.
- 인증서 서명, 본문 글자 고치기, AI, 변환은 이 앱에 없습니다(AllEditor의 웹 편집기 기능).
- 필기 화면의 코드는 AllEditor(`ieumoffice-ios/.../AllEditorPdfNative.swift`)와 같은 뿌리입니다. 한쪽을 고치면 다른 쪽도 확인하세요.
