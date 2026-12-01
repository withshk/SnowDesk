import AppKit
import Combine
import QuartzCore

/// Transparent, borderless, non-activating full-screen overlay panel for a single NSScreen.
/// Non-activating panel ensures clicking/dragging a snowball never steals window focus from active apps!
final class SnowOverlayPanel: NSPanel {
    init(screen: NSScreen) {
        super.init(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        canHide = false
        collectionBehavior = [
            .canJoinAllSpaces,
            .stationary,
            .ignoresCycle,
            .fullScreenAuxiliary
        ]
        // Keep overlay above Dock (20) & normal windows (0), below Menu Bar (24) & Popovers (101)
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) + 1)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Manages one overlay panel + SnowWorld per connected monitor, handling multi-monitor hotplug,
/// frame-rate throttling (Low Power Mode), screen sleep, and full-screen app auto-pause.
@MainActor
final class ScreenOverlayManager {
    private struct ScreenRig {
        let screen: NSScreen
        let panel: SnowOverlayPanel
        let world: SnowWorld
        let canvas: SnowCanvasView
        var isHiddenForFullScreen: Bool = false
    }

    private let preferences: SnowPreferences
    private let windowTracker = WindowTracker()
    private let soundEngine: SnowSoundEngine

    private var rigs: [ScreenRig] = []
    private var timer: Timer?
    private var lastTickTime: CFTimeInterval = CACurrentMediaTime()
    private var windowPollAccumulator: CFTimeInterval = 0
    private var activeWindowMotionTimer: CFTimeInterval = 0
    private var statsSyncAccumulator: CFTimeInterval = 0
    private var isScreenAsleep: Bool = false
    private var didOverrideCursor: Bool = false

    private var cancellables = Set<AnyCancellable>()

    init(preferences: SnowPreferences) {
        self.preferences = preferences
        self.soundEngine = SnowSoundEngine(preferences: preferences)

        rebuildRigs()
        observeSystemEvents()
        observePreferences()
        startLoop()
    }

    func shutdown() {
        timer?.invalidate()
        timer = nil
        for rig in rigs {
            rig.panel.orderOut(nil)
            rig.panel.close()
        }
        rigs.removeAll()
    }

    // MARK: - Actions from Menu Bar / Hotkeys

    func summonSnowballOnActiveScreen() {
        let mouse = NSEvent.mouseLocation
        if let active = rigs.first(where: { $0.screen.frame.contains(mouse) }) ?? rigs.first {
            active.world.summonSnowball()
        }
    }

    func clearAllSnow() {
        preferences.isMelting = false
        for rig in rigs {
            rig.world.clearAllSnow()
            rig.canvas.needsDisplay = true
        }
        syncStats()
    }

    func triggerMelt() {
        preferences.isMelting = true
    }

    // MARK: - Rig Lifecycle & Multi-Monitor Support

    private func rebuildRigs() {
        for rig in rigs {
            rig.panel.orderOut(nil)
            rig.panel.close()
        }
        rigs.removeAll()

        let screens = NSScreen.screens
        let primaryScreen = screens.first(where: { abs($0.frame.origin.x) < 0.5 && abs($0.frame.origin.y) < 0.5 }) ?? screens.first

        for screen in screens {
            let panel = SnowOverlayPanel(screen: screen)
            let world = SnowWorld(bounds: screen.frame.size)
            world.audioDelegate = soundEngine
            let isPrimary = (screen === primaryScreen)
            let canvas = SnowCanvasView(
                frame: NSRect(origin: .zero, size: screen.frame.size),
                world: world,
                preferences: preferences,
                isPrimaryScreen: isPrimary
            )
            panel.contentView = canvas
            applyLayerLevel(to: panel)
            panel.setFrame(screen.frame, display: true)
            panel.orderFrontRegardless()

            let rig = ScreenRig(screen: screen, panel: panel, world: world, canvas: canvas)
            rigs.append(rig)
        }

        // Immediate initial window sync so welcome dusting appears right away
        pollWindows(dt: 1.0 / 60.0)
    }

