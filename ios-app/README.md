# 실시간 한글 자막 iOS 앱 (`LiveCaption`)

아이폰 한 대에서 유튜브 등 다른 앱 영상을 보면서 화면 위 PIP(Picture-in-Picture)로 실시간 한글 자막을 띄우기 위한 네이티브 iOS 앱입니다.

- **BroadcastExtension (`ReplayKit`)**: 다른 앱 오디오(`audioApp`)를 캡처해 16kHz Int16 PCM으로 맥 자막 서버에 전송
- **LiveCaption (본체 앱)**: 맥 자막 서버로부터 번역된 한글 자막만 수신해 `AVSampleBufferDisplayLayer` + `AVPictureInPictureController`로 PIP 표시
- **무료 애플 계정 호환**: App Groups 권한을 쓰지 않고 맥 서버가 중계하므로 무료 Apple ID(7일 갱신)로 바로 설치 가능

---

## 1. 사전 준비 (최초 1회)

1. 맥 **App Store**에서 **Xcode**(무료) 설치
2. 아이폰 `설정 → 개인정보 보호 및 보안 → 개발자 모드` 켜기(iOS 16+)
3. 다른 맥에서 새로 클론했다면 `Secrets.xcconfig.example`을 복사해 `Secrets.xcconfig` 생성:
   ```bash
   cp Secrets.xcconfig.example Secrets.xcconfig
   ```
   (현재 맥에는 이미 `Secrets.xcconfig`가 설정되어 있습니다.)

---

## 2. 아이폰에 설치하기 (Xcode)

1. `ios-app/LiveCaption.xcodeproj` 열기
2. 왼쪽 프로젝트(`LiveCaption`) 클릭 → **Signing & Capabilities** 탭:
   - **`LiveCaption`** 타깃: `Team`에서 본인 Apple ID(Personal Team) 선택
   - **`BroadcastExtension`** 타깃: 동일하게 `Team` 선택
   - Bundle Identifier가 이미 사용 중이라는 오류가 나면 `Secrets.xcconfig`의 `APP_BUNDLE_PREFIX` 값을 본인만의 고유 이름(예: `com.yourname.livecaption`)으로 바꾼 뒤 `xcodegen generate` 실행
3. 아이폰을 맥에 연결(또는 동일 와이파이 무선 디버깅)하고 상단 실행 대상에서 **내 아이폰** 선택 → **▶ (Run)** 버튼 클릭
4. 아이폰에서 처음 실행 시 **"신뢰할 수 없는 개발자"** 안내가 뜨면:
   - 아이폰 `설정 → 일반 → VPN 및 기기 관리 → 개발자 앱`에서 본인 계정 **신뢰** 선택

---

## 3. 유튜브 보면서 사용하는 방법

1. 맥 자막 서버(`local-server`)와 Tailscale Funnel이 켜져 있는지 확인(현재 맥은 상시 구동 중)
2. 아이폰에서 **실시간자막** 앱 열기 → 상단 상태가 **"자막 수신 대기 중..."**인지 확인
3. **1단계 · 화면 방송 시작** 옆 아이콘 탭 → **`자막 방송`** 선택 → **`방송 시작`** 탭
4. **2단계 · 자막 PIP 띄우기** 버튼 탭 → 검은 자막 PIP 창이 뜨면 홈 화면으로 나가서 **유튜브 앱** 실행
5. 사용 종료 시 상단 빨간 방송 표시 또는 제어 센터 화면 기록 아이콘으로 방송 중지

---

## 참고 사항

- **7일 갱신 (무료 Apple ID)**: 무료 계정은 앱 서명이 7일 후 만료됩니다. 앱이 안 열리면 맥과 연결해 Xcode에서 **▶** 버튼만 다시 누르면 기존 설정 그대로 7일 연장됩니다.
- **DRM 앱 제한**: 넷플릭스, 디즈니+, 쿠팡플레이 등 복사 방지(DRM)가 걸린 앱은 iOS 시스템 정책상 오디오가 차단됩니다. 유튜브, 트위치, 일반 웹 영상 등에서는 정상 동작합니다.
