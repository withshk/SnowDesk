import SwiftUI

struct ControlPopoverView: View {
    @ObservedObject var preferences: SnowPreferences
    let onSummonSnowball: () -> Void
    let onPlaceSnowplow: () -> Void
    let onTriggerLightning: () -> Void
    let onMeltSnow: () -> Void
    let onClearSnow: () -> Void
    let onQuit: () -> Void

    private var isRain: Bool { preferences.weatherMode == .rain }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            headerSection
            weatherModeSection
            Divider()
            quickModesSection
            Divider()
            weatherSlidersSection
            Divider()
            actionsSection
            Divider()
            audioAndSystemSection
            Divider()
            footerGuideSection
        }
        .padding(14)
        .frame(width: 306)
    }

    // MARK: - Header

    private var headerSection: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: isRain
                                ? [Color(red: 0.24, green: 0.34, blue: 0.58), Color(red: 0.36, green: 0.56, blue: 0.80)]
                                : [Color(red: 0.25, green: 0.56, blue: 0.92), Color(red: 0.45, green: 0.78, blue: 0.98)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 30, height: 30)
                Image(systemName: isRain ? "cloud.rain.fill" : "snowflake")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.white)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("SnowDesk")
                    .font(.system(size: 14, weight: .semibold))
                Text(statusText)
                    .font(.system(size: 11))
                    .foregroundColor(statusColor)
            }

            Spacer()

            Button {
                preferences.isPaused.toggle()
            } label: {
                Image(systemName: preferences.isPaused ? "play.fill" : "pause.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 28, height: 26)
            }
            .buttonStyle(.bordered)
            .help(preferences.isPaused ? "재개 (⌘⇧P)" : "일시정지 (⌘⇧P)")
        }
    }

    private var statusText: String {
        if preferences.isPaused { return "일시정지됨" }
        if preferences.isAutoPausedByFullScreen { return "전체화면 앱 감지 — 자동 절전" }
        if isRain {
            return "비 내리는 중 · \(preferences.intensity.label(for: .rain))"
        }
        if preferences.isPlacingSnowplow { return "제설차 놓을 위치를 클릭하세요" }
        if preferences.isPlayMode { return "눈놀이 모드 활성 중" }
        if preferences.isMelting { return "눈이 서서히 녹는 중..." }
        return "눈덩이 \(preferences.activeSnowballCount) · 눈사람 \(preferences.activeSnowmanCount) · 제설차 \(preferences.activeSnowplowCount)"
    }

    private var statusColor: Color {
        if preferences.isPaused || preferences.isAutoPausedByFullScreen { return .orange }
        if preferences.isPlayMode { return .accentColor }
        return .secondary
    }

    // MARK: - Weather Switch (Snow / Rain)

    private var weatherModeSection: some View {
        Picker("", selection: $preferences.weatherMode) {
            Text("❄️ 눈").tag(WeatherMode.snow)
            Text("🌧️ 비").tag(WeatherMode.rain)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
    }

    // MARK: - Quick Modes

    private var quickModesSection: some View {
        HStack(spacing: 8) {
            if isRain {
                Toggle(isOn: $preferences.lightningEnabled) {
                    Label(
                        preferences.lightningEnabled ? "번개 켜짐" : "번개 꺼짐",
                        systemImage: preferences.lightningEnabled ? "bolt.fill" : "bolt.slash.fill"
                    )
                    .font(.system(size: 12, weight: .medium))
                }
                .toggleStyle(.button)
                .tint(preferences.lightningEnabled ? .indigo : .secondary)
                .controlSize(.regular)
                .frame(maxWidth: .infinity)
                .help("비 모드에서 자동 천둥·번개 효과를 켜거나 끕니다")
            } else {
                Toggle(isOn: $preferences.isPlayMode) {
                    Label("눈놀이 모드", systemImage: "hand.draw.fill")
                        .font(.system(size: 12, weight: .medium))
                }
                .toggleStyle(.button)
                .controlSize(.regular)
                .frame(maxWidth: .infinity)
                .help("클릭을 눈 인터랙션에 전용 할당합니다 (⌘⇧S)")
            }

            Picker("", selection: $preferences.behindWindows) {
                Text("창 위").tag(false)
                Text("배경만").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 118)
            .help("열린 창 위에도 효과를 표시할지, 배경화면 뒤에만 표시할지 전환합니다")
        }
    }

    // MARK: - Weather Sliders

    private var weatherSlidersSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(isRain ? "강수량" : "강설량")
                        .font(.system(size: 12, weight: .medium))
                    Spacer()
                    Text(preferences.intensity.label(for: preferences.weatherMode))
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
                Picker("", selection: $preferences.intensity) {
                    ForEach(SnowIntensity.allCases) { level in
                        Text(level.label(for: preferences.weatherMode)).tag(level)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("바람")
                        .font(.system(size: 12, weight: .medium))
                    Spacer()
                    Text(windDescription)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
                Slider(value: $preferences.windStrength, in: -1.0...1.0)
                    .controlSize(.small)
            }

            if !isRain {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("최대 적설 높이")
                            .font(.system(size: 12, weight: .medium))
                        Spacer()
                        Text(preferences.maxSnowDepth.rawValue)
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    }
                    Picker("", selection: $preferences.maxSnowDepth) {
                        ForEach(SnowDepthPreset.allCases) { preset in
                            Text(preset.rawValue).tag(preset)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("창 낙하 눈 개수")
                            .font(.system(size: 12, weight: .medium))
                        Spacer()
                        Text(preferences.windowDropLimit.rawValue)
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    }
                    Picker("", selection: $preferences.windowDropLimit) {
                        ForEach(WindowDropLimitPreset.allCases) { preset in
                            Text(preset.rawValue).tag(preset)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
            }
        }
    }

    private var windDescription: String {
        let w = preferences.windStrength
        if abs(w) < 0.08 { return "고요함" }
        let pct = Int(abs(w) * 100)
        return w > 0 ? "우풍 \(pct)%" : "좌풍 \(pct)%"
    }

    // MARK: - Actions

    private var actionsSection: some View {
        VStack(spacing: 6) {
            if isRain {
                HStack(spacing: 6) {
                    Button {
                        onTriggerLightning()
                    } label: {
                        Label("번개 치기", systemImage: "bolt.fill")
                            .font(.system(size: 11.5, weight: .semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.indigo)
                    .controlSize(.small)
                    .disabled(!preferences.lightningEnabled)
                    .help(preferences.lightningEnabled ? "지금 바로 하늘에 번개와 천둥 소리를 울립니다" : "번개가 꺼져 있습니다 (위에서 '번개 켜짐'으로 전환하세요)")

                    Button {
                        onClearSnow()
                    } label: {
                        Label("물기 닦기", systemImage: "drop.triangle")
                            .font(.system(size: 11.5, weight: .medium))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("창 위의 물기와 남은 눈을 깨끗이 치웁니다")
                }
            } else {
                HStack(spacing: 6) {
                    Button {
                        onPlaceSnowplow()
                    } label: {
                        Label("제설차 놓기", systemImage: "car.side.fill")
                            .font(.system(size: 11.5, weight: .semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                    .controlSize(.small)
                    .help("제설차를 꺼내 원하는 창·위젯·바닥 위에 내려놓아 눈을 치웁니다 (⌘⇧T)")

                    Button {
                        onSummonSnowball()
                    } label: {
                        Label("눈덩이", systemImage: "circle.fill")
                            .font(.system(size: 11.5, weight: .medium))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("화면에 새 눈덩이를 하나 떨어뜨립니다")
                }

                HStack(spacing: 6) {
                    Button {
                        onMeltSnow()
                    } label: {
                        Label("녹이기", systemImage: "sun.max")
                            .font(.system(size: 11.5, weight: .medium))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("쌓인 눈과 눈사람을 서서히 녹입니다 (⌘⇧C)")

                    Button {
                        onClearSnow()
                    } label: {
                        Label("모두 치우기", systemImage: "trash")
                            .font(.system(size: 11.5, weight: .medium))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("쌓인 눈과 오브젝트를 즉시 치웁니다")
                }
            }
        }
    }

    // MARK: - Sound & Power Options

    private var audioAndSystemSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Toggle(isOn: $preferences.soundEnabled) {
                    Label(isRain ? "빗소리·효과음" : "효과음", systemImage: preferences.soundEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill")
                        .font(.system(size: 12))
                }
                .toggleStyle(.checkbox)

                Slider(value: $preferences.soundVolume, in: 0.0...1.0)
                    .controlSize(.small)
                    .disabled(!preferences.soundEnabled)
            }

            if !isRain {
                Toggle("창 아래 테두리에도 눈 쌓기", isOn: $preferences.accumulateOnWindowBottoms)
                    .font(.system(size: 11.5))
                    .toggleStyle(.checkbox)
                    .disabled(preferences.behindWindows)
                    .help("열린 창 하단 테두리에도 눈이 쌓이고 양 끝에서 자연스럽게 흘러내립니다")

                Toggle("커서로 눈덩이 밀어 굴리기", isOn: $preferences.cursorPushSnowballs)
                    .font(.system(size: 11.5))
                    .toggleStyle(.checkbox)
                    .help("켜면 커서만 스쳐도 눈덩이가 굴러가고, 끄면 커서를 올릴 때 멈춰서 클릭으로 잡기 쉬워집니다")
            }

            Toggle("전체화면 앱 실행 시 자동 절전", isOn: $preferences.autoPauseFullScreen)
                .font(.system(size: 11.5))
                .toggleStyle(.checkbox)

            HStack {
                Toggle("저전력 모드 시 프레임 절감 (30fps)", isOn: $preferences.lowPowerThrottling)
                    .font(.system(size: 11.5))
                    .toggleStyle(.checkbox)
                if preferences.isLowPowerActive && preferences.lowPowerThrottling {
                    Text("작동 중")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(.orange)
                }
            }
        }
    }

    // MARK: - Footer Tips & Quit

    private var footerGuideSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text("조작 팁")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundColor(.secondary)
                if isRain {
                    Text("• 창·위젯에 빗방울과 유리 광택 반사가 맺히고 흘러내려요")
                    Text("• 창 위 물방울을 커서로 쓱 닦아내거나 빗속을 휘저을 수 있어요")
                    Text("• '물기 닦기'(⌘⇧C)로 창 위 물방울과 습기를 한 번에 닦아냅니다")
                } else {
                    Text("• 커서로 쌓인 눈을 쓸면 눈이 밀리고 눈덩이가 굴러요")
                    Text("• 눈덩이를 잡아 다른 눈덩이 위에 올리면 눈사람 완성!")
                    Text("• 제설차 놓기(⌘⇧T) 후 드래그해 눈 치우기 (우클릭: 방향 전환)")
                    Text("• ⌥(Option) 드래그로 바로 뭉치기 · 눈사람 우클릭 꾸미기")
                }
            }
            .font(.system(size: 10.5))
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button("SnowDesk 종료") {
                    onQuit()
                }
                .buttonStyle(.plain)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundColor(.red.opacity(0.85))
            }
        }
    }
}
