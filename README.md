# ❄️ SnowDesk (macOS & Windows)

KoiArt(코이아트)의 인터랙티브 겨울 눈 효과에서 영감을 받은 **macOS (Swift 네이티브)** & **Windows (C# .NET 8 WPF 네이티브)** 데스크톱 눈놀이 앱입니다.

## 📥 다운로드

[GitHub Releases](https://github.com/withshk/SnowDesk/releases)에서 OS에 맞는 파일을 받아 바로 실행할 수 있습니다.

- **macOS (Apple Silicon & Intel 공용, macOS 14 Sonoma 이상)**: `SnowDesk-v*-macOS-Universal.dmg`
  - `.dmg`를 열어 `SnowDesk.app`을 `Applications`로 드래그하세요.
  - 최초 실행 시 macOS 보안 경고가 뜨면 **우클릭 → 열기** 또는 터미널에서 `xattr -cr /Applications/SnowDesk.app` 실행 후 열 수 있습니다.
- **Windows (Windows 10/11 64-bit, 별도 설치 불필요)**: `SnowDesk-v*-Windows-x64.exe`
  - 단일 실행 파일이므로 더블클릭하면 바로 시스템 트레이에서 실행됩니다.
  - 최초 실행 시 Windows SmartScreen 경고가 뜨면 **추가 정보 → 실행**을 클릭하세요.

## ✨ 주요 기능

- **실제 창 & Dock / 작업표시줄 연동 적설**:
  - 열려 있는 앱 창 상단, macOS Dock / Windows 작업표시줄, 화면 하단에 부드럽게 눈이 쌓입니다.
  - 창을 오른쪽으로 드래그하면 관성으로 눈이 왼쪽 끝으로 미끄러져 폭포처럼 쏟아지고, 흔들면 눈가루와 눈사람이 흩어집니다.
- **스마트 하이브리드 조작 (클릭 방해 없음)**:
  - 평소 클릭은 아래 앱으로 100% 통과합니다.
  - 마우스 커서를 쌓인 눈 위로 휘저으면 눈이 밀리고, 꾸준히 쓸면 **눈덩이**가 저절로 굴러 만들어집니다.
  - 눈덩이/눈사람 위에 커서를 올리면 바로 잡아 **드래그·던지기·쌓기**가 가능합니다.
  - `⌥(Option)`(macOS) / `Alt`(Windows) 드래그 또는 **눈놀이 모드**로 어디서든 자유롭게 눈을 뭉칠 수 있습니다.
- **눈사람 조립 & 물리 반응**:
  - 눈덩이 2~3개를 쌓으면 당근 코·단추 눈·나뭇가지 팔·랜덤 모자/목도리가 자동으로 생깁니다.
  - 완성된 눈사람을 **우클릭**하면 모자·목도리·표정을 바꿀 수 있습니다.
  - 눈덩이를 세게 던져 맞추거나 창을 세게 흔들면 눈사람이 쓰러지며 눈가루와 모자가 날아갑니다.
- **시스템 최적화 & 사운드**:
  - 창 위 / 배경 전용 모드 전환, 강설량·바람·적설 높이 조절, 눈덩이 소환·녹이기·치우기
  - 코드 합성 겨울 효과음(음소거/볼륨 조절), 멀티모니터 지원, 전체화면 앱 자동 절전, 저전력/배터리 절약 시 30fps 자동 절감
  - 별도 관리자 권한 / 손쉬운 사용 / 화면 녹화 권한 없이 바로 동작합니다.

## ⌨️ 글로벌 단축키

| 동작 | macOS | Windows |
|---|---|---|
| 눈놀이 모드 켜기/끄기 | `⌘ ⇧ S` | `Ctrl + Shift + S` |
| 눈 내림 일시정지/재개 | `⌘ ⇧ P` | `Ctrl + Shift + P` |
| 쌓인 눈 서서히 녹이기 | `⌘ ⇧ C` | `Ctrl + Shift + C` |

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
