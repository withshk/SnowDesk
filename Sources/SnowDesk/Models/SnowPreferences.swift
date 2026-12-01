import Foundation
import Combine

enum SnowIntensity: String, CaseIterable, Identifiable {
    case light = "잔잔함"
    case medium = "보통"
    case heavy = "함박눈"
    case blizzard = "폭설"

    var id: String { rawValue }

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

@MainActor
final class SnowPreferences: ObservableObject {
    private let defaults = UserDefaults.standard

    @Published var isPaused: Bool = false
    @Published var isPlayMode: Bool = false
    @Published var isMelting: Bool = false

    @Published var behindWindows: Bool {
        didSet { defaults.set(behindWindows, forKey: "behindWindows") }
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

    init() {
        self.behindWindows = defaults.object(forKey: "behindWindows") as? Bool ?? false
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
        self.soundEnabled = defaults.object(forKey: "soundEnabled") as? Bool ?? true
        self.soundVolume = defaults.object(forKey: "soundVolume") as? Double ?? 0.25
        self.autoPauseFullScreen = defaults.object(forKey: "autoPauseFullScreen") as? Bool ?? true
        self.lowPowerThrottling = defaults.object(forKey: "lowPowerThrottling") as? Bool ?? true
        self.isLowPowerActive = ProcessInfo.processInfo.isLowPowerModeEnabled
    }
}
