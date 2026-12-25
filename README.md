# hwpxxx 0.7.1 (Android · iPhone·iPad)

개인용 오프라인 HWP/HWPX 문서 앱입니다. 앱 ID `kr.offline.hwp`, Android 11(API 30) 이상, 문서 엔진 rhwp 0.9.3(MIT).
인터넷 권한이 없고 광고·분석·원격 글꼴·외부 전송이 없습니다. 문서는 기기 안에서만 처리합니다.

## 이 저장소의 출처

사용자가 올린 `hwpxxx-0.1.2.apk`(SHA-256 `a146cdd1…2104`)가 기준입니다. 0.1.2의 Android 원본은 찾지 못했기 때문에, 아래 순서로 **재구축**했습니다. 0.1.2 원본을 그대로 이어받은 저장소가 아닙니다.

1. 복구한 0.1.1 Android 프로젝트(Gradle, MainActivity, FileStore)를 뼈대로 가져왔습니다.
2. 웹 자산(app.js, native.css, engine-worker.js, 로고)을 0.1.2 APK에서 추출한 것으로 교체했습니다.
3. 0.1.2 APK의 classes.dex를 역컴파일(jadx)해 0.1.1에 없던 네이티브 동작을 소스로 옮겼습니다. 삭제 브리지, 첫 HWP 덮어쓰기 백업, HWPX 중앙 디렉터리·암호화 항목 검사, 테마별 시스템 바, 키보드를 고려한 inset, 메모리 부족 응답이 여기에 해당합니다. 아이콘·테마 리소스도 0.1.2 APK에서 가져왔습니다.
4. 그 위에 2026-10-18 최종 디자인(문서함, 권한 안내 3화면, 설정 팝업)과 편집 변경을 반영했습니다.

자세한 변경과 검증 결과는 [docs/CHANGES-0.2.0.md](docs/CHANGES-0.2.0.md)에 있습니다. 0.1.1 당시 문서와 테스트 기록은 `docs/history-0.1.1/`에 보관했고, 현재 버전의 통과 근거로 쓰지 않습니다.

## 구조

| 경로 | 내용 |
|---|---|
| `app/src/main/java/kr/offline/hwp/MainActivity.java` | WebView, 로컬 가상 origin, Native 브리지(`OfflineNative`) |
| `app/src/main/java/kr/offline/hwp/FileStore.java` | 경로 검증, 문서 검증, 원자적 저장, 백업, 이동 |
| `app/src/main/assets/studio-host.js` | 데스크톱 편집기의 Android 파일·복구·글꼴·클립보드·인쇄 연결 |
| `app/src/main/assets/studio/` | 고정한 데스크톱 Studio에서 생성하는 편집기 번들 (Git 제외) |
| `config/android-studio.json`, `patches/rhwp-studio/` | 본가 rhwp-studio(v0.9.3)와 hwpxxx 패치 시리즈(편집기 기능 + Android 연결)의 빌드 고정 정보 |
| `app/src/main/assets/app.js` | 명시적으로 선택하는 기존 문서함·편집기 테스트 경로 |
| `app/src/main/java/kr/offline/hwp/FontStore.java` | 가져온 TTF/OTF/TTC의 비공개 영구 보관·검증 |
| `app/src/main/assets/intro.js` | 파일 접근 미허용 안내 3화면과 전환 |
| `app/src/main/assets/library.css` | 승인 디자인에서 생성한 문서함·안내·팝업 스타일 (`scripts/make_library_css.py`) |
| `app/src/main/assets/engine*`, `fonts/`, `icons.js` | rhwp 0.9.3, Noto Sans KR, Lucide (원래 라이선스 포함) |
| `design/latest-inline-fragment.html` | 승인 디자인 원본 |
| `tests/` | FileStore JVM 시험, 브라우저 미리보기 서버, 안내 화면 타이밍 시험, rhwp 샘플 문서 |
| `ios/` | iPhone·iPad용 첫 버전: 같은 편집기를 쓰는 iOS 앱 (빌드 방법·지원 범위: [docs/IOS.md](docs/IOS.md)) |

## 0.7.1 메뉴 누르기
메뉴가 열린 채 다른 메뉴 제목을 손가락·펜으로 누르면 한 번에 그 메뉴로 옮겨 갑니다. iPhone·iPad에서는 메뉴 제목 색만 바뀌고 열리지 않던 문제와 앱을 켠 뒤 첫 탭이 늦던 문제도 고쳤습니다. [변경 안내](docs/CHANGES-0.7.1.md)

