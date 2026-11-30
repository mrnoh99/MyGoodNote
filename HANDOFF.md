# MyGoodNote — 진행사항과 계획서 (다른 agent가 이어받기 위한 문서)

작성: 2026-11-30. 이 저장소는 **AllEditor(mrnoh99/AllEditor)의 iOS PDF 필기 화면을 단독 앱으로 떼어 낸 것**입니다.
목표: GoodNotes와 같은 모양과 기능의 PDF 필기 앱. 화면과 메뉴는 전부 iOS 네이티브(PDFKit + PencilKit), 웹 없음.

## 0. 지금 상태 (먼저 읽을 것)

| 항목 | 상태 |
|---|---|
| 코드 | main에 올라가 있음(첫 커밋 `c0dfa7c`, CI 러너 수정 `f0f3ad5`). **한 번도 컴파일되지 않았음.** 이 개발 환경(Linux)에는 Xcode/swiftc가 없어 CI(macOS 러너)로만 컴파일을 확인할 수 있음 |
| CI | `.github/workflows/ios.yml`. 첫 실행은 `macos-14` 러너가 이 계정에서 지원되지 않아 취소됨 → `macos-latest`로 바꿔 다시 올림. 이 문서를 쓰는 시점에 `f0f3ad5` 실행이 대기(queued) 중이었음. **가장 먼저 `gh api repos/mrnoh99/MyGoodNote/actions/runs` 로 결과를 확인할 것** |
| Xcode 프로젝트 | 저장소에 아직 없음. CI가 `project.yml`(XcodeGen)로 `MyGoodNote.xcodeproj`와 `MyGoodNote/Info.plist`를 만들어 **main에서 빌드가 통과하면** 커밋함. 요구사항: "Xcode에서 clone해서 바로 build 가능" → 그 커밋이 올라와야 충족됨 |
| 실기기 | 아직 한 번도 iPad에서 실행하지 못함. 아래 동작은 모두 "AllEditor에서 쓰던 코드를 옮겨 온 것"이고 이 앱에서의 실행은 미검증 |

## 1. 이 앱의 뿌리 (AllEditor와의 관계)

- `MyGoodNote/NoteController.swift` = AllEditor의 `ieumoffice-ios/apps/mobile/src-tauri/plugins/tauri-plugin-ieum-mobile/ios/Sources/AllEditorPdfNative.swift` 에서 웹 연동을 뺀 것.
  - 뺀 것: Tauri, WKWebView, `aeNativePdf` 메시지, 이음오피스 리본 연동(`ribbon()`·상태 보고는 코드에 남아 있으나 호출되지 않음), AI 버튼, "편집기에서 열기", 웹을 통한 빠른 저장(`quickSave`).
  - 남긴 것: GoodNotes식 상단 바 + 도구 줄, 펜/지우개/형광펜/올가미/글상자/글자 선택, 색·굵기, 받아쓰기, 책갈피, 페이지 조작, 저장(전체 저장), 파일 변경 감시 코드(미사용).
  - `enum AEPdfNative`는 원래 코드를 거의 안 고치려고 둔 **스텁**(post/note 무동작). 정리해도 됨.
- `MyGoodNote/Panels.swift` = AllEditor의 `AllEditorPdfPanels.swift` 그대로(목차 `AEOutlineController`, 양식 칸 `AEFormsController`, 서명 `AESignatureController`, 페이지 순서 `AEPageOrganizer`).
- `MyGoodNote/Dictation.swift` = AllEditor의 `AllEditorDictation.swift` 에서 웹 부분을 뺀 것.
- 두 저장소의 필기 화면은 같은 뿌리이므로 한쪽을 고치면 다른 쪽에도 같은 문제가 있는지 확인할 것. AllEditor 쪽 인수인계 문서: `HANDOFF-PDF.md`(§9 = 리본 연동, 이 앱과는 무관).

## 2. 파일 구성

| 파일 | 내용 |
|---|---|
| `MyGoodNote/MyGoodNoteApp.swift` | `@main` 앱, 서재 화면(SwiftUI: 표지 격자, 열기/새 노트/이름 바꾸기/공유/지우기), 필기 화면을 SwiftUI에 넣는 `NoteScreen`(UIViewControllerRepresentable). `.onOpenURL`로 "MyGoodNote로 열기" 처리 |
| `MyGoodNote/Library.swift` | Documents 폴더의 PDF 목록, 표지 그림(캐시), 가져오기(복사), 이름 바꾸기, 지우기 |
| `MyGoodNote/Notebook.swift` | 새 노트 PDF 생성(줄 노트/모눈/점/무지, A4 세로·가로) — `UIGraphicsPDFRenderer` |
| `MyGoodNote/NoteController.swift` | 필기 화면 본체(~1280줄) |
| `MyGoodNote/Panels.swift` | 목차·양식·서명·페이지 순서 화면 |
| `MyGoodNote/Dictation.swift` | Apple 음성 인식 |
| `project.yml` | XcodeGen 설정(iOS 16+, iPhone+iPad, 번들 id `com.mrnoh99.mygoodnote`, Info.plist 키: 마이크·음성 인식 설명, 파일 앱 공유, PDF 문서 유형) |
| `.github/workflows/ios.yml` | macOS 러너: XcodeGen → xcodebuild(시뮬레이터, 서명 없음) → main이면 생성된 프로젝트 커밋. 오류는 `::error` 주석으로 노출 |
| `MyGoodNote/Assets.xcassets` | 앱 아이콘(스크립트로 만든 임시 그림 — 교체 필요) |

