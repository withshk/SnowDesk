import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let preferences = SnowPreferences()
    private var overlayManager: ScreenOverlayManager?
    private var statusBarController: StatusBarController?
    private var hotkeyManager: GlobalHotkeyManager?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        let manager = ScreenOverlayManager(preferences: preferences)
        self.overlayManager = manager

        self.statusBarController = StatusBarController(
            preferences: preferences,
            onSummonSnowball: { [weak manager] in
                manager?.summonSnowballOnActiveScreen()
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
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        overlayManager?.shutdown()
    }
}
