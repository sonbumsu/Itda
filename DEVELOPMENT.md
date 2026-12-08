# Itda 개발 문서

사용법은 [README.md](README.md)에, 요구사항과 설계는 [SPEC.md](SPEC.md)에 있어요. 이 문서는 코드를 고치거나 시험하려는 사람을 위한 거예요.

## 진행 상황 (v0.1)

| 기능 | 상태 |
|---|---|
| 같은 Wi‑Fi에서 맥 자동 검색 (Bonjour) + IP 직접 입력 | ✅ |
| 6자리 PIN 인증 | ✅ 맥에서 확인함 |
| **서브 모니터 모드**: 아이패드 크기의 가상 디스플레이를 만들어 Retina로 전송 | ✅ 맥에서 확인함 |
| **미러링 모드**: 맥 메인 화면 전송 | ✅ 맥에서 확인함 |
| H.264 하드웨어 인코딩/디코딩, 네트워크가 느릴 때 프레임 건너뛰기 | ✅ |
| fps / 비트레이트 / 왕복 지연시간 표시 | ✅ |
| **브라우저 뷰어**: 앱 설치 없이 Safari로 접속 (서브 모니터 / 미러링, 터치 조작) | ✅ 맥의 Chrome에서 확인함, 아이패드 Safari는 기기 테스트 필요 |
| 브라우저 뷰어: 바뀐 부분만 JPEG + 움직임이 많을 때 H.264 | ✅ 맥의 Chrome에서 확인함, 아이패드 Safari는 기기 테스트 필요 |
| 아이패드 앱: 터치 → 맥 마우스 (탭=클릭, 드래그, 길게 누르기=오른쪽 클릭, 두 손가락 스크롤) | ⚠️ 코드만 작성, 기기 테스트 필요 |
| 아이패드 앱: 애플펜슬로 그리기 (누르기/끌기) | ⚠️ 코드만 작성, 기기 테스트 필요 |
| 아이패드 앱: 보기 전용 모드, 세 손가락 탭으로 컨트롤 막대 열기 | ⚠️ 코드만 작성, 기기 테스트 필요 |