    private func applyLayerLevel(to panel: SnowOverlayPanel) {
        if preferences.behindWindows {
            // Above wallpaper & desktop icons, strictly behind all normal application windows
            panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        } else {
            // Above normal windows & Dock, strictly below Menu Bar & Popovers
            panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) + 1)
        }
    }

    private func observePreferences() {
        preferences.$behindWindows
            .dropFirst()
            .sink { [weak self] _ in
                guard let self else { return }
                for rig in self.rigs {
                    self.applyLayerLevel(to: rig.panel)
                }
                self.pollWindows(dt: 1.0 / 60.0)
            }
            .store(in: &cancellables)

        preferences.$lowPowerThrottling
            .dropFirst()
            .sink { [weak self] _ in
                self?.restartTimerForCurrentPowerMode()
            }
            .store(in: &cancellables)

        preferences.$isPlayMode
            .dropFirst()
            .sink { [weak self] isPlay in
                guard let self else { return }
                if !isPlay && self.didOverrideCursor {
                    NSCursor.arrow.set()
                    self.didOverrideCursor = false
                }
                for rig in self.rigs {
                    rig.canvas.needsDisplay = true
                }
            }
            .store(in: &cancellables)
    }

    private func observeSystemEvents() {
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.rebuildRigs()
            }
        }

        NotificationCenter.default.addObserver(
            forName: NSNotification.Name.NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.preferences.isLowPowerActive = ProcessInfo.processInfo.isLowPowerModeEnabled
                self.restartTimerForCurrentPowerMode()
            }
        }

        let wsCenter = NSWorkspace.shared.notificationCenter
        wsCenter.addObserver(
            forName: NSWorkspace.screensDidSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.isScreenAsleep = true
            }
        }
        wsCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.isScreenAsleep = false
                self?.lastTickTime = CACurrentMediaTime()
            }
        }
    }

    // MARK: - Main Simulation & Render Loop

    private func targetFrameInterval() -> TimeInterval {
        if preferences.lowPowerThrottling && ProcessInfo.processInfo.isLowPowerModeEnabled {
            return 1.0 / 30.0
        }
        return 1.0 / 60.0
    }

    private func startLoop() {
        restartTimerForCurrentPowerMode()
    }

    private func restartTimerForCurrentPowerMode() {
        timer?.invalidate()
        lastTickTime = CACurrentMediaTime()
        let interval = targetFrameInterval()
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tick()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func tick() {
        let now = CACurrentMediaTime()
        let dt = CGFloat(min(max(now - lastTickTime, 1.0 / 240.0), 1.0 / 24.0))
        lastTickTime = now

        if isScreenAsleep { return }

        // Adaptive window polling:
        // Instant 60Hz whenever left mouse button is held (e.g. grabbing/dragging a window!)
        // or right after window motion, dropping smoothly to 15Hz when idle.
        activeWindowMotionTimer = max(0, activeWindowMotionTimer - Double(dt))
        let isDraggingAnywhere = (NSEvent.pressedMouseButtons & 1) != 0
        let pollInterval: CFTimeInterval = (isDraggingAnywhere || activeWindowMotionTimer > 0)
            ? (1.0 / 60.0)
            : (1.0 / 15.0)
        windowPollAccumulator += Double(dt)
        if windowPollAccumulator >= pollInterval {
            let pollDt = CGFloat(windowPollAccumulator)
            windowPollAccumulator = 0
            pollWindows(dt: pollDt)
        }

        if preferences.isPaused {
            // Ensure mouse events stay click-through while paused
            for rig in rigs {
                if !rig.panel.ignoresMouseEvents {
                    rig.panel.ignoresMouseEvents = true
                }
            }
            return
        }

        let globalMouse = NSEvent.mouseLocation
        let optionPressed = NSEvent.modifierFlags.contains(.option)
        var anyInteractiveCursor = false

        for idx in 0..<rigs.count {
            let rig = rigs[idx]
            if rig.isHiddenForFullScreen {
                if !rig.panel.ignoresMouseEvents {
                    rig.panel.ignoresMouseEvents = true
                }
                continue
            }

            let screenFrame = rig.screen.frame
            let cursorOnThisScreen = screenFrame.contains(globalMouse)
            let localMouse: CGPoint? = cursorOnThisScreen
                ? CGPoint(x: globalMouse.x - screenFrame.minX, y: globalMouse.y - screenFrame.minY)
                : nil

            rig.world.step(
                dt: dt,
                preferences: preferences,
                cursorLocalPoint: localMouse,
                optionPressed: optionPressed
            )

            // Smart Hybrid Click-Through Control!
            // Keep top 34pt menu bar strip ALWAYS click-through unless actively dragging so menu bar is never blocked.
            var shouldCaptureMouse = false
            if rig.world.isActivelyDragging {
                shouldCaptureMouse = true
            } else if let lp = localMouse {
                let inMenuBarStrip = lp.y > (screenFrame.height - 34)
                if !inMenuBarStrip {
                    if preferences.isPlayMode {
                        shouldCaptureMouse = true
                    } else if rig.world.hoveredTarget != nil {
                        shouldCaptureMouse = true
                    } else if optionPressed && rig.world.isPointNearSnow(at: lp, margin: 34) {
                        shouldCaptureMouse = true
                    }
                }
            }

            if rig.panel.ignoresMouseEvents == shouldCaptureMouse {
                rig.panel.ignoresMouseEvents = !shouldCaptureMouse
            }

            if cursorOnThisScreen && shouldCaptureMouse {
                anyInteractiveCursor = true
                rig.canvas.updateCursorShape()
                didOverrideCursor = true
            }

            rig.canvas.needsDisplay = true
        }

        if !anyInteractiveCursor && didOverrideCursor {
            NSCursor.arrow.set()
            didOverrideCursor = false
        }

        // Sync UI counters occasionally (~4Hz) to avoid SwiftUI churn
        statsSyncAccumulator += Double(dt)
        if statsSyncAccumulator >= 0.25 {
            statsSyncAccumulator = 0
            syncStats()
        }
    }

    private func pollWindows(dt: CGFloat) {
        var anyFullScreen = false
        let includeWindows = !preferences.behindWindows

        for idx in 0..<rigs.count {
            let snapshot = windowTracker.captureSnapshot(for: rigs[idx].screen, includeWindows: includeWindows)
            let hideForFS = preferences.autoPauseFullScreen && snapshot.hasFullScreenApp
            if hideForFS { anyFullScreen = true }

            if rigs[idx].isHiddenForFullScreen != hideForFS {
                rigs[idx].isHiddenForFullScreen = hideForFS
                if hideForFS {
                    rigs[idx].panel.orderOut(nil)
                } else {
                    rigs[idx].panel.orderFrontRegardless()
                }
            }

            if !hideForFS {
                rigs[idx].world.syncSurfaces(with: snapshot.ledges, dt: dt, preferences: preferences)
                if rigs[idx].world.surfaces.values.contains(where: { $0.isWindow && (abs($0.vx) > 5 || abs($0.vy) > 5) }) {
                    activeWindowMotionTimer = 0.6
                }
            }
        }

        if preferences.isAutoPausedByFullScreen != anyFullScreen {
            preferences.isAutoPausedByFullScreen = anyFullScreen
        }
    }

    private func syncStats() {
        let totalBalls = rigs.reduce(0) { $0 + $1.world.snowballs.count }
        let totalMen = rigs.reduce(0) { $0 + $1.world.snowmen.count }
        if preferences.activeSnowballCount != totalBalls {
            preferences.activeSnowballCount = totalBalls
        }
        if preferences.activeSnowmanCount != totalMen {
            preferences.activeSnowmanCount = totalMen
        }
    }
}