## 0.7.0 rhwp v0.9.3 기준선
엔진·편집기를 rhwp v0.9.3으로 옮겼습니다(손잡이로 표 전체 크기 조절, 표 칸 안 단 나누기, 글자 서식·차트·글맵시 저장 보강). 글 입력 때 다시 그리는 범위를 줄여 20쪽 문서에서 글자당 약 0.46초 걸리던 것이 0.11초가 되었습니다. 모양 복사는 언어별 글꼴을 따로 지킵니다. iPhone·iPad 앱은 최소 버전을 iOS 16.4로 바로잡고 빌드 확인을 자동화했습니다. [변경 안내](docs/CHANGES-0.7.0.md)

## 0.6.0 탭을 없애고 화면 나누기만 남김
문서 탭을 없앴습니다. 새 문서·열기·최근 문서·파일 앱으로 연 문서는 새 탭을 만들지 않고 지금 칸에서 열며, 저장하지 않은 변경이 있으면 먼저 저장 여부를 묻습니다. 이미 열려 있는 파일을 다시 열면 그 칸으로 옮겨 갑니다. 두 문서 나란히 보기(화면 나누기)는 그대로 쓸 수 있습니다. [변경 안내](docs/CHANGES-0.6.0.md)

## 0.5.0 rhwp v0.9.2 기준선
엔진·편집기를 rhwp v0.9.2로 옮겼습니다(표·글상자 배치 보존, HWP·HWPX 저장 보강, PDF 가져오기 보정). 메모는 본가 메모 기능(입력 > 메모 넣기, 여백 메모 카드, 메모 목록)을 쓰고 작성자는 마지막 작성자로 채웁니다. 조합 중 연속 단축키, 붙여넣기 실패 시 대체·되돌리기, 중첩 표 행·열 삽입 뒤 캐럿, 암호 문서 저장 중 복구, 인쇄 쪽 수, 다른 이름으로 저장 형식 선택을 고쳤습니다. [변경 안내](docs/CHANGES-0.5.0.md)

## 0.4.2 닫은 탭이 "새 문서"로 되살아나지 않게
파일 앱으로 문서를 열 때 옆에 "새 문서" 탭이 더 생기던 문제를 고쳤습니다. 탭을 닫으면 그 탭의 복구 자료를 함께 지우고(남은 다른 문서의 복구 자료는 확인 후), 다시 실행할 때는 복구 자료가 있는 탭만 "복구 문서"로 되살립니다. 문서 읽기 실패 문구에 단계를 표시합니다. [변경 안내](docs/CHANGES-0.4.2.md)

## 0.4.1 빈 탭 정리와 그림 든 HWPX 저장·열기
빈 "새 문서" 탭에서 문서를 열면 그 탭을 사용합니다(탭이 두 개 생기지 않음). 그림이 든 HWP를 HWPX로 저장할 때 거부되던 문제와 rhwp로 만든 HWPX가 열리지 않던 문제를 고쳤습니다. [변경 안내](docs/CHANGES-0.4.1.md)

## 0.4.0 rhwp v0.9.1 기준선과 본가 수준 보강
rhwp v0.9.1 엔진·편집기, PDF 가져오기, HWP 3.0 열기, 터치·펜 편집(길게 눌러 선택·손잡이·표 칸 블록·개체·눈금자), 인쇄 쪽 범위와 100쪽 제한 해소, 인쇄의 등록 글꼴 사용. [변경 안내](docs/CHANGES-0.4.0.md)

## 0.3.4 태블릿 실사용 수정 묶음

HWPX 저장(파일 형식 선택·같은 이름 덮어쓰기), 한글 조합(숫자 뒤 중복·조합 중 단축키·낱말 단위 되돌리기), 블록·표 칸·셀 블록 편집, 찾기·바꾸기, 문단·글자 서식, 문자표, 화살표 초점을 고쳤습니다. [변경 안내](docs/CHANGES-0.3.4.md)

## 0.3.3 조합 중 깜빡임 수정

삼성 키보드처럼 낱말 전체를 조합 구간으로 두는 입력기에서 쓴 글자 전체가 깜빡이던 것을, 지금 조합 중인 글자만 표시하도록 고쳤습니다. [변경 안내](docs/CHANGES-0.3.3.md)

## 0.3.2 스크롤바·모두 찾기·글꼴 보강

앱 이름을 hwpxxx로 되돌리고, 편집기 오른쪽의 항상 보이는 스크롤바(쪽 표시, 메모·찾은 자리 표시), 모두 찾기, 한글 조합 중 글자 흔들림 수정, TTC·옛 한글 글꼴 가져오기를 더했습니다. 내용은 [변경 안내](docs/CHANGES-0.3.2.md)를 참고하세요.

## 0.3.1 사용성·속도 개선

열기·저장 대화상자, 외부에서 연 문서의 원본 저장, 한글 조합 글자 크기, 큰 문서 여는 시간, 글꼴 폴더 가져오기를 손봤습니다. 내용과 측정값은 [변경 안내](docs/CHANGES-0.3.1.md)를 참고하세요.