"맥에서 확인함"은 아이패드 대신 맥에서 같은 연결·디코딩 코드를 돌려 시험했다는 뜻이에요. ([테스트](#테스트) 참고)
아이패드 앱(UIKit/SwiftUI) 코드는 Xcode가 있어야 빌드할 수 있어서, 아직 실제 기기에서 돌려 보지 않았어요.

## 폴더 구조

```
Shared/   두 앱이 같이 쓰는 코드: 프로토콜, TCP 연결, H.264 변환
Mac/      맥 메뉴 막대 앱: 화면 캡처, 인코딩, 가상 디스플레이, 입력 주입
Mac/Web/  브라우저 뷰어 페이지 (맥 앱이 52021 포트로 보여 줌)
Mac/Updates.swift  새 버전 확인·익명 사용 통계 (등대 연동)
iPad/     아이패드 앱: 맥 검색, 영상 표시, 터치 입력
Tests/    자체 테스트 (Xcode 없이 실행)
Tools/    probe: 아이패드 없이 맥 앱을 시험하는 클라이언트
          mux-test.mjs: 브라우저 영상 재생 시험
Vendor/LighthouseSDK/  등대 SDK 복사본 (scripts/update-lighthouse.sh로 갱신, 직접 고치지 않음)
scripts/  빌드 스크립트, 로컬 서명, SDK 복사
project.yml  XcodeGen 프로젝트 설정
```

## 맥 앱 빌드

Xcode 없이 Command Line Tools(`xcode-select --install`)만으로 빌드해요.

```bash
./scripts/build-mac.sh          # release
./scripts/build-mac.sh debug    # 디버그 빌드
open ~/Library/Caches/Itda/build/Itda.app
```

결과물은 `~/Library/Caches/Itda/build`에 만들어요. 프로젝트가 iCloud Drive 안에 있으면 확장 속성 때문에 코드 서명이 실패하고, 동기화 중에 파일이 바뀌어 빌드가 깨질 수 있기 때문이에요. 다른 곳에 만들고 싶으면 `ITDA_BUILD_DIR` 환경 변수를 쓰세요.

Xcode로 빌드하려면 아래 [아이패드 앱 빌드](#아이패드-앱-빌드)처럼 프로젝트를 만들고 `ItdaHost` 타깃을 실행해요.

### 서명용 인증서

ad-hoc 서명은 빌드할 때마다 서명이 바뀌어요. 그러면 macOS가 매번 다른 앱으로 보고 화면 기록·손쉬운 사용 권한을 다시 물어요. 그래서 빌드 스크립트([scripts/signing.sh](scripts/signing.sh))는 처음 실행할 때 **이 맥 전용 자체 서명 인증서**를 만들고, 그 인증서로 앱을 서명해요.

- 인증서는 `~/Library/Application Support/Itda/signing/`의 **Itda 전용 키체인**에 들어가요. 로그인 키체인은 건드리지 않아요.
- `codesign`이 인증서를 찾을 수 있도록, 이 키체인을 사용자 키체인 검색 목록에 추가해요.
- 되돌리려면 아래 명령을 실행하고 그 폴더를 지우면 돼요.
  ```bash
  security list-keychains -d user -s ~/Library/Keychains/login.keychain-db
  rm -rf ~/Library/Application\ Support/Itda/signing
  ```
- 인증서로 서명하지 못하면 ad-hoc 서명으로 대신해요. 이때는 빌드할 때마다 권한을 다시 허용해야 해요.

## 배포용 맥 앱 만들기

```bash
./scripts/release-mac.sh   # → dist/Itda-<버전>.zip (Apple Silicon + Intel, 임시 서명)
```

내 맥에서 쓰는 앱(`~/Library/Caches/Itda/build/Itda.app`)은 건드리지 않아요. 만든 zip을 GitHub Releases에 올려요.

## 앱 아이콘

`Tools/make_icon.swift`가 코드로 그려요. 고친 뒤 프로젝트 루트에서:

```bash
swiftc -O Tools/make_icon.swift -o /tmp/make_icon && /tmp/make_icon   # → Mac/AppIcon.icns, docs/icon.png
```

## 아이패드 앱 빌드

```bash
brew install xcodegen
xcodegen            # Itda.xcodeproj 생성
open Itda.xcodeproj
```

1. Xcode에서 `ItdaViewer` 타깃을 선택해요.
2. **Signing & Capabilities** → Team에서 본인 Apple ID를 골라요. 무료 계정이면 앱이 7일 동안 유지돼요.
3. 아이패드를 케이블로 연결하고 실행해요. 처음 한 번은 아이패드의 설정 → 개인정보 보호 및 보안 → **개발자 모드**를 켜야 해요.
4. 아이패드 앱은 iPadOS 17 이상이 필요해요. 앱의 목록에서 맥을 누르고 모드와 PIN을 입력하면 연결돼요. 안 되면 아이패드의 설정 → 개인정보 보호 및 보안 → 로컬 네트워크에서 Itda가 켜져 있는지 확인해요.

| 아이패드 앱 전용 동작 | 맥에서 |
|---|---|
| 애플펜슬 | 바로 누르고 끌기 |

## 화면 전송 방식

### 아이패드 앱 (TCP, 포트는 Bonjour로 찾음)

VideoToolbox 하드웨어 H.264로 인코딩해서 보내요. 화면에 변화가 없으면 프레임을 보내지 않아요. 뷰어가 밀리면 새 프레임을 버리고, 다음에 키프레임을 보내요.

### 브라우저 뷰어 (HTTP + WebSocket, 포트 52021)

브라우저의 H.264 디코더(WebCodecs)는 HTTPS에서만 쓸 수 있어요. 그래서 화면이 바뀌는 정도에 따라 보내는 방식을 바꿔요. ([Mac/BrowserEncoder.swift](Mac/BrowserEncoder.swift))

| 상황 | 보내는 방식 | 특징 |
|---|---|---|
| 글자 입력, 마우스, 작은 변화 | 앞 화면에서 바뀐 64px 칸만 **JPEG** 조각으로 | 글자가 선명하고 데이터가 아주 적어요 |
| 화면의 20% 이상이 3프레임 연속 바뀜 (스크롤, 창 이동, 영상) | **H.264** | JPEG보다 몇 배 작아요 |
| 영상 중 0.6초 동안 잠잠함 | 남은 영상 프레임을 다 보낸 뒤, 화면 전체를 JPEG로 한 번 | 흐려진 화면을 다시 선명하게 |

- **바뀐 칸 찾기** ([Mac/FrameDiff.swift](Mac/FrameDiff.swift)): 마지막으로 보낸 화면을 복사해 두고, 새 화면과 64px 칸 단위로 바이트를 비교해요. 바뀐 칸은 사각형 몇 개로 묶어요. 60% 이상 바뀌면 화면 전체를 한 장으로 보내요.
- **H.264 재생** ([Mac/Web/viewer.html](Mac/Web/viewer.html)): http에서도 되는 **MediaSource**(브라우저에 있으면 `ManagedMediaSource`)를 써요. 받은 H.264 프레임을 브라우저에서 한 장씩 fragmented MP4 조각(moof+mdat)으로 포장해 `<video>`에 넣어요. 영상 구간마다 MediaSource를 새로 만들고, 재생 위치가 0.1초 넘게 밀리면 맨 끝으로 건너뛰어요. 구간이 끝나면(JPEG가 오면) `<video>`를 숨겨 캔버스가 보이게 해요.
- **흐름 제어**: 브라우저는 프레임을 처리할 때마다 `frameAck`를 보내요. 맥은 ack를 기다리는 프레임이 3장이면 새 프레임을 버려요. 그래서 네트워크가 느려도 지연이 쌓이지 않고 fps만 내려가요.
- MediaSource를 지원하지 않는 브라우저는 hello에 `browserVideo: false`를 보내고, JPEG만 받아요.

메시지 형식은 [Shared/Protocol.swift](Shared/Protocol.swift)에 있어요. `viewer.html`의 상수(`T`)와 같아야 해요.

## 테스트

```bash
./scripts/build-mac.sh debug
B=~/Library/Caches/Itda/build

# 프로토콜, H.264 인코딩→디코딩, TCP 왕복, WebSocket·웹 서버, JPEG 조각, 브라우저 인코더 전환
$B/selftest

# 브라우저 뷰어의 H.264 → MP4 조각 변환을 진짜 Chrome(헤드리스)에서 시험 (Node와 Chrome 필요)
$B/selftest --dump-h264 $B/frames.h264
node Tools/mux-test.mjs $B/frames.h264

# 맥 앱을 켠 상태에서 아이패드 앱 대신 접속해 영상을 받고 디코딩해 본다
$B/probe --pin <PIN> --mode mirror --seconds 5
$B/probe --pin <PIN> --mode extend --seconds 5   # 가상 디스플레이가 잠깐 생겼다 사라짐
```

화면에 변화가 없으면 프레임을 보내지 않아요. 그래서 화면이 멈춰 있으면 probe에 찍히는 fps가 낮게 나와요.

## 알려진 한계와 다음 할 일

- **암호화 없음**: PIN으로 접속은 막지만 영상은 암호화하지 않아요. 브라우저 뷰어도 `http://`예요. (SPEC N‑06: TLS 적용 예정. HTTPS가 되면 브라우저에서 WebCodecs로 H.264를 더 낮은 지연으로 디코딩할 수 있어요)
- **비공개 API**: 가상 디스플레이는 `CGVirtualDisplay`를 써요. App Store에 올릴 수 없고, macOS 업데이트 후 동작이 바뀔 수 있어요.
- **전송**: SPEC에 적은 QUIC 대신 TCP를 써요. 프레임은 건너뛰지만, 비트레이트를 자동으로 조절하는 기능은 아직 없어요.
- **브라우저 뷰어**: 영상(MediaSource) 재생은 맥의 Chrome에서만 확인했어요. 애플펜슬 필압과 하드웨어 키보드 입력은 아직 없어요.
- **아이패드 앱**: 연결이 끊겼을 때 자동으로 다시 연결하지 않아요. (브라우저 뷰어는 10초 동안 다시 연결해요)
- **회전**: 서브 모니터 모드에서 연결한 뒤 아이패드를 돌리면 화면 비율이 맞지 않아요.
- **아직 없는 기능**: 아이패드 화면을 맥에 미러링(ReplayKit), 펜슬 필압, 키보드 입력
