import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let preferences = SnowPreferences()
    private var overlayManager: ScreenOverlayManager?
    private var statusBarController: StatusBarController?
    private var hotkeyManager: GlobalHotkeyManager?
    private var antiAppNapToken: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        // Prevent macOS App Nap & background timer coalescing so snowfall stays silky-smooth
        // at 60fps even while switching focus between other apps and Stage Manager windows!
        antiAppNapToken = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "SnowDesk real-time desktop snow physics and overlay rendering"
        )

        let manager = ScreenOverlayManager(preferences: preferences)
        self.overlayManager = manager

        self.statusBarController = StatusBarController(
            preferences: preferences,
            onSummonSnowball: { [weak manager] in
                manager?.summonSnowballOnActiveScreen()
            },
            onPlaceSnowplow: { [weak manager] in
                manager?.startSnowplowPlacement()
            },
            onTriggerLightning: { [weak manager] in
                manager?.triggerLightningOnActiveScreen()
            },
            onMeltSnow: { [weak manager] in
                manager?.triggerMelt()
            },
            onClearSnow: { [weak manager] in
                manager?.clearAllSnow()
            },
            onQuit: {
                NSApp.terminate(nil)
            }
        )

        self.hotkeyManager = GlobalHotkeyManager { [weak self] action in
            guard let self else { return }
            switch action {
            case .togglePlayMode:
                self.preferences.isPlayMode.toggle()
            case .togglePause:
                self.preferences.isPaused.toggle()
            case .meltSnow:
                self.overlayManager?.triggerMelt()
            case .placeSnowplow:
                self.overlayManager?.startSnowplowPlacement()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let token = antiAppNapToken {
            ProcessInfo.processInfo.endActivity(token)
            antiAppNapToken = nil
        }
        overlayManager?.shutdown()
    }
}