## 0.3.0 편집 및 태블릿 지원

메모·형광펜(본체 단추 즉시 적용 + 팔레트 ▾)·모양 복사·문단 간격·자간/장평·표 칸 합치기를 본가 rhwp 위에 얹었습니다. 갤럭시 탭 S7 가로 화면에서는 오른쪽 편집 패널을 사용하고 회전 중에도 입력을 유지합니다. 범위와 기기 시험 상태는 [변경 안내](docs/CHANGES-0.3.0.md)를 참고하세요.

현재 개발 브랜치는 **데스크톱의 실제 편집기 코드**를 기본 화면으로 사용합니다. 단축키·마우스 선택·툴팁·서식·표·쪽·개체 명령을 공유하고, Android 파일 저장과 내려받은 글꼴 등록을 연결합니다. 사용법과 검증 구분은 [DeX 데스크톱 편집기](docs/DEX-DESKTOP-PARITY.md), 글꼴의 형식·보관 방식은 [글꼴 안내](docs/ANDROID-FONTS.md)를 참고하세요. 실행한 검사와 기기 확인 범위는 [검증 기록](docs/DEX-VALIDATION.md)에 정리했습니다.

새 문서와 파일은 현재 편집 칸에서 엽니다. 최상단 **도구 오른쪽의 화면 나누기**로 두 문서를 나란히 볼 수 있습니다. 저장 확인과 이전 버전의 복구 문서 사용법은 [문서 작업공간](docs/DEX-WORKSPACE.md)에 있습니다.

## 빌드

먼저 `config/android-engine.json`의 커밋을 별도 rhwp 작업 사본에 체크아웃하고 Rust nightly-2026-02-01(rust-src 및 wasm32-unknown-unknown 타깃), wasm-bindgen-cli 0.2.127로 `bash scripts/build-engine.sh <rhwp 작업 사본>`을 실행하세요. 새 엔진은 GitHub Actions에서도 빌드합니다.

이어서 Node.js 22 이상으로 공유 편집기를 빌드합니다. 작업 사본에는 `rhwp-studio`, `assets/fonts`, `assets/logo`와 upstream 라이선스 파일도 있어야 합니다. `npm ci`는 고정한 잠금 파일의 의존성을 설치합니다.

```bash
node scripts/install-engine.mjs .build/engine
node scripts/build-studio.mjs --upstream .build/rhwp --run-tests
node scripts/verify-studio.mjs
```

엔진 또는 Studio가 없거나 빌드 정보와 파일 해시가 맞지 않으면 Gradle 빌드는 중단됩니다. 생성한 런타임 파일을 소스 변경으로 커밋하지 않습니다.

JDK 17과 Android SDK(platform 35, build-tools 35.0.0)가 필요합니다. `local.properties`에 다음을 적습니다. 이 파일은 커밋하지 않습니다.

```
sdk.dir=C\:/path/to/android-sdk
release.storeFile=C\:/path/to/hwpxxx-release.jks
release.passwordFile=C\:/path/to/keystore-password.txt
```

```bash
./gradlew.bat assembleRelease
```

서명 설정이 없으면 서명되지 않은 release APK가 만들어집니다.

## 시험

```bash
node tests/engine-fixtures.mjs
```

```bash
javac -encoding UTF-8 -d build/fs-test app/src/main/java/kr/offline/hwp/FileStore.java tests/FileStoreTest.java && java -cp build/fs-test kr.offline.hwp.FileStoreTest tests/fixtures/문서.hwp tests/fixtures/문서.hwpx
```

```bash
node tests/preview-server.mjs 8765
```

미리보기 서버를 켠 상태에서, playwright-core와 로컬 Chrome으로 안내 화면을 측정합니다.

```bash
node tests/intro-timing.cjs http://localhost:8765
```

미리보기 서버는 Android 대신 가짜 브리지를 쓰고, `tests/fixtures`의 임시 사본에서 실제로 파일을 바꿉니다. Android 기기 시험을 대신하지 않습니다.


## Termux 프로젝트 검색

기본 편집기에서는 `Ctrl+O`로 파일 열기 대화상자를 띄운 뒤 **폴더 연결**에서 Android 폴더 선택 화면의 프로젝트 폴더를 선택합니다. 기존 테스트 편집기는 설정의 **Termux 프로젝트 폴더 연결**을 사용합니다. 하위 폴더의 HWP/HWPX를 검색하고 열 수 있으며, 편집 결과는 기기 저장공간에 복사본으로 저장합니다. 연결은 재시작 후에도 유지됩니다. 연결 해제는 Termux 파일을 삭제하지 않습니다. 자세한 동작과 실제 APK 검증 범위는 [DeX 시험 문서](docs/DEX-QA.md)를 참고하세요.
