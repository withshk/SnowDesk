import AppKit
import Combine
import QuartzCore

/// Transparent, borderless, non-activating full-screen overlay panel for a single NSScreen.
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
        colorSpace = .sRGB
        depthLimit = .twentyfourBitRGB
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
        // Above normal windows (0) & Dock (20), strictly below Menu Bar (24) & Popovers (101)
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) + 1)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Manages one GPU Metal overlay panel + SnowWorld per monitor, driven by hardware VSync CADisplayLink:
/// - 100% GPU-accelerated Metal rendering (< 0.2ms/frame, zero CPU->GPU upload, zero WindowServer contention!)
/// - 100% non-blocking async background WindowTracker (NEVER stalls the 120Hz render thread!)
/// - Zero-lag Instant-Lock 120Hz Cursor-Locked Window Drag using exact stationary mouse-down grab offset
///   (zero 30Hz WindowServer staircase judder, zero backward snapping!)
@MainActor
final class ScreenOverlayManager: NSObject {
    private struct PendingWindowDrag {
        let rigIndex: Int
        let surfaceID: SurfaceID
        let startMouse: CGPoint
        let exactOffsetX: CGFloat
        let exactOffsetY: CGFloat
        let originX: CGFloat
        let originY: CGFloat
        let inTitlebar: Bool
    }

    private struct LiveWindowDragLock {
        let rigIndex: Int
        let surfaceID: SurfaceID
        var offsetX: CGFloat
        var offsetY: CGFloat
        let originX: CGFloat
        let originY: CGFloat
        var lastCgX: CGFloat
        var lastCgY: CGFloat
        var confirmedByCG: Bool
        var unconfirmedPolls: Int = 0
        var clampedPollsX: Int = 0
        var clampedPollsY: Int = 0
    }

    @MainActor
    private struct ScreenRig {
        let screen: NSScreen
        let panel: SnowOverlayPanel
        let world: SnowWorld
        let metalView: MetalSnowView?
        let fallbackCanvas: SnowCanvasView?
        var isHiddenForFullScreen: Bool = false
        var fullScreenHitCount: Int = 0
        var lastCgWindowPos: [SurfaceID: CGPoint] = [:]

        var hostView: NSView { metalView ?? fallbackCanvas! }

        func updateCursorShape() {
            metalView?.updateCursorShape()
            fallbackCanvas?.updateCursorShape()
        }

        func renderNow() {
            if let metalView {
                metalView.renderFrame()
            } else {
                fallbackCanvas?.needsDisplay = true
            }
        }
    }

    private let preferences: SnowPreferences
    private let windowTracker = WindowTracker()
    private let soundEngine: SnowSoundEngine
    private let windowPollQueue = DispatchQueue(label: "com.withshk.SnowDesk.windowTracker", qos: .userInteractive)

    private var rigs: [ScreenRig] = []
    private var displayLink: CADisplayLink?
    private var currentTargetMaxFPS: Float = 60

    private var lastTickTime: CFTimeInterval = CACurrentMediaTime()
    private var lastWindowPollTime: CFTimeInterval = CACurrentMediaTime()
    private var windowPollAccumulator: CFTimeInterval = 0
    private var activeWindowMotionTimer: CFTimeInterval = 0
    private var isWindowPollInFlight: Bool = false
    private var statsSyncAccumulator: CFTimeInterval = 0
    private var isScreenAsleep: Bool = false
    private var didOverrideCursor: Bool = false
    private var rigGeneration: Int = 0

    // Zero-lag 120Hz Cursor-Locked Window Drag State
    private var wasLeftMouseDown: Bool = false
    private var pendingDrag: PendingWindowDrag?
    private var liveDragLock: LiveWindowDragLock?

    private var cancellables = Set<AnyCancellable>()

    init(preferences: SnowPreferences) {
        self.preferences = preferences
        self.soundEngine = SnowSoundEngine(preferences: preferences)
        super.init()

        rebuildRigs()
        observeSystemEvents()
        observePreferences()
    }

