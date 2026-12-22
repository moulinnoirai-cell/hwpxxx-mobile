# iPhone·iPad 버전 (첫 버전)

## 한눈에 보기

- iPhone·iPad용 hwpxxx는 Android 앱과 **같은 편집 화면**(Studio 편집기와 rhwp 엔진)을 그대로 씁니다. 새로 만든 것은 화면을 띄우고 파일을 읽고 쓰는 **iOS 전용 연결 부분**뿐입니다.
- 인터넷 없이 동작합니다. 문서는 기기 밖으로 나가지 않습니다.
- 문서 열기, 새 문서, 저장, 다른 이름으로 저장, 최근 문서, 자동 복구, 다른 앱에서 "열기"로 넘겨받기가 됩니다.
- 글꼴 가져오기, 인쇄·PDF 내보내기, 화면 나누기 등은 아직 안 됩니다. (아래 표 참고)
- 앱을 만들려면 Mac과 Xcode가 필요합니다. Mac이 없어도 GitHub에서 "빌드가 되는지"는 확인할 수 있습니다. (맨 아래 참고)
- iPad·iPhone **시뮬레이터**에서는 한글 입력, 저장, 다시 열기, 제자리 저장, 외장 키보드 단축키(Command+S)를 자동으로 시험합니다. **실제 기기**에서는 아직 시험하지 않았습니다.

## 실제 기기에서 가장 먼저 확인할 것

시뮬레이터 시험으로 확인하지 못하는 것 위주로 봅니다.

1. **한글 입력**: 천지인·단모음 등 두벌식이 아닌 자판, 빠르게 칠 때, 글 중간에 끼워 넣을 때
2. 블루투스 키보드로 한글을 치면서 단축키를 섞어 쓸 때. (시뮬레이터에서 "ㄱㅏ"처럼 풀어져 들어가는 것은 앱이 아니라 시험 도구 때문입니다. 평범한 입력칸에서도 똑같습니다.)
3. 다른 앱·"파일" 앱에서 문서를 넘겨받아 열기, 큰 문서 열기와 스크롤
4. **저장** 후 다시 열어 내용이 그대로인지 확인

## 알려진 문제

- 드물게 메뉴를 눌렀는데 제목 색만 바뀌고 메뉴가 열리지 않은 적이 있습니다(시뮬레이터 자동 시험에서 두 번). 원인은 아직 찾지 못했습니다. 이런 일이 있으면 다시 눌러 보시고, 실제 기기에서도 생기는지 알려 주세요.
- 앱을 설치하고 처음 켠 직후의 첫 터치를 iOS가 취소할 때가 있습니다(시뮬레이터에서 확인). 두 번째 실행부터는 보이지 않았습니다.

## 문서는 어디에 저장되나요?

- 앱 안의 **hwpxxx 폴더**에 저장됩니다. iPhone·iPad의 "파일" 앱에서 **나의 iPhone(또는 나의 iPad) > hwpxxx** 로 들어가면 보입니다.
- 이 폴더의 문서는 "문서 열기" 목록에 자동으로 나오고, 고친 뒤 저장하면 **원래 파일에 그대로** 저장됩니다. 저장하기 직전의 원본은 같은 폴더에 `이름_백업_날짜-시간` 파일로 한 부 남겨 둡니다. (Android와 같은 방식)
- iCloud Drive 등 다른 곳의 문서는 "파일 선택"으로 열 수 있습니다. 이런 문서는 원본을 바꾸지 않고, 처음 저장할 때 hwpxxx 폴더에 **사본으로** 저장합니다. 사본은 "파일" 앱에서 원하는 곳으로 옮길 수 있습니다.

## 되는 것과 아직 안 되는 것

| 기능 | 상태 |
|---|---|
| 새 문서 (HWP·HWPX·HML) | 됨 |
| 문서 열기: hwpxxx 폴더 목록, "파일 선택"(시스템 파일 선택 화면) | 됨 |
| 다른 앱·"파일" 앱에서 "열기"로 넘겨받은 문서 열기 | 됨 |
| 저장, 다른 이름으로 저장, 같은 이름 파일 바꾸기(백업 후) | 됨 (hwpxxx 폴더 안) |
| 최근 문서 | 됨 |
| 자동 복구(저장하지 않은 편집 되살리기) | 됨 |
| 글자 복사·붙여넣기 (메뉴) | 됨 (메뉴로 붙여넣을 때 iOS가 "붙여넣기 허용" 확인 창을 띄울 수 있음) |
| 그림 넣기 (그림 파일 선택) | 됨 |
| PDF·HWP 3.0 문서 열기 | 읽기 전용으로 열림, 저장은 HWP·HWPX 사본으로 |
| 글꼴 가져오기·관리 | 아직 안 됨 (기본 글꼴로 편집은 가능) |
| 인쇄, PDF·HTML·그림으로 내보내기 | 아직 안 됨 |
| 문서 기록(버전 저장) | 아직 안 됨 |
| 그림을 클립보드로 복사 | 아직 안 됨 |
| 폴더 연결(Termux 등) | 아직 안 됨 |
| 화면 나누기(여러 문서 나란히) | 아직 안 됨 |

아직 안 되는 기능을 누르면 "아직 iPhone·iPad에서는 지원하지 않는 기능이에요."라고 알려 줍니다.

## Mac에서 앱 만들기

준비물: Mac, Xcode(App Store에서 설치), Homebrew(Mac용 프로그램 설치 도구), Node.js.

