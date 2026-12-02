import Foundation
import Combine

enum WeatherMode: String, CaseIterable, Identifiable {
    case snow = "눈"
    case rain = "비"

    var id: String { rawValue }
}

enum SnowIntensity: String, CaseIterable, Identifiable {
    case light = "잔잔함"
    case medium = "보통"
    case heavy = "함박눈"
    case blizzard = "폭설"

    var id: String { rawValue }

    func label(for mode: WeatherMode) -> String {
        switch mode {
        case .snow: return rawValue
        case .rain:
            switch self {
            case .light: return "가랑비"
            case .medium: return "보통비"
            case .heavy: return "장대비"
            case .blizzard: return "폭우"
            }
        }
    }

    var raindropsPerSecondPer1000Pt: Double {
        switch self {
        case .light: return 65
        case .medium: return 155
        case .heavy: return 290
        case .blizzard: return 460
        }
    }

    var maxRaindropsPer1000Pt: Int {
        switch self {
        case .light: return 95
        case .medium: return 210
        case .heavy: return 360
        case .blizzard: return 540
        }
    }

    var flakesPerSecondPer1000Pt: Double {
        switch self {
        case .light: return 22
        case .medium: return 55
        case .heavy: return 110
        case .blizzard: return 200
        }
    }

    var maxFlakesPer1000Pt: Int {
        switch self {
        case .light: return 110
        case .medium: return 240
        case .heavy: return 420
        case .blizzard: return 680
        }
    }

    var accumulationMultiplier: CGFloat {
        switch self {
        case .light: return 0.55
        case .medium: return 1.0
        case .heavy: return 1.55
        case .blizzard: return 2.2
        }
    }
}

enum SnowDepthPreset: String, CaseIterable, Identifiable {
    case shallow = "얕게"
    case normal = "보통"
    case deep = "수북이"

    var id: String { rawValue }

    var maxBottomDepth: CGFloat {
        switch self {
        case .shallow: return 34
        case .normal: return 62
        case .deep: return 105
        }
    }

    var maxWindowDepth: CGFloat {
        switch self {
        case .shallow: return 18
        case .normal: return 32
        case .deep: return 50
        }
    }
}

enum WindowDropLimitPreset: String, CaseIterable, Identifiable {
    case low = "적게"
    case normal = "보통"
    case high = "많이"
    case unlimited = "무제한"

    var id: String { rawValue }

    /// Maximum simultaneous falling snow particles shed from windows (Int.max = unlimited)
    var maxBurstParticles: Int {
        switch self {
        case .low: return 100
        case .normal: return 320
        case .high: return 900
        case .unlimited: return Int.max
        }
    }

    /// Maximum snow clumps emitted per frame when dragging/shaking a window edge
    var maxEmitPerEvent: Int {
        switch self {
        case .low: return 5
        case .normal: return 12
        case .high: return 28
        case .unlimited: return 120
        }
    }

    /// Maximum flakes spawned across a closed/hidden window's top/bottom edge
    var closedWindowMaxParticles: Int {
        switch self {
        case .low: return 10
        case .normal: return 24
        case .high: return 60
        case .unlimited: return 400
        }
    }
}

@MainActor
final class SnowPreferences: ObservableObject {
    private let defaults = UserDefaults.standard

    @Published var isPaused: Bool = false
    @Published var isPlayMode: Bool = false
    @Published var isMelting: Bool = false
    @Published var isPlacingSnowplow: Bool = false
    @Published var snowplowPlacementFacingRight: Bool = true

    @Published var weatherMode: WeatherMode {
        didSet { defaults.set(weatherMode.rawValue, forKey: "weatherMode") }
    }

    @Published var lightningEnabled: Bool {
        didSet { defaults.set(lightningEnabled, forKey: "lightningEnabled") }
    }

    @Published var behindWindows: Bool {
        didSet { defaults.set(behindWindows, forKey: "behindWindows") }
    }

    @Published var accumulateOnWindowBottoms: Bool {
        didSet { defaults.set(accumulateOnWindowBottoms, forKey: "accumulateOnWindowBottoms") }
    }

    @Published var cursorPushSnowballs: Bool {
        didSet { defaults.set(cursorPushSnowballs, forKey: "cursorPushSnowballs") }
    }

    @Published var intensity: SnowIntensity {
        didSet { defaults.set(intensity.rawValue, forKey: "intensity") }
    }

    @Published var windStrength: Double {
        didSet { defaults.set(windStrength, forKey: "windStrength") }
    }

    @Published var maxSnowDepth: SnowDepthPreset {
        didSet { defaults.set(maxSnowDepth.rawValue, forKey: "maxSnowDepth") }
    }

    @Published var windowDropLimit: WindowDropLimitPreset {
        didSet { defaults.set(windowDropLimit.rawValue, forKey: "windowDropLimit") }
    }

    @Published var soundEnabled: Bool {
        didSet { defaults.set(soundEnabled, forKey: "soundEnabled") }
    }

    @Published var soundVolume: Double {
        didSet { defaults.set(soundVolume, forKey: "soundVolume") }
    }

    @Published var autoPauseFullScreen: Bool {
        didSet { defaults.set(autoPauseFullScreen, forKey: "autoPauseFullScreen") }
    }

    @Published var lowPowerThrottling: Bool {
        didSet { defaults.set(lowPowerThrottling, forKey: "lowPowerThrottling") }
    }

    // Transient status indicators for the UI
    @Published var isAutoPausedByFullScreen: Bool = false
    @Published var isLowPowerActive: Bool = false
    @Published var activeSnowballCount: Int = 0
    @Published var activeSnowmanCount: Int = 0
    @Published var activeSnowplowCount: Int = 0

    init() {
        if let rawMode = defaults.string(forKey: "weatherMode"), let parsedMode = WeatherMode(rawValue: rawMode) {
            self.weatherMode = parsedMode
        } else {
            self.weatherMode = .snow
        }
        self.lightningEnabled = defaults.object(forKey: "lightningEnabled") as? Bool ?? true
        self.behindWindows = defaults.object(forKey: "behindWindows") as? Bool ?? false
        self.accumulateOnWindowBottoms = defaults.object(forKey: "accumulateOnWindowBottoms") as? Bool ?? true
        self.cursorPushSnowballs = defaults.object(forKey: "cursorPushSnowballs") as? Bool ?? false
        if let raw = defaults.string(forKey: "intensity"), let parsed = SnowIntensity(rawValue: raw) {
            self.intensity = parsed
        } else {
            self.intensity = .medium
        }
        self.windStrength = defaults.object(forKey: "windStrength") as? Double ?? 0.12
        if let raw = defaults.string(forKey: "maxSnowDepth"), let parsed = SnowDepthPreset(rawValue: raw) {
            self.maxSnowDepth = parsed
        } else {
            self.maxSnowDepth = .normal
        }
        if let rawDrop = defaults.string(forKey: "windowDropLimit"), let parsedDrop = WindowDropLimitPreset(rawValue: rawDrop) {
            self.windowDropLimit = parsedDrop
        } else {
            self.windowDropLimit = .normal
        }
        self.soundEnabled = defaults.object(forKey: "soundEnabled") as? Bool ?? true
        self.soundVolume = defaults.object(forKey: "soundVolume") as? Double ?? 0.25
        self.autoPauseFullScreen = defaults.object(forKey: "autoPauseFullScreen") as? Bool ?? true
        self.lowPowerThrottling = defaults.object(forKey: "lowPowerThrottling") as? Bool ?? true
        self.isLowPowerActive = ProcessInfo.processInfo.isLowPowerModeEnabled
    }
}
