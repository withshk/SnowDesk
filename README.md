# ❄️🌧️ SnowDesk (macOS & Windows)

KoiArt(코이아트)의 인터랙티브 데스크톱 효과에서 영감을 받은 **macOS (Swift + Metal GPU 네이티브)** & **Windows (C# .NET 8 WPF 네이티브)** 데스크톱 눈·비 오버레이 앱입니다.

## 📥 다운로드

[GitHub Releases](https://github.com/withshk/SnowDesk/releases)에서 OS에 맞는 파일을 받아 바로 실행할 수 있습니다.

- **macOS (Apple Silicon & Intel 공용, macOS 14 Sonoma 이상)**: `SnowDesk-v*-macOS-Universal.dmg`
  - `.dmg`를 열어 `SnowDesk.app`을 `Applications`로 드래그하세요.
  - 최초 실행 시 macOS 보안 경고가 뜨면 **우클릭 → 열기** 또는 터미널에서 `xattr -cr /Applications/SnowDesk.app` 실행 후 열 수 있습니다.
- **Windows (Windows 10/11 64-bit, 별도 설치 불필요)**: `SnowDesk-v*-Windows-x64.exe`
  - 단일 실행 파일이므로 더블클릭하면 바로 시스템 트레이에서 실행됩니다.
  - 최초 실행 시 Windows SmartScreen 경고가 뜨면 **추가 정보 → 실행**을 클릭하세요.

## ✨ 주요 기능

### ❄️ 눈 모드 (Snow Mode)
- **실제 창 · 위젯 · 스테이지 매니저 · Dock / 작업표시줄 연동 적설**:
  - 열려 있는 앱 창, macOS 데스크톱 위젯, 3D 기울어진 스테이지 매니저 썸네일(경사 흘러내림 포함), Dock / 작업표시줄, 화면 하단에 부드럽고 유기적으로 눈이 쌓입니다.
  - 창을 드래그하면 120Hz ProMotion 커서 동기화로 끊김 없이 따라오며 관성에 의해 눈이 반대쪽 끝으로 폭포처럼 쏟아집니다.
- **스마트 하이브리드 조작 (클릭 방해 없음)**:
  - 평소 클릭은 아래 앱으로 100% 통과합니다.
  - 커서로 쌓인 눈을 쓸면 눈이 밀리고 눈덩이가 굴러 만들어지며, 눈덩이를 잡아 쌓아 **2~3단 눈사람**(모자·목도리·당근 코, 우클릭 꾸미기, 던져 부수기)을 만들 수 있습니다.
  - `⌥(Option)`(macOS) / `Alt`(Windows) 드래그 또는 **눈놀이 모드**로 어디서든 바로 눈을 뭉칠 수 있습니다.
- **미니 제설차 🚜**:
  - **제설차 놓기(`⌘⇧T` / `Ctrl+Shift+T`)**로 원하는 창·위젯·바닥 위에 배치하면 쌓인 눈과 눈덩이·눈사람을 시원하게 쓸며 앞쪽 벽 밖으로 달려 사라집니다. (우클릭으로 방향 전환)

### 🌧️ 비 모드 (Rain Mode)
- **다층 빗줄기 · 물방울 튐 · 물결**:
  - 바람과 강수량(가랑비 / 보통비 / 장대비 / 폭우)에 맞춰 빗줄기가 내리고 창·위젯·Dock·작업표시줄·바닥에 닿으며 물보라와 물결이 퍼집니다.
- **창 유리 광택 반사 & 입체 물방울 맺힘**:
  - 열려 있는 창과 위젯(스테이지 매니저 3D 원근 포함)의 가려지지 않은 영역에만 자연스러운 2중 사선 유리 반사광과 입체 굴절 물방울이 맺혀 줄줄 흘러내립니다.
  - 마우스 커서로 창 위 물방울을 직접 쓱 닦아내거나, **물기 닦기(`⌘⇧C` / `Ctrl+Shift+C`)** 스퀴지 효과로 화면 전체의 물방울과 습기를 한 번에 닦아낼 수 있습니다.
- **천둥·번개 ON/OFF & 실시간 빗소리**:
  - 메뉴에서 **번개 켜짐 / 번개 꺼짐**을 바로 전환할 수 있으며, 원할 때 **번개 치기** 버튼으로 천둥·번개를 울릴 수 있습니다.

### ⚡ 성능 & 시스템
- **macOS Metal GPU 120Hz 렌더링**, **별도 권한 불필요**(손쉬운 사용 / 화면 녹화 / 관리자 권한 0개)
- 창 위 / 배경 전용 모드, 코드 합성 겨울·빗소리 효과음(음소거/볼륨), 멀티모니터 지원, 전체화면 앱 자동 절전, 저전력/배터리 절약 시 30fps 자동 절감

## ⌨️ 글로벌 단축키

| 동작 | macOS | Windows |
|---|---|---|
| 눈놀이 모드 켜기/끄기 | `⌘ ⇧ S` | `Ctrl + Shift + S` |
| 제설차 놓기 | `⌘ ⇧ T` | `Ctrl + Shift + T` |
| 일시정지 / 재개 | `⌘ ⇧ P` | `Ctrl + Shift + P` |
| 눈 녹이기 / 물기 닦기 | `⌘ ⇧ C` | `Ctrl + Shift + C` |

## 🛠️ 직접 빌드

### macOS
```bash
./build_app.sh          # 현재 아키텍처용 SnowDesk.app 빌드
./package_dmg.sh        # Universal(arm64+x86_64) .dmg & .zip 패키징
```

### Windows
```powershell
dotnet publish windows/SnowDesk.Windows.csproj -c Release -r win-x64 --self-contained true -p:PublishSingleFile=true
```