1. 필요한 도구를 설치합니다. (터미널에서)
   ```sh
   brew install xcodegen node
   ```
2. 편집기와 엔진을 먼저 만듭니다. Android 앱과 같은 순서입니다. (README.md의 빌드 설명 참고)
   - 엔진: `bash scripts/build-engine.sh <rhwp 소스 폴더>` 다음 `node scripts/install-engine.mjs .build/engine`
   - 편집기: `node scripts/build-studio.mjs --upstream <rhwp 소스 폴더>`
3. Xcode 프로젝트를 만듭니다.
   ```sh
   cd ios
   xcodegen generate
   ```
   `ios/Hwpxxx.xcodeproj` 가 생깁니다. (이 파일은 저장소에 올리지 않습니다. 필요할 때마다 다시 만들면 됩니다.)
4. `Hwpxxx.xcodeproj` 를 Xcode로 열고, 위쪽에서 실행할 기기(시뮬레이터 또는 연결한 iPhone·iPad)를 고른 뒤 실행(Run) 단추를 누릅니다.
   - 실제 기기에 설치하려면 Xcode의 Signing & Capabilities에서 본인 Apple 계정(Team)을 골라야 합니다.

빌드할 때마다 `ios/scripts/sync-web-assets.sh` 가 자동으로 실행되어 편집기 파일(`app/src/main/assets`)을 앱 안으로 복사합니다. 이때 엔진이나 편집기 파일이 없거나 오래되었으면 Android 빌드처럼 **빌드를 멈추고** 이유를 알려 줍니다.

## Mac 없이 "빌드가 되는지"만 확인하기 (GitHub Actions)

이 확인은 앱에 들어가는 것(`ios/`, 편집기 파일, 엔진·편집기 고정값과 패치)이 바뀐 PR과 main 푸시에서 자동으로 돕니다. 직접 실행하려면:

1. GitHub 저장소 페이지에서 **Actions** 탭을 엽니다.
2. 왼쪽 목록에서 **iOS build check** 를 고릅니다.
3. 오른쪽의 **Run workflow** 를 누르고, 확인할 브랜치를 고른 뒤 다시 **Run workflow** 를 누릅니다.
4. 잠시 뒤 초록색 체크가 나오면 iPhone·iPad용 앱이 문제없이 만들어진다는 뜻입니다. 빨간색이면 단계를 눌러 오류 내용을 볼 수 있습니다.

이 확인은 두 가지를 합니다. 서명·설치·배포는 하지 않습니다.

- 시뮬레이터용으로 앱을 컴파일합니다(Debug·Release).
- iPad와 iPhone 시뮬레이터에서 앱을 실제로 띄워, 화면의 한글 키보드로 글을 치고(받침 이동·지우기 포함) → 저장 → 앱을 다시 켜서 열기 → 이어 쓰고 원래 파일에 저장까지 해 봅니다. 저장된 파일은 문서 엔진으로 다시 읽어 친 글과 같은지, 백업이 남았는지 확인합니다. 화면 사진은 실행 결과의 **Artifacts**(`ios-simulator-iPad`, `ios-simulator-iPhone`)에 있습니다.

## 만든 사람을 위한 메모 (구조)

| 경로 | 내용 |
|---|---|
| `ios/project.yml` | XcodeGen 설정 (iOS 16.4 이상, 버전은 `app/build.gradle`과 같게, 번들 ID `kr.offline.hwp`, 표시 이름 hwpxxx) |
| `ios/Hwpxxx/Info.plist` | "파일" 앱에 hwpxxx 폴더 보이기, 제자리 열기, HWP·HWPX·HML 문서 종류 |
| `ios/Hwpxxx/EditorViewController.swift` | 편집 화면(WKWebView), 페이지 대화상자, 앱 전환 시 복구 저장 |
| `ios/Hwpxxx/AppSchemeHandler.swift` | 앱 안의 편집기 파일을 `hwpxxx://localhost/` 주소로 전달 (Android와 같은 보안 헤더) |
| `ios/Hwpxxx/Shim/offline-native-shim.js` | 편집기에 `OfflineNative` 연결을 심는 작은 스크립트 |
| `ios/Hwpxxx/NativeBridge.swift` | `studio-host.js` 요청 처리 (Android `MainActivity`와 같은 요청·응답 모양) |
| `ios/Hwpxxx/DocumentStore.swift`, `DraftStore.swift`, `RecentStore.swift` | 문서 폴더, 복구 자료, 최근 문서 |
| `ios/Hwpxxx/HwpxPackage.swift` | HWPX 내용 검사(위험한 XML 차단, 크기 한도)와 저장 전 압축 정리 (Android `FileStore`와 같은 규칙) |
| `ios/scripts/sync-web-assets.sh` | 엔진·편집기 검사 후 `app/src/main/assets` 를 앱으로 복사 |
| `.github/workflows/ios.yml` | 빌드 확인 (관련 파일이 바뀐 PR·main 푸시, 또는 직접 실행) |
| `ios/HwpxxxUITests/EditorSmokeTests.swift`, `tests/ios-saved-document.mjs` | 시뮬레이터에서 앱을 실제로 쓰는 시험과, 저장된 파일의 내용 확인 |
| `tests/ios-bridge.test.mjs` | Mac 없이 돌릴 수 있는 검사 (`node --test tests/ios-bridge.test.mjs`) |