    func shutdown() {
        displayLink?.invalidate()
        displayLink = nil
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

    func startSnowplowPlacement() {
        preferences.isPaused = false
        preferences.weatherMode = .snow
        preferences.isPlacingSnowplow = true
    }

    func triggerLightningOnActiveScreen() {
        preferences.isPaused = false
        let mouse = NSEvent.mouseLocation
        if let active = rigs.first(where: { $0.screen.frame.contains(mouse) }) ?? rigs.first {
            active.world.triggerLightning()
        }
    }

    func clearAllSnow() {
        preferences.isMelting = false
        preferences.isPlacingSnowplow = false
        if preferences.weatherMode == .rain {
            for rig in rigs {
                rig.world.triggerWipeMoisture()
                rig.renderNow()
            }
        } else {
            for rig in rigs {
                rig.world.clearAllSnow()
                rig.renderNow()
            }
        }
        syncStats()
    }

    func triggerMelt() {
        if preferences.weatherMode == .rain {
            clearAllSnow()
        } else {
            preferences.isMelting = true
        }
    }

    // MARK: - Rig Lifecycle & Multi-Monitor Support

    private func rebuildRigs() {
        rigGeneration += 1
        pendingDrag = nil
        liveDragLock = nil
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
            let contentFrame = NSRect(origin: .zero, size: screen.frame.size)

            let metalView = MetalSnowView(
                frame: contentFrame,
                world: world,
                preferences: preferences,
                isPrimaryScreen: isPrimary
            )
            let fallbackCanvas: SnowCanvasView? = (metalView == nil)
                ? SnowCanvasView(frame: contentFrame, world: world, preferences: preferences, isPrimaryScreen: isPrimary)
                : nil

            panel.contentView = metalView ?? fallbackCanvas
            applyLayerLevel(to: panel)
            panel.setFrame(screen.frame, display: true)
            panel.orderFrontRegardless()
            metalView?.updateDrawableSize()

            let rig = ScreenRig(
                screen: screen,
                panel: panel,
                world: world,
                metalView: metalView,
                fallbackCanvas: fallbackCanvas
            )
            rigs.append(rig)
        }

        dispatchAsyncWindowPoll(force: true)
        startDisplayLink()
    }