## 3. 다음 할 일 (우선순위 순)

1. **CI를 통과시킨다.** 컴파일 오류가 나면 `xcodebuild` 오류를 읽고 고친다(`gh api repos/mrnoh99/MyGoodNote/actions/jobs/<id>/logs | grep "error:"`). 예상 위험: 
   - `NoteController`가 `@available(iOS 16.0, *)`(배포 타깃 16이라 문제 없을 것), 
   - Swift 5.9 / 새 Xcode에서의 PDFKit·PencilKit API 차이, 
   - SwiftUI API 버전(`.toolbar`, `ShareLink`, `presentationDetents`는 iOS 16 이상 사용), 
   - `Info.plist`: XcodeGen이 `info:` 로 생성하는 파일과 `GENERATE_INFOPLIST_FILE: NO`/`INFOPLIST_FILE` 설정이 충돌하면 그 둘 중 하나를 지울 것.
2. **`MyGoodNote.xcodeproj`가 main에 올라왔는지 확인**하고 README의 "Xcode에서 열기"를 실제로 따라 해 본다(clone → open → Team 선택 → 빌드).
3. **실기기 점검(사용자가 함)**: 서재 → 새 노트 → 펜/지우개/형광펜/올가미, 색·굵기, 글상자, 받아쓰기, 저장 후 다른 PDF 앱에서 보이는지, 목차·양식·서명·페이지 순서. 결과(오류, 어색한 점)를 이 문서 §5에 적는다.
4. **저장 속도 — 증분 저장을 네이티브로.** 지금 저장은 `PDFDocument.write`로 파일 전체를 다시 쓴다(AllEditor에서 208 MB·3341쪽 파일이 약 10초). AllEditor는 웹(`shim/runtime/pdf-append.ts`)에서 파일 끝에 Ink 주석만 덧붙이는 저장(PDF 증분 업데이트, ISO 32000 §7.5.6)을 하는데, 이 앱에는 웹이 없으므로 Swift로 다시 써야 한다: 
   - xref(표/스트림) 읽기 → 바뀐 쪽 객체와 새 Ink 주석 객체 만들기 → 파일 끝에 객체 + 새 xref 섹션(`/Prev`) + trailer 쓰기. 
   - 안 되는 경우(암호화, 깨진 xref, 모르는 주석)에는 전체 저장으로 되돌린다. 
   - AllEditor의 TypeScript 구현(`pdf-append.ts`, ~585줄)이 참고 구현이다(읽기 전용 참고: github.com/mrnoh99/AllEditor).
5. **GoodNotes와의 차이를 메운다**(우선순위는 사용자와 정한다): 폴더·태그 정리, 노트 표지/제목 편집, 페이지 템플릿 바꾸기, 펜 종류(볼펜/만년필/연필) 세분화·자주 쓰는 펜 저장, 도형 인식(그리고 잠깐 멈추면 직선·도형으로), 올가미 복사/붙여넣기, 이미지 삽입, 텍스트 박스 서식, 페이지 확대 창(확대 쓰기), iCloud 동기화, 내보내기(이미지·병합 PDF).
6. **앱 아이콘 교체**, 앱 이름·번들 id·Team 정리, App Store용 개인정보 설명.
7. **정리**: `AEPdfNative` 스텁과 미사용 코드(리본 연동, 파일 감시, `tell`) 삭제, `AE*` 이름을 앱 이름 접두사로 바꾸기.

## 4. 알려진 한계

- 인증서(디지털) 서명, 본문 글자 고치기, AI, 변환, PDF 압축·보호는 이 앱에 없음(AllEditor의 웹 편집기 기능).
- 서명은 "손글씨 서명을 펜 획으로 넣는 것"이다(인증서 서명 아님).
- 큰 파일에서 페이지 순서 화면의 썸네일은 쪽마다 만들어 지연될 수 있음.
- 양식 칸: 목록 편집과 ◀ ▶ 이동은 있으나 화면에서 칸을 직접 눌러 쓰는 동작은 `PDFView.isInMarkupMode`(필기용)와 충돌할 수 있어 실기기 확인 필요.
- 서명 칸(양식의 서명 필드)은 목록에서 제외.

## 5. 실기기·CI 결과 기록 (여기에 이어서 적는다)

- (비어 있음)

## 6. 작업 규칙

- 답변·커밋 설명은 한국어, 사용자 지시 없이 main이 아닌 PR을 만들지 않는다(`gh api`만 사용 가능, GraphQL·`gh pr` 불가).
- 커밋 꼬리말: `Co-Authored-By: Claude … <noreply@anthropic.com>` / `Claude-Session: …`.
- 실기기에서 확인하지 않은 것을 "된다"고 쓰지 말 것. 컴파일 확인(CI)과 동작 확인(실기기)을 구분해 보고한다.
- 크레딧 문구: "Developed by JaiSung NOH MD 2026"(서재 화면 아래쪽에 있음).