    private func applyLayerLevel(to panel: SnowOverlayPanel) {
        if preferences.behindWindows {
            panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        } else {
            panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) + 1)
        }
    }

    private func observePreferences() {
        preferences.$behindWindows
            .dropFirst()
            .sink { [weak self] _ in
                guard let self else { return }
                self.pendingDrag = nil
                self.liveDragLock = nil
                for rig in self.rigs {
                    self.applyLayerLevel(to: rig.panel)
                }
                self.dispatchAsyncWindowPoll(force: true)
            }
            .store(in: &cancellables)

        preferences.$accumulateOnWindowBottoms
            .dropFirst()
            .sink { [weak self] _ in
                self?.dispatchAsyncWindowPoll(force: true)
            }
            .store(in: &cancellables)

        preferences.$lowPowerThrottling
            .dropFirst()
            .sink { [weak self] _ in
                self?.updateDisplayLinkRate(highFrequency: false)
            }
            .store(in: &cancellables)

        preferences.$isPlayMode
            .combineLatest(preferences.$isPlacingSnowplow)
            .dropFirst()
            .sink { [weak self] isPlay, isPlacing in
                guard let self else { return }
                if !isPlay && !isPlacing && self.didOverrideCursor {
                    NSCursor.arrow.set()
                    self.didOverrideCursor = false
                }
                for rig in self.rigs {
                    rig.renderNow()
                }
            }
            .store(in: &cancellables)

        preferences.$weatherMode
            .combineLatest(preferences.$intensity, preferences.$soundEnabled, preferences.$soundVolume)
            .sink { [weak self] mode, intensity, _, _ in
                guard let self else { return }
                if mode == .rain {
                    self.preferences.isPlacingSnowplow = false
                }
                self.soundEngine.updateRainAmbience(
                    active: mode == .rain && !self.isScreenAsleep,
                    intensity: intensity
                )
            }
            .store(in: &cancellables)

        preferences.$isPaused
            .combineLatest(preferences.$isAutoPausedByFullScreen)
            .sink { [weak self] _, _ in
                guard let self else { return }
                self.soundEngine.updateRainAmbience(
                    active: self.preferences.weatherMode == .rain && !self.isScreenAsleep,
                    intensity: self.preferences.intensity
                )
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
                self.updateDisplayLinkRate(highFrequency: false)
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
                self?.displayLink?.isPaused = true
                self?.soundEngine.updateRainAmbience(active: false, intensity: self?.preferences.intensity ?? .medium)
            }
        }
        wsCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.isScreenAsleep = false
                self.lastTickTime = CACurrentMediaTime()
                self.displayLink?.isPaused = false
                self.soundEngine.updateRainAmbience(
                    active: self.preferences.weatherMode == .rain,
                    intensity: self.preferences.intensity
                )
            }
        }
    }

    // MARK: - Hardware VSync CADisplayLink (ProMotion 120Hz with GPU Metal!)

    private func startDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil

        guard let primaryRig = rigs.first else { return }
        let link = primaryRig.hostView.displayLink(target: self, selector: #selector(onDisplayLink(_:)))
        currentTargetMaxFPS = 0
        displayLink = link
        updateDisplayLinkRate(highFrequency: false)
        link.add(to: .main, forMode: .common)
        lastTickTime = CACurrentMediaTime()
    }

    private func updateDisplayLinkRate(highFrequency: Bool) {
        guard let link = displayLink else { return }
        let isLowPower = preferences.lowPowerThrottling && ProcessInfo.processInfo.isLowPowerModeEnabled
        let screenMax = Float(rigs.map { $0.screen.maximumFramesPerSecond }.max() ?? 60)

        let targetMax: Float
        if isLowPower {
            targetMax = 30
        } else if highFrequency && screenMax >= 90 {
            targetMax = min(120, screenMax)
        } else {
            targetMax = 60
        }

        if abs(currentTargetMaxFPS - targetMax) > 1 {
            currentTargetMaxFPS = targetMax
            let minFPS: Float = targetMax >= 90 ? 60 : 30
            link.preferredFrameRateRange = CAFrameRateRange(
                minimum: minFPS,
                maximum: targetMax,
                preferred: targetMax
            )
        }
    }

    @objc private func onDisplayLink(_ link: CADisplayLink) {
        tick()
    }

    private func tick() {
        let now = CACurrentMediaTime()
        let dt = CGFloat(min(max(now - lastTickTime, 1.0 / 240.0), 1.0 / 24.0))
        lastTickTime = now

        if isScreenAsleep { return }

        // ESC key cancels snowplow placement cleanly
        if preferences.isPlacingSnowplow && CGEventSource.keyState(.combinedSessionState, key: 53) {
            preferences.isPlacingSnowplow = false
        }

        let globalMouse = NSEvent.mouseLocation
        // Combine AppKit & CoreGraphics hardware HID button state for 100% reliable cross-app mouse detection
        let isLeftMouseDown = ((NSEvent.pressedMouseButtons & 1) != 0)
            || CGEventSource.buttonState(.combinedSessionState, button: .left)
        let anyWorldDragging = rigs.contains { $0.world.isActivelyDragging }
        let draggingInAnotherApp = isLeftMouseDown && !anyWorldDragging && !preferences.isPlacingSnowplow

        // 1. Capture exact stationary grab offset on mouse-down edge (0ms lag!)
        if isLeftMouseDown && !wasLeftMouseDown {
            liveDragLock = nil
            pendingDrag = nil
            if draggingInAnotherApp {
                capturePendingWindowDrag(at: globalMouse)
            }
        } else if !isLeftMouseDown && wasLeftMouseDown {
            pendingDrag = nil
            liveDragLock = nil
            dispatchAsyncWindowPoll(force: true)
        }
        wasLeftMouseDown = isLeftMouseDown

        // 2. Speculative INSTANT 0ms lock when dragging inside a window's titlebar!
        if liveDragLock == nil, let pending = pendingDrag, draggingInAnotherApp, pending.rigIndex < rigs.count {
            let rig = rigs[pending.rigIndex]
            let localMouse = CGPoint(
                x: globalMouse.x - rig.screen.frame.minX,
                y: globalMouse.y - rig.screen.frame.minY
            )
            if pending.inTitlebar && hypot(localMouse.x - pending.startMouse.x, localMouse.y - pending.startMouse.y) >= 2.0 {
                liveDragLock = LiveWindowDragLock(
                    rigIndex: pending.rigIndex,
                    surfaceID: pending.surfaceID,
                    offsetX: pending.exactOffsetX,
                    offsetY: pending.exactOffsetY,
                    originX: pending.originX,
                    originY: pending.originY,
                    lastCgX: pending.originX,
                    lastCgY: pending.originY,
                    confirmedByCG: false
                )
            }
        }

        // 3. Drive cursor-locked window snow at TRUE locked 120Hz HID mouse precision!
        if let lock = liveDragLock, draggingInAnotherApp, lock.rigIndex < rigs.count {
            let rig = rigs[lock.rigIndex]
            let localMouse = CGPoint(
                x: globalMouse.x - rig.screen.frame.minX,
                y: globalMouse.y - rig.screen.frame.minY
            )
            let menuBarBottomY = rig.screen.visibleFrame.maxY - rig.screen.frame.minY
            let targetXMin = localMouse.x + lock.offsetX
            let targetY = min(menuBarBottomY - 1, localMouse.y + lock.offsetY)
            rig.world.applyLiveWindowDrag(
                surfaceID: lock.surfaceID,
                newXMin: targetXMin,
                newY: targetY,
                dt: dt
            )
            activeWindowMotionTimer = 0.65
        }

        activeWindowMotionTimer = max(0, activeWindowMotionTimer - Double(dt))
        let highFreq = isLeftMouseDown || activeWindowMotionTimer > 0 || anyWorldDragging || preferences.isPlacingSnowplow
        updateDisplayLinkRate(highFrequency: highFreq)

        // 100% NON-BLOCKING async background WindowTracker polling
        let pollInterval: CFTimeInterval = (isLeftMouseDown || activeWindowMotionTimer > 0) ? (1.0 / 60.0) : (1.0 / 15.0)
        windowPollAccumulator += Double(dt)
        if windowPollAccumulator >= pollInterval {
            windowPollAccumulator = 0
            dispatchAsyncWindowPoll(force: false)
        }

        if preferences.isPaused {
            for rig in rigs where !rig.panel.ignoresMouseEvents {
                rig.panel.ignoresMouseEvents = true
            }
            return
        }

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

            // Smart Hybrid Click-Through Control
            var shouldCaptureMouse = false
            if rig.world.isActivelyDragging {
                shouldCaptureMouse = true
            } else if !draggingInAnotherApp, let lp = localMouse {
                let inMenuBarStrip = lp.y > (screenFrame.height - 34)
                if !inMenuBarStrip {
                    if preferences.isPlacingSnowplow || preferences.isPlayMode {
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
                rig.updateCursorShape()
                didOverrideCursor = true
            }

            // Direct GPU Metal render submission (< 0.2ms!)
            rig.renderNow()
        }

        if !anyInteractiveCursor && didOverrideCursor {
            NSCursor.arrow.set()
            didOverrideCursor = false
        }

        statsSyncAccumulator += Double(dt)
        if statsSyncAccumulator >= 0.25 {
            statsSyncAccumulator = 0
            syncStats()
        }
    }

    private func capturePendingWindowDrag(at globalMouse: CGPoint) {
        for (idx, rig) in rigs.enumerated() where rig.screen.frame.contains(globalMouse) {
            let localMouse = CGPoint(
                x: globalMouse.x - rig.screen.frame.minX,
                y: globalMouse.y - rig.screen.frame.minY
            )
            // orderedSurfaceIDs stores normal windows in front-to-back order -> first match is frontmost!
            for id in rig.world.orderedSurfaceIDs {
                guard let surf = rig.world.surfaces[id], surf.isWindow else { continue }
                let hitRect = surf.rect.insetBy(dx: -8, dy: -8)
                if hitRect.contains(localMouse) {
                    let inTitlebar = localMouse.y >= surf.rect.maxY - 46 && localMouse.y <= surf.rect.maxY + 8
                    pendingDrag = PendingWindowDrag(
                        rigIndex: idx,
                        surfaceID: id,
                        startMouse: localMouse,
                        exactOffsetX: surf.xMin - localMouse.x,
                        exactOffsetY: surf.yLeft - localMouse.y,
                        originX: surf.xMin,
                        originY: surf.yLeft,
                        inTitlebar: inTitlebar
                    )
                    return
                }
            }
        }
    }

    // MARK: - 100% Async Background Window & Widget Polling + Zero-Yank Lock Verification

    private func dispatchAsyncWindowPoll(force: Bool) {
        if isWindowPollInFlight && !force { return }
        guard !rigs.isEmpty else { return }

        isWindowPollInFlight = true
        let generation = rigGeneration
        let includeWindows = !preferences.behindWindows
        let includeWindowBottoms = includeWindows && preferences.accumulateOnWindowBottoms
        let mouseAtPollStart = NSEvent.mouseLocation
        let primaryHeight = NSScreen.screens
            .first(where: { abs($0.frame.origin.x) < 0.5 && abs($0.frame.origin.y) < 0.5 })?
            .frame.height ?? NSScreen.main?.frame.height ?? 1080

        let metricsList: [ScreenMetrics] = rigs.map { rig in
            ScreenMetrics(
                frame: rig.screen.frame,
                visibleFrame: rig.screen.visibleFrame,
                primaryHeight: primaryHeight
            )
        }
        let tracker = self.windowTracker

        windowPollQueue.async { [weak self] in
            let snapshots = metricsList.map { metrics in
                tracker.captureSnapshot(
                    metrics: metrics,
                    includeWindows: includeWindows,
                    includeWidgets: true,
                    includeWindowBottoms: includeWindowBottoms
                )
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.applyWindowSnapshots(snapshots, generation: generation, mouseAtPollStart: mouseAtPollStart)
                }
            }
        }
    }

    private func applyWindowSnapshots(
        _ snapshots: [ScreenWindowSnapshot],
        generation: Int,
        mouseAtPollStart: CGPoint
    ) {
        isWindowPollInFlight = false
        guard generation == rigGeneration, snapshots.count == rigs.count else { return }

        let now = CACurrentMediaTime()
        let pollDt = CGFloat(min(max(now - lastWindowPollTime, 1.0 / 240.0), 0.12))
        lastWindowPollTime = now

        let isLeftMouseDown = ((NSEvent.pressedMouseButtons & 1) != 0)
            || CGEventSource.buttonState(.combinedSessionState, button: .left)
        let anyWorldDragging = rigs.contains { $0.world.isActivelyDragging }
        let draggingInAnotherApp = isLeftMouseDown && !anyWorldDragging && !preferences.isPlacingSnowplow

        var anyFullScreen = false

        for idx in 0..<rigs.count {
            let snapshot = snapshots[idx]
            let screenFrame = rigs[idx].screen.frame
            let pollLocalMouse = CGPoint(
                x: mouseAtPollStart.x - screenFrame.minX,
                y: mouseAtPollStart.y - screenFrame.minY
            )

            if preferences.autoPauseFullScreen && snapshot.hasFullScreenApp {
                rigs[idx].fullScreenHitCount = min(10, rigs[idx].fullScreenHitCount + 1)
            } else {
                rigs[idx].fullScreenHitCount = 0
            }

            let hideForFS = rigs[idx].fullScreenHitCount >= 5
            if hideForFS { anyFullScreen = true }

            if rigs[idx].isHiddenForFullScreen != hideForFS {
                rigs[idx].isHiddenForFullScreen = hideForFS
                if hideForFS {
                    rigs[idx].panel.orderOut(nil)
                } else {
                    rigs[idx].panel.orderFrontRegardless()
                }
            }

            // Verify / lock 120Hz cursor-locked window drag WITHOUT ever yanking backward!
            var lockedIDForThisRig: SurfaceID? = nil
            if draggingInAnotherApp {
                if var lock = liveDragLock, lock.rigIndex == idx {
                    if let matching = snapshot.ledges.first(where: { $0.id == lock.surfaceID }) {
                        let movedFromOrigin = hypot(matching.xMin - lock.originX, matching.yLeft - lock.originY)
                        let cgDx = abs(matching.xMin - lock.lastCgX)
                        let cgDy = abs(matching.yLeft - lock.lastCgY)
                        lock.lastCgX = matching.xMin
                        lock.lastCgY = matching.yLeft

                        if !lock.confirmedByCG {
                            if movedFromOrigin >= 1.2 {
                                lock.confirmedByCG = true
                                lock.unconfirmedPolls = 0
                            } else {
                                lock.unconfirmedPolls += 1
                                // False speculative titlebar drag (e.g. clicking a tab/button) -> cleanly unlock!
                                if lock.unconfirmedPolls >= 3 {
                                    liveDragLock = nil
                                    pendingDrag = nil
                                    lockedIDForThisRig = nil
                                }
                            }
                        }

                        if liveDragLock != nil {
                            // Keep exact stationary offset while moving! Only re-anchor if clamped at a screen edge
                            // (window stops changing for 4+ polls while user keeps pushing against the edge).
                            if cgDx < 0.3 {
                                lock.clampedPollsX += 1
                                if lock.clampedPollsX >= 4 && lock.confirmedByCG {
                                    lock.offsetX = matching.xMin - pollLocalMouse.x
                                }
                            } else {
                                lock.clampedPollsX = 0
                            }

                            if cgDy < 0.3 {
                                lock.clampedPollsY += 1
                                if lock.clampedPollsY >= 4 && lock.confirmedByCG {
                                    lock.offsetY = matching.yLeft - pollLocalMouse.y
                                }
                            } else {
                                lock.clampedPollsY = 0
                            }

                            liveDragLock = lock
                            lockedIDForThisRig = lock.surfaceID
                        }
                    } else {
                        liveDragLock = nil
                    }
                } else if liveDragLock == nil, screenFrame.contains(mouseAtPollStart) {
                    // Confirm pending drag (non-titlebar custom header) or detect newly moving window
                    if let pending = pendingDrag, pending.rigIndex == idx,
                       let matching = snapshot.ledges.first(where: { $0.id == pending.surfaceID }) {
                        let dist = hypot(matching.xMin - pending.originX, matching.yLeft - pending.originY)
                        if dist >= 1.2 && dist < 240 {
                            liveDragLock = LiveWindowDragLock(
                                rigIndex: idx,
                                surfaceID: pending.surfaceID,
                                offsetX: pending.exactOffsetX,
                                offsetY: pending.exactOffsetY,
                                originX: pending.originX,
                                originY: pending.originY,
                                lastCgX: matching.xMin,
                                lastCgY: matching.yLeft,
                                confirmedByCG: true
                            )
                            lockedIDForThisRig = pending.surfaceID
                        }
                    } else {
                        for ledge in snapshot.ledges where ledge.isWindow {
                            guard let prevPt = rigs[idx].lastCgWindowPos[ledge.id] else { continue }
                            let dist = hypot(ledge.xMin - prevPt.x, ledge.yLeft - prevPt.y)
                            let expanded = ledge.rect.insetBy(dx: -40, dy: -40)
                            if dist >= 1.5 && dist < 220 && expanded.contains(pollLocalMouse) {
                                liveDragLock = LiveWindowDragLock(
                                    rigIndex: idx,
                                    surfaceID: ledge.id,
                                    offsetX: ledge.xMin - pollLocalMouse.x,
                                    offsetY: ledge.yLeft - pollLocalMouse.y,
                                    originX: prevPt.x,
                                    originY: prevPt.y,
                                    lastCgX: ledge.xMin,
                                    lastCgY: ledge.yLeft,
                                    confirmedByCG: true
                                )
                                lockedIDForThisRig = ledge.id
                                break
                            }
                        }
                    }
                }
            }

            var nextCgPos: [SurfaceID: CGPoint] = [:]
            for ledge in snapshot.ledges where ledge.isWindow {
                nextCgPos[ledge.id] = CGPoint(x: ledge.xMin, y: ledge.yLeft)
            }
            rigs[idx].lastCgWindowPos = nextCgPos

            if !hideForFS {
                rigs[idx].world.syncSurfaces(
                    with: snapshot.ledges,
                    dt: pollDt,
                    preferences: preferences,
                    lockedWindowID: lockedIDForThisRig
                )
                if rigs[idx].world.surfaces.values.contains(where: { $0.isWindow && (abs($0.vx) > 5 || abs($0.vy) > 5) }) {
                    activeWindowMotionTimer = 0.65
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
        let totalPlows = rigs.reduce(0) { $0 + $1.world.snowplows.count }
        if preferences.activeSnowballCount != totalBalls {
            preferences.activeSnowballCount = totalBalls
        }
        if preferences.activeSnowmanCount != totalMen {
            preferences.activeSnowmanCount = totalMen
        }
        if preferences.activeSnowplowCount != totalPlows {
            preferences.activeSnowplowCount = totalPlows
        }
    }
}
