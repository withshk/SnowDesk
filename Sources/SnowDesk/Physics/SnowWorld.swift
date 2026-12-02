import CoreGraphics
import Foundation

enum InteractiveTarget: Equatable {
    case snowball(UUID)
    case snowman(UUID)
    case snowplow(UUID)
}

struct SnapPreview {
    let center: CGPoint
    let radius: CGFloat
    let isUpgradeToThreeTier: Bool
}

@MainActor
protocol SnowWorldAudioDelegate: AnyObject {
    func playSnowCrunch(intensity: Float)
    func playSnowWhoosh(speed: Float)
    func playSnowPoof(intensity: Float)
    func playSnowmanChime()
    func playPop()
    func playWaterSplash(intensity: Float)
    func playThunder()
}

/// Complete per-screen interactive winter snow physics simulation.
@MainActor
final class SnowWorld {
    var bounds: CGSize
    weak var audioDelegate: SnowWorldAudioDelegate?

    var surfaces: [SurfaceID: SnowSurface] = [:]
    /// Ordered surface IDs for deterministic rendering (bottom -> dock -> windows)
    var orderedSurfaceIDs: [SurfaceID] = []

    var snowflakes: [Snowflake] = []
    var raindrops: [Raindrop] = []
    var rainSplashes: [RainSplashDrop] = []
    var rainRipples: [RainRipple] = []
    var glassDroplets: [GlassDroplet] = []
    var glassGlints: [GlassGlint] = []
    var activeLightning: LightningBolt?
    var wipeSweep: WipeSweepState?

    var burstParticles: [BurstParticle] = []
    var sparkles: [SparkleParticle] = []
    var fallingAccessories: [FallingAccessory] = []

    var snowballs: [Snowball] = []
    var snowmen: [Snowman] = []
    var snowplows: [Snowplow] = []

    // Interactive pointer state
    var hoveredTarget: InteractiveTarget?
    var grabbedTarget: InteractiveTarget?
    var snapPreview: SnapPreview?
    var plowPlacementCursor: CGPoint?
    var isOptionScoopDragging: Bool = false

    private var lastCursorPoint: CGPoint?
    private var cursorVelocity: CGVector = .zero
    private var dragVelocity: CGVector = .zero
    private var dragOffset: CGVector = .zero
    private var lastDragPoint: CGPoint?
    private var cursorSweepMass: CGFloat = 0
    private var cursorSweepDirection: CGFloat = 0
    private var lastSnowballSpawnTime: TimeInterval = 0

    // Simulation timers
    private var simTime: TimeInterval = 0
    private var spawnAccumulator: Double = 0
    private var rainSpawnAccumulator: Double = 0
    private var glassDropletSpawnAccum: Double = 0
    private var crunchSoundCooldown: TimeInterval = 0
    private var splashSoundCooldown: TimeInterval = 0
    private var lightningTimer: Double = 7.0
    private(set) var currentWind: CGFloat = 0

    private let gravity: CGFloat = -780.0
    private let maxSnowballs = 24
    private let maxSnowmen = 10
    private let maxSnowplows = 4
    private var currentMaxBurstParticles: Int = 320
    private var currentMaxEmitPerEvent: Int = 12
    private let maxRainSplashes = 280
    private let maxRainRipples = 100
    private let maxGlassDroplets = 92
    private let maxGlassGlints = 44

    var isActivelyDragging: Bool {
        grabbedTarget != nil || isOptionScoopDragging
    }

    init(bounds: CGSize) {
        self.bounds = bounds
        seedInitialAtmosphere()
    }

    func resize(to newSize: CGSize) {
        self.bounds = newSize
    }

    /// Seed initial mid-air snowflakes so the desktop comes alive immediately upon launch.
    private func seedInitialAtmosphere() {
        snowflakes.removeAll()
        let count = Int(max(45, (bounds.width / 1000.0) * 140))
        for _ in 0..<count {
            var flake = Snowflake.spawn(screenWidth: bounds.width, spawnY: bounds.height, wind: 0.12)
            flake.y = CGFloat.random(in: 0...bounds.height)
            snowflakes.append(flake)
        }
    }

    /// Gives the bottom/Dock a fresh welcoming light dusting right on startup so you can push & roll right away!
    func seedWelcomeDusting() {
        for (id, surface) in surfaces where !surface.isWindow && !surface.isWindowBottom && !surface.isWidget && !surface.isStageManager {
            let count = surface.binCount
            guard count > 6 else { continue }
            for i in 0..<count where surface.visibleMask[i] {
                let wave = sin(CGFloat(i) * 0.14) * 3.5 + cos(CGFloat(i) * 0.06) * 2.5
                let baseDepth: CGFloat = (id == .dock) ? 9.5 : 13.5
                let edgeDist = min(i, count - 1 - i)
                let edgeScale: CGFloat = (id == .dock) ? min(1.0, CGFloat(edgeDist + 1) / 5.0) : 1.0
                surface.setImmediateHeight(at: i, value: max(surface.heights[i], (baseDepth + wave) * edgeScale))
            }
        }
    }

    // MARK: - Window & Ledge Sync

    /// Applies 120Hz cursor-locked live drag coordinates directly to a moving window surface (and its optional bottom sill) with zero IPC lag!
    func applyLiveWindowDrag(surfaceID: SurfaceID, newXMin: CGFloat, newY: CGFloat, dt: CGFloat) {
        guard let surface = surfaces[surfaceID], surface.isWindow else { return }
        let prevX = surface.xMin
        let prevY = surface.yLeft
        let shed = surface.applyLiveDragPosition(newXMin: newXMin, newY: newY, dt: dt, maxEmit: currentMaxEmitPerEvent)

        let dx = surface.xMin - prevX
        let dy = surface.yLeft - prevY
        if abs(dx) > 0.001 || abs(dy) > 0.001 {
            applyWindowMotionToEntities(surface: surface, dx: dx, dy: dy, dt: dt)
        }
        for p in shed {
            spawnBurst(x: p.x, y: p.y, vx: p.vx, vy: p.vy, radius: p.size, life: CGFloat.random(in: 2.2...3.4), canDeposit: true)
        }

        // Move paired window-bottom snow sill in exact 120Hz lockstep!
        if case .window(let wid) = surfaceID, let bottomSurface = surfaces[.windowBottom(wid)] {
            let botShed = bottomSurface.applyLiveDragPosition(
                newXMin: bottomSurface.xMin + dx,
                newY: bottomSurface.yLeft + dy,
                dt: dt,
                maxEmit: currentMaxEmitPerEvent
            )
            if abs(dx) > 0.001 || abs(dy) > 0.001 {
                applyWindowMotionToEntities(surface: bottomSurface, dx: dx, dy: dy, dt: dt)
            }
            for p in botShed {
                spawnBurst(x: p.x, y: p.y, vx: p.vx, vy: p.vy, radius: p.size, life: CGFloat.random(in: 2.2...3.4), canDeposit: true)
            }
        }
    }

    func syncSurfaces(
        with ledges: [TrackedLedge],
        dt: CGFloat,
        preferences: SnowPreferences,
        lockedWindowID: SurfaceID? = nil
    ) {
        let isFirstSync = surfaces.isEmpty
        currentMaxBurstParticles = preferences.windowDropLimit.maxBurstParticles
        currentMaxEmitPerEvent = preferences.windowDropLimit.maxEmitPerEvent
        var activeIDs = Set<SurfaceID>()
        var nextOrder: [SurfaceID] = []

        for ledge in ledges {
            activeIDs.insert(ledge.id)
            nextOrder.append(ledge.id)
            let maxDepth: CGFloat
            if ledge.isStageManager {
                maxDepth = min(16.0, preferences.maxSnowDepth.maxWindowDepth * 0.68)
            } else if ledge.isWidget {
                maxDepth = min(13.0, preferences.maxSnowDepth.maxWindowDepth * 0.58)
            } else if ledge.isWindowBottom {
                maxDepth = min(22.0, preferences.maxSnowDepth.maxWindowDepth * 0.68)
            } else if ledge.isWindow {
                maxDepth = preferences.maxSnowDepth.maxWindowDepth
            } else {
                maxDepth = preferences.maxSnowDepth.maxBottomDepth
            }

            if let existing = surfaces[ledge.id] {
                var isLocked = (lockedWindowID == ledge.id)
                if !isLocked, case .windowBottom(let wid) = ledge.id, lockedWindowID == .window(wid) {
                    isLocked = true
                }
                let prevX = existing.xMin
                let prevY = existing.y
                let prevWidth = existing.xMax - existing.xMin
                let shed = existing.sync(
                    with: ledge,
                    dt: dt,
                    maxDepth: maxDepth,
                    skipPositionUpdate: isLocked,
                    maxEmit: currentMaxEmitPerEvent
                )

                if !isLocked {
                    let dx = existing.xMin - prevX
                    let dy = existing.y - prevY
                    let newWidth = existing.xMax - existing.xMin
                    let isTeleport = hypot(dx, dy) > 260 || abs(newWidth - prevWidth) > 220
                    if (ledge.isWindow || ledge.isWindowBottom) && (abs(dx) > 0.01 || abs(dy) > 0.01) {
                        if isTeleport {
                            detachEntities(from: existing.id)
                        } else {
                            applyWindowMotionToEntities(surface: existing, dx: dx, dy: dy, dt: dt)
                        }
                    }

                    for p in shed {
                        spawnBurst(x: p.x, y: p.y, vx: p.vx, vy: p.vy, radius: p.size, life: CGFloat.random(in: 2.2...3.4), canDeposit: true)
                    }
                }
            } else {
                surfaces[ledge.id] = SnowSurface(ledge: ledge)
            }
        }

        // Handle closed or switched-away windows: let their snow & glass droplets gently fall instead of vanishing abruptly!
        let closedCap = preferences.windowDropLimit.closedWindowMaxParticles
        for (id, removedSurface) in surfaces where !activeIDs.contains(id) {
            if (removedSurface.isWindow || removedSurface.isWindowBottom || removedSurface.isWidget || removedSurface.isStageManager) && removedSurface.hasVisibleSnow {
                let step = max(1, removedSurface.binCount / max(1, closedCap))
                for i in stride(from: 0, to: removedSurface.binCount, by: step) {
                    let h = removedSurface.heights[i]
                    if h > 1.2 {
                        let wx = removedSurface.worldX(forBin: i)
                        spawnBurst(
                            x: wx,
                            y: removedSurface.ledgeY(atWorldX: wx) + h * 0.55,
                            vx: CGFloat.random(in: -22...22),
                            vy: CGFloat.random(in: -18...16),
                            radius: min(5.6, max(2.2, h * 0.34)),
                            life: CGFloat.random(in: 2.2...3.5),
                            canDeposit: true
                        )
                    }
                }
            }
            releaseGlassDroplets(for: id, rect: removedSurface.rect)
            detachEntities(from: id)
            surfaces.removeValue(forKey: id)
        }

        orderedSurfaceIDs = nextOrder
        if isFirstSync {
            seedWelcomeDusting()
        }
    }

    private func detachEntities(from id: SurfaceID) {
        for ball in snowballs where ball.attachedSurfaceID == id {
            ball.attachedSurfaceID = nil
            ball.isGrounded = false
        }
        for man in snowmen where man.attachedSurfaceID == id {
            man.attachedSurfaceID = nil
            man.isGrounded = false
        }
        for plow in snowplows where plow.attachedSurfaceID == id {
            plow.attachedSurfaceID = nil
            plow.isGrounded = false
        }
    }

    private func applyWindowMotionToEntities(surface: SnowSurface, dx: CGFloat, dy: CGFloat, dt: CGFloat) {
        let accelMag = hypot(surface.ax, surface.ay)
        let speedMag = hypot(surface.vx, surface.vy)

        for ball in snowballs where ball.attachedSurfaceID == surface.id && !ball.isGrabbed {
            // Natural inertial lag: dragging window right rolls the snowball toward the left edge!
            ball.x += dx * 0.62
            ball.y += dy
            if abs(surface.vx) > 40 {
                ball.vx -= surface.vx * 0.26 * min(1.0, dt * 12.0)
            }
            if abs(surface.ax) > 1200 {
                ball.vx -= surface.ax * dt * 0.30
            }
            // Rapid downward drop detaches the ball so it falls naturally behind the window
            if surface.vy < -220 {
                ball.attachedSurfaceID = nil
                ball.isGrounded = false
                ball.vy = max(ball.vy, surface.vy * 0.18)
            }
            // Check if ball rolled/slid off either edge of the window!
            if ball.x < surface.xMin - 2 || ball.x > surface.xMax + 2 {
                ball.attachedSurfaceID = nil
                ball.isGrounded = false
                ball.vx += (ball.x < surface.xMin ? -35 : 35)
            }
        }

        var toppledIndices: [Int] = []
        for (idx, man) in snowmen.enumerated() where man.attachedSurfaceID == surface.id && !man.isGrabbed {
            // Snowman rides mostly with the window, but lags slightly and leans toward the trailing edge!
            let slipFactor: CGFloat = abs(surface.vx) > 90 ? 0.78 : 0.94
            man.x += dx * slipFactor
            man.y += dy
            if abs(surface.vx) > 55 {
                man.wobbleVel -= surface.vx * dt * 0.025
            }
            if abs(surface.ax) > 850 {
                man.wobbleVel -= surface.ax * dt * 0.0040
            }
            if accelMag > 4500 || speedMag > 1050 {
                man.stability -= dt * (accelMag / 4800.0 + speedMag / 1500.0)
            }
            if surface.vy < -280 {
                man.attachedSurfaceID = nil
                man.isGrounded = false
            }
            if man.x < surface.xMin - 4 || man.x > surface.xMax + 4 {
                man.attachedSurfaceID = nil
                man.isGrounded = false
                man.wobbleVel += (man.x < surface.xMin ? -3.5 : 3.5)
            }
            if man.stability <= 0 || abs(man.wobbleAngle) > 0.68 {
                toppledIndices.append(idx)
            }
        }

        for idx in toppledIndices.reversed() {
            let man = snowmen.remove(at: idx)
            shatterSnowman(man, impactVX: -surface.vx * 0.35, impactVY: 140)
        }

        for plow in snowplows where plow.attachedSurfaceID == surface.id && !plow.isGrabbed {
            plow.x += dx
            plow.y += dy
            if surface.vy < -280 || plow.x < surface.xMin - 8 || plow.x > surface.xMax + 8 {
                plow.attachedSurfaceID = nil
                plow.isGrounded = false
            }
        }
    }

    // MARK: - Main Simulation Step

    func step(
        dt rawDt: CGFloat,
        preferences: SnowPreferences,
        cursorLocalPoint: CGPoint?,
        optionPressed: Bool
    ) {
        let dt = min(max(rawDt, 1.0 / 240.0), 1.0 / 28.0)
        simTime += Double(dt)
        currentMaxBurstParticles = preferences.windowDropLimit.maxBurstParticles
        currentMaxEmitPerEvent = preferences.windowDropLimit.maxEmitPerEvent
        if currentMaxBurstParticles < Int.max && burstParticles.count > currentMaxBurstParticles {
            burstParticles.removeFirst(burstParticles.count - currentMaxBurstParticles)
        }
        crunchSoundCooldown = max(0, crunchSoundCooldown - Double(dt))
        splashSoundCooldown = max(0, splashSoundCooldown - Double(dt))

        // Natural gust modulation around configured wind strength
        let baseWind = CGFloat(preferences.windStrength)
        let gust = sin(CGFloat(simTime) * 0.47) * 0.14 + sin(CGFloat(simTime) * 1.31) * 0.06
        currentWind = baseWind + gust

        // Update passive cursor tracking & snow/puddle sweeping
        updateCursorState(
            cursorLocalPoint: cursorLocalPoint,
            dt: dt,
            preferences: preferences,
            optionPressed: optionPressed
        )

        let isRain = (preferences.weatherMode == .rain)

        // Snow spawning & update
        if !isRain && !preferences.isMelting {
            spawnSnowflakes(dt: dt, preferences: preferences)
        }
        updateSnowflakes(dt: dt, preferences: preferences)

        // Rain spawning, window glass droplets, surface splashes, and lightning
        if isRain {
            spawnRaindrops(dt: dt, preferences: preferences)
            spawnGlassDroplets(dt: dt, preferences: preferences)
            if preferences.lightningEnabled {
                updateLightningScheduler(dt: dt, preferences: preferences)
            } else {
                activeLightning = nil
            }
        } else {
            // Gently dry wet glass reflections when back in snow mode
            for surface in surfaces.values where surface.wetness > 0 {
                surface.wetness = max(0, surface.wetness - dt * 0.14)
            }
        }
        updateRaindrops(dt: dt, preferences: preferences)
        updateGlassDroplets(dt: dt, isRain: isRain)
        updateRainSplashesAndRipples(dt: dt)
        updateGlassGlints(dt: dt)
        updateActiveLightning(dt: dt)
        updateWipeSweep(dt: dt)

        // Relax snowdrift heightfields, slide along tilted Stage Manager cards & spill off window-bottom ends
        for surface in surfaces.values {
            surface.relax(dt: dt)
            let slopeDrips = surface.stepSlopeSlide(dt: dt)
            for drip in slopeDrips {
                spawnBurst(
                    x: drip.x,
                    y: drip.y,
                    vx: drip.vx,
                    vy: drip.vy,
                    radius: drip.size,
                    life: CGFloat.random(in: 2.0...3.2),
                    canDeposit: true
                )
            }
            if surface.isWindowBottom {
                let edgeDrips = surface.stepBottomEdgeOverflow(dt: dt, wind: currentWind)
                for drip in edgeDrips {
                    spawnBurst(
                        x: drip.x,
                        y: drip.y,
                        vx: drip.vx,
                        vy: drip.vy,
                        radius: drip.size,
                        life: CGFloat.random(in: 2.0...3.2),
                        canDeposit: true
                    )
                }
            }

            if preferences.isMelting {
                surface.melt(rate: 22.0, dt: dt)
            } else if isRain && surface.hasVisibleSnow {
                // Falling rain naturally washes away leftover snow!
                surface.melt(rate: 12.0, dt: dt)
            }
            // Gentle ambient rain humidity ramps wet-glass reflection sheen naturally across visible windows & widgets
            if isRain && wipeSweep == nil && (surface.isWindow || surface.isWidget || surface.isStageManager) {
                let humidityRate: CGFloat = (preferences.intensity == .light ? 0.045 : 0.085)
                if surface.wetness < 0.92 {
                    surface.wetness = min(0.92, surface.wetness + dt * humidityRate)
                }
            }
            // Wet moving windows or tilted Stage Manager cards shed delicate water droplets
            if isRain && surface.wetness > 0.20 {
                if surface.isWindow && abs(surface.vx) > 95 && CGFloat.random(in: 0...1) < min(0.65, abs(surface.vx) / 480.0) {
                    let trailingX = surface.vx > 0 ? surface.xMin : surface.xMax
                    spawnRainSplash(
                        x: trailingX,
                        y: surface.ledgeY(atWorldX: trailingX) + 1,
                        vx: surface.vx * 0.12 + CGFloat.random(in: -35...35),
                        vy: CGFloat.random(in: 10...65),
                        radius: CGFloat.random(in: 1.4...2.5)
                    )
                } else if abs(surface.slope) > 0.03 && CGFloat.random(in: 0...1) < dt * 7.5 * surface.wetness {
                    let downDir: CGFloat = surface.slope < 0 ? 1 : -1
                    let cx = surface.slope < 0 ? surface.xMax : surface.xMin
                    let cy = surface.slope < 0 ? surface.yRight : surface.yLeft
                    spawnRainSplash(
                        x: cx + downDir * 2,
                        y: cy,
                        vx: downDir * CGFloat.random(in: 18...46),
                        vy: CGFloat.random(in: -20...10),
                        radius: CGFloat.random(in: 1.4...2.4)
                    )
                }
            }
        }

        if preferences.isMelting || isRain {
            let meltScale: CGFloat = preferences.isMelting ? 1.0 : 0.45
            if !snowballs.isEmpty || !snowmen.isEmpty {
                shrinkEntitiesForMelt(dt: dt * meltScale)
            }
            if preferences.isMelting {
                let anySnowLeft = surfaces.values.contains { $0.hasVisibleSnow }
                    || !snowballs.isEmpty
                    || !snowmen.isEmpty
                if !anySnowLeft {
                    preferences.isMelting = false
                }
            }
        }

        // Update snowplow placement preview cursor if active
        plowPlacementCursor = preferences.isPlacingSnowplow ? cursorLocalPoint : nil

        // Step snowballs, snowmen, snowplows, collisions, burst particles, sparkles, accessories
        updateSnowballs(dt: dt, preferences: preferences)
        updateSnowmen(dt: dt)
        updateSnowplows(dt: dt)
        resolveSnowballInteractions()
        updateBurstParticles(dt: dt, preferences: preferences)
        updateSparkles(dt: dt)
        updateFallingAccessories(dt: dt)
    }

    // MARK: - Snowflakes

    private func spawnSnowflakes(dt: CGFloat, preferences: SnowPreferences) {
        let widthFactor = Double(max(bounds.width, 600)) / 1000.0
        let maxCount = Int(Double(preferences.intensity.maxFlakesPer1000Pt) * widthFactor)
        guard snowflakes.count < maxCount else { return }

        spawnAccumulator += preferences.intensity.flakesPerSecondPer1000Pt * widthFactor * Double(dt)
        let toSpawn = min(14, Int(spawnAccumulator))
        spawnAccumulator -= Double(toSpawn)

        for _ in 0..<toSpawn {
            if snowflakes.count >= maxCount { break }
            let flake = Snowflake.spawn(
                screenWidth: bounds.width,
                spawnY: bounds.height + CGFloat.random(in: 2...24),
                wind: currentWind
            )
            snowflakes.append(flake)
        }
    }

    private func updateSnowflakes(dt: CGFloat, preferences: SnowPreferences) {
        let windAccel = currentWind * 140.0
        let accumScale = preferences.intensity.accumulationMultiplier
        let cursorPt = lastCursorPoint
        let cursorSpd = hypot(cursorVelocity.dx, cursorVelocity.dy)

        var idx = 0
        while idx < snowflakes.count {
            var f = snowflakes[idx]
            f.swayPhase += f.swaySpeed * dt

            // Gentle horizontal wind + flutter sway
            let targetVx = windAccel * (0.4 + f.depth * 0.9) + sin(f.swayPhase) * f.swayAmp
            f.vx += (targetVx - f.vx) * min(1.0, dt * 3.2)

            // Subtle cursor wake vortex deflects nearby airborne snowflakes!
            if let cp = cursorPt, cursorSpd > 90 {
                let dx = f.x - cp.x
                let dy = f.y - cp.y
                let distSq = dx * dx + dy * dy
                let wakeR: CGFloat = 58
                if distSq < wakeR * wakeR && distSq > 1 {
                    let factor = (1.0 - sqrt(distSq) / wakeR) * min(1.0, cursorSpd / 600.0) * dt * 16.0
                    f.vx += cursorVelocity.dx * factor * 0.45 + (dx / sqrt(distSq)) * 90 * factor
                    f.vy += cursorVelocity.dy * factor * 0.35
                }
            }

            // Restore gentle terminal fall velocity
            let terminalVy = -(26.0 + f.depth * 58.0)
            f.vy += (terminalVy - f.vy) * min(1.0, dt * 2.5)

            let prevY = f.y
            f.x += f.vx * dt
            f.y += f.vy * dt

            // Check landing on any surface (only mid & near flakes accumulate strongly; far flakes settle on bottom)
            var landed = false
            if f.vy < 0 && !preferences.isMelting {
                for id in orderedSurfaceIDs.reversed() {
                    guard let surface = surfaces[id] else { continue }
                    if (surface.isWindow || surface.isWidget) && f.depth < 0.30 { continue }
                    if surface.isWindowBottom && f.depth < 0.14 { continue }
                    if surface.isStageManager && f.depth < 0.24 { continue }
                    guard f.x >= surface.xMin && f.x <= surface.xMax else { continue }
                    let topY = surface.surfaceTopY(atWorldX: f.x)
                    if prevY >= topY - 3 && f.y <= topY {
                        // On stacked Stage Manager thumbnails & desktop widgets, allow flakes to naturally drift
                        // past upper cards so lower stacked widgets & thumbnails also accumulate snow!
                        if surface.isStageManager && CGFloat.random(in: 0...1) > 0.38 {
                            continue
                        }
                        if surface.isWidget && CGFloat.random(in: 0...1) > 0.50 {
                            continue
                        }
                        // When window-bottom snow is enabled, let a gentle share of flakes drift past top edges down to bottom sills
                        if surface.isWindow && preferences.accumulateOnWindowBottoms && CGFloat.random(in: 0...1) > 0.78 {
                            continue
                        }
                        let maxDepth: CGFloat
                        if surface.isStageManager {
                            maxDepth = min(16.0, preferences.maxSnowDepth.maxWindowDepth * 0.68)
                        } else if surface.isWidget {
                            maxDepth = min(13.0, preferences.maxSnowDepth.maxWindowDepth * 0.58)
                        } else if surface.isWindowBottom {
                            maxDepth = min(22.0, preferences.maxSnowDepth.maxWindowDepth * 0.68)
                        } else if surface.isWindow {
                            maxDepth = preferences.maxSnowDepth.maxWindowDepth
                        } else {
                            maxDepth = preferences.maxSnowDepth.maxBottomDepth
                        }
                        let mult: CGFloat = (surface.isStageManager || surface.isWidget) ? 1.35 : (surface.isWindowBottom ? 1.18 : 1.0)
                        let amount = (0.34 + f.radius * 0.14) * accumScale * mult
                        if surface.deposit(atWorldX: f.x, amount: amount, maxDepth: maxDepth) {
                            landed = true
                            break
                        }
                    }
                }
            }

            if landed || f.y < -12 || f.x < -360 || f.x > bounds.width + 360 {
                snowflakes.swapAt(idx, snowflakes.count - 1)
                snowflakes.removeLast()
            } else {
                snowflakes[idx] = f
                idx += 1
            }
        }
    }

    // MARK: - Passive Cursor Sweeping & Pushing

    private func updateCursorState(
        cursorLocalPoint: CGPoint?,
        dt: CGFloat,
        preferences: SnowPreferences,
        optionPressed: Bool
    ) {
        guard let pt = cursorLocalPoint else {
            lastCursorPoint = nil
            cursorVelocity = .zero
            hoveredTarget = nil
            cursorSweepMass = max(0, cursorSweepMass - dt * 18.0)
            return
        }

        if let prev = lastCursorPoint {
            let instVx = (pt.x - prev.x) / max(dt, 1.0 / 120.0)
            let instVy = (pt.y - prev.y) / max(dt, 1.0 / 120.0)
            cursorVelocity = CGVector(
                dx: cursorVelocity.dx * 0.55 + instVx * 0.45,
                dy: cursorVelocity.dy * 0.55 + instVy * 0.45
            )
        } else {
            cursorVelocity = .zero
        }
        lastCursorPoint = pt

        // Hit-test interactive hover target when not already dragging
        if grabbedTarget == nil {
            hoveredTarget = interactiveTarget(at: pt)
            // When passive cursor-pushing is OFF, gently steady a rolling snowball on hover so grabbing is effortless!
            if !preferences.cursorPushSnowballs,
               case .snowball(let hoveredID) = hoveredTarget,
               let ball = snowballs.first(where: { $0.id == hoveredID }),
               !ball.isGrabbed {
                let hoverBrake = pow(0.06, dt)
                ball.vx *= hoverBrake
                if abs(ball.vx) < 8 { ball.vx = 0 }
            }
        }

        // Decay sweep accumulator slowly over time
        cursorSweepMass = max(0, cursorSweepMass - dt * 11.0)

        // When dragging a grabbed snowball/snowman, skip passive pushing
        if grabbedTarget != nil { return }

        let speed = hypot(cursorVelocity.dx, cursorVelocity.dy)
        guard speed > 36 else { return }

        // 1. Passive snowball pushing (user-configurable via `cursorPushSnowballs` toggle!)
        var pushedExistingSnowball = false
        if !isOptionScoopDragging {
            if preferences.cursorPushSnowballs {
                for ball in snowballs where !ball.isGrabbed {
                    let dx = ball.x - pt.x
                    let dy = ball.y - pt.y
                    let dist = hypot(dx, dy)
                    let touchR = ball.radius + 20
                    if dist < touchR && dist > 0.1 {
                        let pushStrength = min(1.0, (touchR - dist) / touchR)
                        ball.vx += cursorVelocity.dx * pushStrength * 0.42
                        if cursorVelocity.dy > 55 {
                            ball.vy += min(160, cursorVelocity.dy * pushStrength * 0.16)
                        }
                        ball.vx = max(-520, min(520, ball.vx))
                        pushedExistingSnowball = true
                    }
                }
            } else if case .snowball = hoveredTarget {
                // Cursor is aiming over a snowball to grab it — keep it steady and do not carve snow behind it
                pushedExistingSnowball = true
            }

            for man in snowmen where !man.isGrabbed {
                if man.contains(point: pt, extraMargin: 4) {
                    man.wobbleVel += max(-4.0, min(4.0, cursorVelocity.dx * 0.006)) * dt * 28.0
                }
            }
        }

        // 2. Sweep & push accumulated snowdrifts — OR wipe glass droplets & splash/part pooled rainwater puddles!
        if preferences.weatherMode == .rain || !glassDroplets.isEmpty {
            // 2a. Wipe water beads directly off wet windows & widgets with the cursor!
            if speed > 45 && !glassDroplets.isEmpty {
                let wipeRadius: CGFloat = 38.0
                var wipedCount = 0
                var dIdx = 0
                while dIdx < glassDroplets.count {
                    let d = glassDroplets[dIdx]
                    guard let surf = surfaces[d.surfaceID] else {
                        glassDroplets.swapAt(dIdx, glassDroplets.count - 1)
                        glassDroplets.removeLast()
                        continue
                    }
                    let wx = surf.rect.minX + d.localX
                    let wy = surf.rect.minY + d.localY
                    let dx = wx - pt.x
                    let dy = wy - pt.y
                    if dx * dx + dy * dy <= (wipeRadius + d.radius) * (wipeRadius + d.radius) {
                        wipedCount += 1
                        spawnRainSplash(
                            x: wx,
                            y: wy,
                            vx: cursorVelocity.dx * CGFloat.random(in: 0.16...0.38) + CGFloat.random(in: -32...32),
                            vy: cursorVelocity.dy * CGFloat.random(in: 0.12...0.30) + CGFloat.random(in: 15...75),
                            radius: max(1.1, d.radius * 0.48)
                        )
                        if wipedCount <= 3 {
                            spawnGlassGlint(x: wx, y: wy, radius: d.radius * 2.8)
                        }
                        glassDroplets.swapAt(dIdx, glassDroplets.count - 1)
                        glassDroplets.removeLast()
                    } else {
                        dIdx += 1
                    }
                }
                if wipedCount > 0 && splashSoundCooldown <= 0 {
                    audioDelegate?.playWaterSplash(intensity: Float(min(0.65, Double(wipedCount) * 0.16 + Double(speed) / 1400.0)))
                    splashSoundCooldown = 0.18
                }
            }

            // 2b. Splash wet edges when cursor swishes quickly across damp ledges
            if preferences.weatherMode == .rain {
                for surface in surfaces.values where surface.wetness > 0.14 {
                    guard pt.x >= surface.xMin && pt.x <= surface.xMax else { continue }
                    let ly = surface.ledgeY(atWorldX: pt.x)
                    if abs(pt.y - ly) <= 20 && speed > 80 {
                        let count = min(5, max(1, Int(speed / 180.0)))
                        for _ in 0..<count {
                            spawnRainSplash(
                                x: pt.x + CGFloat.random(in: -8...8),
                                y: ly + 2,
                                vx: cursorVelocity.dx * CGFloat.random(in: 0.18...0.45) + CGFloat.random(in: -45...45),
                                vy: CGFloat.random(in: 65...175) + min(120, speed * 0.18),
                                radius: CGFloat.random(in: 1.3...2.7)
                            )
                        }
                        spawnRainRipple(x: pt.x, y: ly + 1, maxRadius: CGFloat.random(in: 12...26))
                        if splashSoundCooldown <= 0 {
                            audioDelegate?.playWaterSplash(intensity: Float(min(1.0, speed / 700.0)))
                            splashSoundCooldown = 0.16
                        }
                    }
                }
            }
        }

        // If cursor is already actively pushing a nearby snowball, let that ball cleanly roll & absorb snow
        // instead of carving dents behind it or spawning duplicate balls!
        if pushedExistingSnowball {
            cursorSweepMass = max(0, cursorSweepMass - dt * 24.0)
            return
        }

        var totalSwept: CGFloat = 0
        var touchedSurface: SnowSurface?
        let pushRadius: CGFloat = (isOptionScoopDragging || optionPressed || preferences.isPlayMode) ? 26.0 : 20.0

        for surface in surfaces.values {
            let maxDepth = (surface.isWindow || surface.isWidget)
                ? preferences.maxSnowDepth.maxWindowDepth
                : preferences.maxSnowDepth.maxBottomDepth
            let (swept, spray) = surface.pushSnow(
                atWorldX: pt.x,
                cursorY: pt.y,
                vx: cursorVelocity.dx,
                vy: cursorVelocity.dy,
                radius: pushRadius,
                maxDepth: maxDepth
            )
            if swept > 0 {
                totalSwept += swept
                touchedSurface = surface
                for s in spray {
                    spawnBurst(x: s.x, y: s.y, vx: s.vx, vy: s.vy, radius: s.size, life: CGFloat.random(in: 0.45...0.95), canDeposit: true)
                }
            }
        }

        if totalSwept > 0.4, let surface = touchedSurface {
            // Subtle crunch audio while sweeping snow
            if crunchSoundCooldown <= 0 && totalSwept > 2.2 {
                audioDelegate?.playSnowCrunch(intensity: Float(min(1.0, totalSwept / 18.0)))
                crunchSoundCooldown = 0.14
            }

            // Track consistent horizontal sweep direction to organically curl a small seed snowball out of the drift!
            let dir: CGFloat = cursorVelocity.dx >= 0 ? 1 : -1
            if abs(cursorVelocity.dx) > 48 {
                if cursorSweepDirection != 0 && cursorSweepDirection != dir {
                    cursorSweepMass *= 0.40
                }
                cursorSweepDirection = dir
                cursorSweepMass += totalSwept * (isOptionScoopDragging ? 1.85 : 1.0)
            }

            // Curl a small, natural seed snowball smoothly out of the leading edge of your swipe
            // (so it organically rolls forward and grows through the snowbank instead of popping in huge!)
            let spawnThreshold: CGFloat = isOptionScoopDragging ? 9.0 : 14.0
            let minInterval: TimeInterval = isOptionScoopDragging ? 0.35 : 0.75
            if cursorSweepMass >= spawnThreshold &&
                (simTime - lastSnowballSpawnTime) >= minInterval &&
                snowballs.count < maxSnowballs {
                let hasNearbyBall = snowballs.contains { hypot($0.x - pt.x, $0.y - pt.y) < $0.radius + 32 }
                if !hasNearbyBall {
                    let spawnX = max(surface.xMin + 6, min(surface.xMax - 6, pt.x + dir * 12))
                    let seedAbsorbed = surface.absorbPath(
                        fromX: pt.x,
                        toX: spawnX,
                        contactHalfWidth: 9.0
                    )
                    let seedMass = min(80.0, seedAbsorbed + cursorSweepMass * 0.45)
                    let initialRadius = max(7.5, min(12.5, cbrt(max(0, seedMass) * 26.0)))
                    let baseLedgeY = surface.ledgeY(atWorldX: spawnX)
                    let rollVX = max(-340, min(340, cursorVelocity.dx * 0.62))
                    let ball = Snowball(
                        x: spawnX,
                        y: baseLedgeY + initialRadius * 0.92,
                        radius: initialRadius,
                        vx: rollVX,
                        vy: 0
                    )
                    ball.spawnScale = 0.36
                    ball.attachedSurfaceID = surface.id
                    ball.isGrounded = true
                    ball.triggerSquash(0.12)
                    snowballs.append(ball)

                    cursorSweepMass = 0
                    lastSnowballSpawnTime = simTime
                    audioDelegate?.playPop()
                }
            }
        }
    }

    // MARK: - Pointer Hit Testing & Grab/Drag/Throw/Right-Click

    func interactiveTarget(at point: CGPoint) -> InteractiveTarget? {
        // Check snowplows topmost first so grabbing a running plow is effortless!
        for plow in snowplows.reversed() {
            if plow.contains(point: point, extraMargin: 8) {
                return .snowplow(plow.id)
            }
        }
        // Check snowballs next (generous 15pt margin + 24pt min radius so grabbing is effortless!)
        for ball in snowballs.reversed() {
            if ball.contains(point: point, extraMargin: 15) {
                return .snowball(ball.id)
            }
        }
        for man in snowmen.reversed() {
            if man.contains(point: point, extraMargin: 10) {
                return .snowman(man.id)
            }
        }
        return nil
    }

    func isPointNearSnow(at point: CGPoint, margin: CGFloat = 26) -> Bool {
        for surface in surfaces.values {
            guard point.x >= surface.xMin - margin && point.x <= surface.xMax + margin else { continue }
            let cx = max(surface.xMin, min(surface.xMax, point.x))
            let h = surface.heightAt(worldX: cx)
            let baseY = surface.ledgeY(atWorldX: cx)
            if h > 1.5 && point.y >= baseY - 12 && point.y <= baseY + h + margin {
                return true
            }
        }
        return false
    }

    func handleMouseDown(at point: CGPoint, optionPressed: Bool, playMode: Bool, preferences: SnowPreferences) -> Bool {
        // Snowplow placement mode: click (or click-drag-release) to drop the snowplow right here!
        if preferences.isPlacingSnowplow {
            if snowplows.count >= maxSnowplows {
                snowplows.removeFirst()
            }
            let plow = Snowplow(
                x: point.x,
                y: point.y,
                facingRight: preferences.snowplowPlacementFacingRight
            )
            plow.isGrabbed = true
            plow.triggerSquash(0.12)
            snowplows.append(plow)
            preferences.isPlacingSnowplow = false
            plowPlacementCursor = nil

            grabbedTarget = .snowplow(plow.id)
            hoveredTarget = .snowplow(plow.id)
            dragOffset = .zero
            lastDragPoint = point
            dragVelocity = .zero
            audioDelegate?.playPop()
            return true
        }

        if let target = interactiveTarget(at: point) {
            grabbedTarget = target
            hoveredTarget = target
            lastDragPoint = point
            dragVelocity = .zero

            switch target {
            case .snowball(let id):
                if let ball = snowballs.first(where: { $0.id == id }) {
                    ball.isGrabbed = true
                    ball.isGrounded = false
                    ball.attachedSurfaceID = nil
                    ball.vx = 0
                    ball.vy = 0
                    dragOffset = CGVector(dx: ball.x - point.x, dy: ball.y - point.y)
                    audioDelegate?.playSnowCrunch(intensity: 0.35)
                }
            case .snowman(let id):
                if let man = snowmen.first(where: { $0.id == id }) {
                    man.isGrabbed = true
                    man.isGrounded = false
                    man.attachedSurfaceID = nil
                    man.vx = 0
                    man.vy = 0
                    dragOffset = CGVector(dx: man.x - point.x, dy: man.y - point.y)
                    audioDelegate?.playSnowCrunch(intensity: 0.4)
                }
            case .snowplow(let id):
                if let plow = snowplows.first(where: { $0.id == id }) {
                    plow.isGrabbed = true
                    plow.isGrounded = false
                    plow.attachedSurfaceID = nil
                    plow.vx = 0
                    plow.vy = 0
                    plow.resetCleanupTimers()
                    dragOffset = CGVector(dx: plow.x - point.x, dy: plow.y - point.y)
                    audioDelegate?.playPop()
                }
            }
            return true
        }

        // Option-click or Play Mode click on snow -> immediately scoop a small snowball right into your hand
        // so dragging horizontally smoothly rolls & grows it along the snowbank in real time!
        if optionPressed || playMode {
            if snowballs.count < maxSnowballs {
                for id in orderedSurfaceIDs.reversed() {
                    guard let surface = surfaces[id] else { continue }
                    guard point.x >= surface.xMin - 8 && point.x <= surface.xMax + 8 else { continue }
                    let cx = max(surface.xMin + 4, min(surface.xMax - 4, point.x))
                    let h = surface.heightAt(worldX: cx)
                    let ly = surface.ledgeY(atWorldX: cx)
                    if h > 1.5 && point.y >= ly - 14 && point.y <= ly + h + 22 {
                        let seedAbsorbed = surface.absorbPath(fromX: cx - 4, toX: cx + 4, contactHalfWidth: 10.0)
                        let initR = max(7.5, min(12.5, cbrt(max(0, seedAbsorbed) * 26.0)))
                        let ball = Snowball(
                            x: cx,
                            y: ly + initR * 0.92,
                            radius: initR,
                            vx: 0,
                            vy: 0
                        )
                        ball.spawnScale = 0.42
                        ball.isGrabbed = true
                        ball.isGrounded = true
                        ball.attachedSurfaceID = surface.id
                        ball.triggerSquash(0.14)
                        snowballs.append(ball)

                        grabbedTarget = .snowball(ball.id)
                        hoveredTarget = .snowball(ball.id)
                        dragOffset = .zero
                        lastDragPoint = point
                        dragVelocity = .zero
                        lastSnowballSpawnTime = simTime
                        audioDelegate?.playSnowCrunch(intensity: 0.42)
                        return true
                    }
                }
            }
            isOptionScoopDragging = true
            lastDragPoint = point
            cursorSweepMass += 6.0
            return true
        }

        return false
    }

    func handleMouseDragged(to point: CGPoint, dt: CGFloat) {
        if let prev = lastDragPoint {
            let safeDt = max(dt, 1.0 / 120.0)
            let vx = (point.x - prev.x) / safeDt
            let vy = (point.y - prev.y) / safeDt
            dragVelocity = CGVector(
                dx: dragVelocity.dx * 0.45 + vx * 0.55,
                dy: dragVelocity.dy * 0.45 + vy * 0.55
            )
        }
        lastDragPoint = point

        guard let target = grabbedTarget else { return }

        switch target {
        case .snowball(let id):
            guard let ball = snowballs.first(where: { $0.id == id }) else { return }
            let prevX = ball.x
            let targetX = point.x + dragOffset.dx
            let targetY = point.y + dragOffset.dy
            let clampR = min(ball.radius, bounds.width * 0.48)
            let clampRY = min(ball.radius, bounds.height * 0.48)
            ball.x = max(clampR, min(bounds.width - clampR, targetX))
            ball.y = max(clampRY, min(bounds.height - clampRY, targetY))
            let dragStep = abs(ball.x - prevX)
            ball.rotation -= (ball.x - prevX) / max(ball.radius, 6.0)

            // When dragging horizontally along a snow surface, gently keep the snowball resting smoothly on the ledge
            // and cleanly absorb all snow in its path! Pulling the cursor upward lifts the snowball cleanly into the air.
            let contactR = min(56.0, max(6.5, ball.radius * 0.68))
            var rollingOnSurface = false
            for id in orderedSurfaceIDs.reversed() {
                guard let surface = surfaces[id] else { continue }
                guard ball.x + contactR >= surface.xMin && ball.x - contactR <= surface.xMax else { continue }
                let ly = surface.ledgeY(atWorldX: ball.x)
                let topY = surface.surfaceTopY(atWorldX: ball.x)
                let ballBottom = ball.y - ball.radius
                if ballBottom >= ly - 16 && ballBottom <= max(ly + 16, topY + 14) {
                    // Gently glue bottom to the ledge while rolling horizontally (pulling cursor higher lifts it!)
                    if targetY <= ly + ball.radius + max(18.0, topY - ly) {
                        ball.y = max(clampRY, min(bounds.height - clampRY, ly + ball.radius * 0.92))
                        ball.isGrounded = true
                        ball.attachedSurfaceID = surface.id
                        rollingOnSurface = true
                    }
                    if dragStep > 0.25 {
                        let absorbed = surface.absorbPath(fromX: prevX, toX: ball.x, contactHalfWidth: contactR)
                        if absorbed > 0.05 {
                            ball.grow(byMass: absorbed)
                            if rollingOnSurface {
                                ball.y = max(clampRY, min(bounds.height - clampRY, ly + ball.radius * 0.92))
                            }
                            if crunchSoundCooldown <= 0 {
                                audioDelegate?.playSnowCrunch(intensity: 0.45)
                                crunchSoundCooldown = 0.13
                            }
                        }
                    }
                    break
                }
            }
            if !rollingOnSurface {
                ball.isGrounded = false
                ball.attachedSurfaceID = nil
            }

            // Compute live snap preview for effortless snowman building!
            snapPreview = findSnapCandidate(for: ball)

        case .snowman(let id):
            guard let man = snowmen.first(where: { $0.id == id }) else { return }
            let targetX = point.x + dragOffset.dx
            let targetY = point.y + dragOffset.dy
            man.x = max(man.bottomRadius, min(bounds.width - man.bottomRadius, targetX))
            man.y = max(0, min(bounds.height - man.totalHeight, targetY))
            man.wobbleAngle = max(-0.35, min(0.35, -dragVelocity.dx * 0.0005))

        case .snowplow(let id):
            guard let plow = snowplows.first(where: { $0.id == id }) else { return }
            let targetX = point.x + dragOffset.dx
            let targetY = point.y + dragOffset.dy
            plow.x = max(plow.width * 0.5, min(bounds.width - plow.width * 0.5, targetX))
            plow.y = max(0, min(bounds.height - plow.height, targetY))
            // Naturally orient the snowplow toward the horizontal direction you're dragging it!
            if abs(dragVelocity.dx) > 65 {
                plow.facingRight = dragVelocity.dx > 0
            }
        }
    }

    func handleMouseUp(at point: CGPoint) {
        isOptionScoopDragging = false
        lastDragPoint = nil

        guard let target = grabbedTarget else {
            snapPreview = nil
            return
        }
        grabbedTarget = nil

        let releaseSpeed = hypot(dragVelocity.dx, dragVelocity.dy)
        let clampedVX = max(-1250, min(1250, dragVelocity.dx * 0.82))
        let clampedVY = max(-1100, min(1250, dragVelocity.dy * 0.82))

        switch target {
        case .snowball(let id):
            if let ballIndex = snowballs.firstIndex(where: { $0.id == id }) {
                let ball = snowballs[ballIndex]
                ball.isGrabbed = false

                // If released gently inside the snap zone, immediately assemble the snowman!
                if releaseSpeed < 340 && attemptSnapMerge(ballIndex: ballIndex) {
                    snapPreview = nil
                    return
                }

                ball.vx = clampedVX
                ball.vy = clampedVY
                if releaseSpeed > 260 {
                    audioDelegate?.playSnowWhoosh(speed: Float(min(1.0, releaseSpeed / 900.0)))
                }
            }

        case .snowman(let id):
            if let man = snowmen.first(where: { $0.id == id }) {
                man.isGrabbed = false
                man.vx = clampedVX * 0.55
                man.vy = clampedVY * 0.55
            }

        case .snowplow(let id):
            if let plow = snowplows.first(where: { $0.id == id }) {
                plow.isGrabbed = false
                plow.resetCleanupTimers()
                plow.vx = clampedVX * 0.32
                plow.vy = min(350, clampedVY * 0.35)
                plow.triggerSquash(0.10)
            }
        }

        snapPreview = nil
    }

    func handleRightMouseDown(at point: CGPoint, optionPressed: Bool, preferences: SnowPreferences) -> Bool {
        // Right-clicking while placing a snowplow flips its initial driving direction!
        if preferences.isPlacingSnowplow {
            preferences.snowplowPlacementFacingRight.toggle()
            audioDelegate?.playPop()
            return true
        }

        // Right-clicking an existing snowplow flips its direction (Option+Right-Click removes it!)
        if let idx = snowplows.lastIndex(where: { $0.contains(point: point, extraMargin: 8) }) {
            if optionPressed {
                let removed = snowplows.remove(at: idx)
                audioDelegate?.playSnowPoof(intensity: 0.4)
                for _ in 0..<8 {
                    spawnBurst(
                        x: removed.x + CGFloat.random(in: -18...18),
                        y: removed.y + CGFloat.random(in: 4...22),
                        vx: CGFloat.random(in: -65...65),
                        vy: CGFloat.random(in: 25...95),
                        radius: CGFloat.random(in: 2.2...4.5),
                        life: CGFloat.random(in: 0.4...0.8),
                        canDeposit: false
                    )
                }
            } else {
                snowplows[idx].flipDirection()
                snowplows[idx].resetCleanupTimers()
                audioDelegate?.playPop()
            }
            return true
        }

        // Right-clicking a snowman cycles its hat, scarf, and expression!
        for man in snowmen.reversed() {
            if man.contains(point: point, extraMargin: 6) {
                man.cycleAppearance()
                audioDelegate?.playPop()
                spawnCelebrationSparkles(at: CGPoint(x: man.x, y: man.y + man.totalHeight * 0.8), count: 8)
                return true
            }
        }
        // Right-clicking a snowball gently bursts it back into fluffy snow!
        if let idx = snowballs.lastIndex(where: { $0.contains(point: point, extraMargin: 6) }) {
            let ball = snowballs.remove(at: idx)
            shatterSnowball(ball, extraSpeed: 90)
            audioDelegate?.playSnowPoof(intensity: 0.45)
            return true
        }
        return false
    }

    // MARK: - Snowball Physics

    private func updateSnowballs(dt: CGFloat, preferences: SnowPreferences) {
        for ball in snowballs {
            ball.updateSquash(dt: dt)
            ball.mergeCooldown = max(0, ball.mergeCooldown - dt)
            if ball.isGrabbed { continue }

            // Gravity & subtle wind when airborne
            if !ball.isGrounded {
                ball.vy += gravity * dt
                ball.vx += currentWind * 28.0 * dt
            } else {
                // Still pull slightly downward to verify ground contact
                ball.vy += gravity * dt * 0.35
            }

            let prevX = ball.x
            let prevBottom = ball.y - ball.radius
            ball.x += ball.vx * dt
            ball.y += ball.vy * dt

            // Screen side bounds bounce (safe even for giant snowballs wider than half the screen!)
            if ball.radius < bounds.width * 0.48 {
                if ball.x - ball.radius < 0 {
                    ball.x = ball.radius
                    ball.vx = abs(ball.vx) * 0.52
                    ball.triggerSquash(0.08)
                } else if ball.x + ball.radius > bounds.width {
                    ball.x = bounds.width - ball.radius
                    ball.vx = -abs(ball.vx) * 0.52
                    ball.triggerSquash(0.08)
                }
            } else {
                if ball.x < 0 {
                    ball.x = 0
                    ball.vx = abs(ball.vx) * 0.52
                } else if ball.x > bounds.width {
                    ball.x = bounds.width
                    ball.vx = -abs(ball.vx) * 0.52
                }
            }
            if ball.radius < bounds.height * 0.48 && ball.y + ball.radius > bounds.height {
                ball.y = bounds.height - ball.radius
                ball.vy = -abs(ball.vy) * 0.4
            }

            // Surface landing & rolling
            var landedSurface: SnowSurface?
            var bestSurfaceY: CGFloat = -.greatestFiniteMagnitude

            for id in orderedSurfaceIDs {
                guard let surface = surfaces[id] else { continue }
                guard ball.x >= surface.xMin - 2 && ball.x <= surface.xMax + 2 else { continue }

                // Skip hidden bins
                if let bin = surface.binIndex(forWorldX: ball.x), !surface.visibleMask[bin] {
                    continue
                }

                // Roll directly along the solid surface ledge (plowing horizontally through snowdrifts without
                // climbing on top of them or shrinking them from the top down!)
                let ledgeY = surface.ledgeY(atWorldX: ball.x)
                let newBottom = ball.y - ball.radius

                // Land if descending onto surface or staying stuck to current surface
                let wasOnThisSurface = (ball.attachedSurfaceID == id)
                if (ball.vy <= 0 && prevBottom >= ledgeY - 14 && newBottom <= ledgeY + 4) ||
                    (wasOnThisSurface && newBottom <= ledgeY + 10 && ball.vy <= 25) {
                    if ledgeY > bestSurfaceY {
                        bestSurfaceY = ledgeY
                        landedSurface = surface
                    }
                }
            }

            if let surface = landedSurface {
                let impactSpeed = abs(ball.vy)
                let wasAirborne = !ball.isGrounded

                ball.y = bestSurfaceY + ball.radius * 0.92
                ball.attachedSurfaceID = surface.id
                ball.isGrounded = true

                if wasAirborne && impactSpeed > 180 {
                    // Bounce gently & kick up landing puff!
                    ball.vy = impactSpeed * 0.22
                    ball.vx *= 0.82
                    ball.triggerSquash(min(0.22, impactSpeed / 1400.0))
                    audioDelegate?.playSnowPoof(intensity: Float(min(0.7, impactSpeed / 850.0)))
                    for _ in 0..<7 {
                        spawnBurst(
                            x: ball.x + CGFloat.random(in: -ball.radius...ball.radius),
                            y: bestSurfaceY + 2,
                            vx: ball.vx * 0.2 + CGFloat.random(in: -75...75),
                            vy: CGFloat.random(in: 30...115),
                            radius: CGFloat.random(in: 2.0...4.5),
                            life: CGFloat.random(in: 0.4...0.85),
                            canDeposit: true
                        )
                    }
                    if ball.vy < 45 { ball.vy = 0 }
                } else {
                    ball.vy = 0
                }

                // True ledge slope acceleration (tilted Stage Manager cards roll downhill without snowbanks pushing back!)
                let leftLedge = surface.ledgeY(atWorldX: max(surface.xMin, ball.x - 10))
                let rightLedge = surface.ledgeY(atWorldX: min(surface.xMax, ball.x + 10))
                let slope = (rightLedge - leftLedge) / 20.0
                ball.vx -= slope * 260.0 * dt

                // Rolling friction
                ball.vx *= pow(0.22, dt)
                if abs(ball.vx) < 4 { ball.vx = 0 }

                // Spin rotation & cleanly absorb all snow directly in the rolled path!
                let rollDist = abs(ball.vx * dt)
                ball.rotation -= (ball.vx * dt) / max(ball.radius, 6.0)

                if rollDist > 0.25 && abs(ball.vx) > 14 {
                    let contactR = min(56.0, max(6.5, ball.radius * 0.68))
                    let absorbed = surface.absorbPath(
                        fromX: prevX,
                        toX: ball.x,
                        contactHalfWidth: contactR
                    )
                    if absorbed > 0.05 {
                        ball.grow(byMass: absorbed)
                        if crunchSoundCooldown <= 0 && abs(ball.vx) > 55 {
                            audioDelegate?.playSnowCrunch(intensity: Float(min(0.75, abs(ball.vx) / 360.0)))
                            crunchSoundCooldown = 0.16
                        }
                    }
                }
            } else {
                ball.isGrounded = false
                ball.attachedSurfaceID = nil
                ball.rotation -= (ball.vx * dt) / max(ball.radius * 1.4, 8.0)

                // Safety floor clamp so a snowball can never disappear below the screen
                if ball.y - ball.radius < 0 {
                    ball.y = ball.radius
                    ball.vy = abs(ball.vy) * 0.25
                    ball.vx *= 0.78
                    ball.isGrounded = true
                    ball.attachedSurfaceID = .screenBottom
                }
            }
        }
    }

    // MARK: - Snowman Physics

    private func updateSnowmen(dt: CGFloat) {
        for man in snowmen {
            man.updateAnimation(dt: dt, wind: currentWind)
            if man.isGrabbed { continue }

            if !man.isGrounded {
                man.vy += gravity * dt
            } else {
                man.vy += gravity * dt * 0.25
            }

            let prevY = man.y
            man.x += man.vx * dt
            man.y += man.vy * dt

            man.x = max(man.bottomRadius, min(bounds.width - man.bottomRadius, man.x))

            var landedSurface: SnowSurface?
            var bestY: CGFloat = -.greatestFiniteMagnitude

            for id in orderedSurfaceIDs {
                guard let surface = surfaces[id] else { continue }
                guard man.x >= surface.xMin - 4 && man.x <= surface.xMax + 4 else { continue }
                let topY = surface.surfaceTopY(atWorldX: man.x)
                let wasOnThis = (man.attachedSurfaceID == id)
                if (man.vy <= 0 && prevY >= topY - 12 && man.y <= topY + 3) ||
                    (wasOnThis && man.y <= topY + 8 && man.vy <= 20) {
                    if topY > bestY {
                        bestY = topY
                        landedSurface = surface
                    }
                }
            }

            if let surface = landedSurface {
                let impact = abs(man.vy)
                let wasAirborne = !man.isGrounded
                man.y = bestY - 1.5
                man.vy = 0
                man.vx *= pow(0.04, dt)
                if abs(man.vx) < 3 { man.vx = 0 }
                man.attachedSurfaceID = surface.id
                man.isGrounded = true

                if wasAirborne && impact > 160 {
                    man.wobbleVel += CGFloat.random(in: -3.2...3.2)
                    audioDelegate?.playSnowPoof(intensity: 0.35)
                }
            } else {
                man.isGrounded = false
                man.attachedSurfaceID = nil
                if man.y < 0 {
                    man.y = 0
                    man.vy = 0
                    man.vx *= 0.6
                    man.isGrounded = true
                    man.attachedSurfaceID = .screenBottom
                }
            }
        }
    }

    // MARK: - Snowplow Physics & Unstoppable Bulldozing

    private func updateSnowplows(dt: CGFloat) {
        var toRemove = Set<UUID>()

        for plow in snowplows {
            plow.updateAnimation(dt: dt)
            if plow.isGrabbed { continue }

            // Gravity when airborne (drives straight off ledges and drops onto lower surfaces!)
            if !plow.isGrounded {
                plow.vy += gravity * dt
            } else {
                plow.vy += gravity * dt * 0.25
            }

            let prevY = plow.y
            plow.x += plow.vx * dt
            plow.y += plow.vy * dt

            // Drive straight into the left/right screen edge ("wall") and disappear cleanly!
            let exitMargin = plow.width * 0.85 + 14.0
            if (plow.facingRight && plow.x > bounds.width + exitMargin) ||
                (!plow.facingRight && plow.x < -exitMargin) {
                toRemove.insert(plow.id)
                continue
            }

            // Find rigid surface directly underneath the snowplow
            var landedSurface: SnowSurface?
            var bestSurfaceY: CGFloat = -.greatestFiniteMagnitude

            for id in orderedSurfaceIDs {
                guard let surface = surfaces[id] else { continue }
                guard plow.x >= surface.xMin - 4 && plow.x <= surface.xMax + 4 else { continue }
                let ledgeY = surface.ledgeY(atWorldX: plow.x)
                let snowTopY = surface.surfaceTopY(atWorldX: plow.x)
                let wasOnThis = (plow.attachedSurfaceID == id)

                if (plow.vy <= 0 && prevY >= ledgeY - 14 && plow.y <= snowTopY + 8) ||
                    (wasOnThis && plow.y <= snowTopY + 16 && plow.vy <= 25) {
                    if ledgeY > bestSurfaceY {
                        bestSurfaceY = ledgeY
                        landedSurface = surface
                    }
                }
            }

            let dir: CGFloat = plow.facingRight ? 1.0 : -1.0
            let bladeX = plow.bladeWorldX

            if let surface = landedSurface {
                let wasAirborne = !plow.isGrounded
                let impact = abs(plow.vy)

                let underH = min(3.0, surface.heightAt(worldX: plow.x) * 0.35)
                plow.y = bestSurfaceY + underH
                plow.vy = 0
                plow.isGrounded = true
                plow.attachedSurfaceID = surface.id

                if wasAirborne && impact > 140 {
                    plow.triggerSquash(min(0.22, impact / 1200.0))
                    audioDelegate?.playSnowPoof(intensity: Float(min(0.6, impact / 900.0)))
                    let scoopedOnLand = surface.scoop(atWorldX: plow.x, radius: plow.width * 0.55, strength: 0.65)
                    if scoopedOnLand > 0.5 {
                        for _ in 0..<8 {
                            spawnBurst(
                                x: plow.x + CGFloat.random(in: -22...22),
                                y: bestSurfaceY + 4,
                                vx: CGFloat.random(in: -95...95),
                                vy: CGFloat.random(in: 45...135),
                                radius: CGFloat.random(in: 2.2...4.8),
                                life: CGFloat.random(in: 0.5...1.0),
                                canDeposit: false
                            )
                        }
                    }
                }

                // Drive relentlessly forward — never reverses at ledges!
                let clampedBladeX = max(surface.xMin, min(surface.xMax, bladeX))
                let snowAhead = surface.heightAt(worldX: clampedBladeX)
                let targetSpeed = dir * (plow.cruiseSpeed / (1.0 + snowAhead * 0.020))
                plow.vx += (targetSpeed - plow.vx) * min(1.0, dt * 9.0)
                plow.wheelAngle -= (plow.vx * dt) / 5.5

                // Carve snow right in front of the blade & launch a dramatic snow-spray fountain!
                let scooped = surface.scoop(atWorldX: bladeX, radius: 19.0, strength: 0.88)
                    + surface.scoop(atWorldX: plow.x + dir * 10, radius: 14.0, strength: 0.72)

                if scooped > 0.2 {
                    plow.bladeLoad = min(1.0, plow.bladeLoad + dt * 6.5)

                    if crunchSoundCooldown <= 0 {
                        audioDelegate?.playSnowCrunch(intensity: Float(min(0.85, scooped / 14.0 + 0.25)))
                        crunchSoundCooldown = 0.13
                    }

                    let sprayCount = min(6, max(1, Int(scooped * 0.58)))
                    for _ in 0..<sprayCount {
                        let pvX = dir * CGFloat.random(in: 55...150) + CGFloat.random(in: -25...25)
                        let pvY = CGFloat.random(in: 85...205) + snowAhead * 2.2
                        spawnBurst(
                            x: bladeX - dir * CGFloat.random(in: 0...6),
                            y: bestSurfaceY + CGFloat.random(in: 3...max(8, snowAhead)),
                            vx: pvX,
                            vy: pvY,
                            radius: CGFloat.random(in: 2.2...5.0),
                            life: CGFloat.random(in: 0.45...0.95),
                            canDeposit: false
                        )
                    }
                } else {
                    plow.bladeLoad = max(0, plow.bladeLoad - dt * 4.5)
                }
            } else {
                // Airborne off a window/widget edge! Keep horizontal forward momentum as it drops down
                plow.isGrounded = false
                plow.attachedSurfaceID = nil
                plow.bladeLoad = max(0, plow.bladeLoad - dt * 5.0)
                let minAirSpeed = dir * (plow.cruiseSpeed * 0.85)
                if (dir > 0 && plow.vx < minAirSpeed) || (dir < 0 && plow.vx > minAirSpeed) {
                    plow.vx += (minAirSpeed - plow.vx) * min(1.0, dt * 4.0)
                }
                plow.wheelAngle -= (plow.vx * dt) / 5.5

                if plow.y < 0 {
                    plow.y = 0
                    plow.vy = 0
                    plow.isGrounded = true
                    plow.attachedSurfaceID = .screenBottom
                }
            }

            // Bulldoze straight through ANY snowballs in its path!
            var smashedBalls = Set<UUID>()
            for ball in snowballs where !ball.isGrabbed {
                let dx = ball.x - bladeX
                let dy = abs((ball.y - ball.radius) - plow.y)
                if dy < 28 && abs(dx) < ball.radius + 16 && (dx * dir > -14) {
                    if ball.radius < 22 {
                        smashedBalls.insert(ball.id)
                        shatterSnowball(ball, extraSpeed: 180)
                        audioDelegate?.playSnowPoof(intensity: 0.55)
                    } else {
                        ball.vx = dir * max(260, abs(plow.vx) * 2.8)
                        ball.vy = max(ball.vy, 130)
                        ball.triggerSquash(0.18)
                    }
                }
            }
            if !smashedBalls.isEmpty {
                snowballs.removeAll { smashedBalls.contains($0.id) }
            }

            // Bulldoze straight through ANY snowmen in its path — smash them into flying snow & hats!
            var smashedMen: [Int] = []
            for (mIdx, man) in snowmen.enumerated() where !man.isGrabbed {
                let dx = man.x - plow.x
                let dy = abs(man.y - plow.y)
                if dy < 32 && abs(dx) < (plow.width * 0.5 + man.bottomRadius + 14) && (dx * dir > -10) {
                    smashedMen.append(mIdx)
                }
            }
            for mIdx in smashedMen.reversed() {
                let man = snowmen.remove(at: mIdx)
                shatterSnowman(man, impactVX: dir * 240, impactVY: 170)
                plow.triggerSquash(0.08)
            }
        }

        if !toRemove.isEmpty {
            snowplows.removeAll { toRemove.contains($0.id) }
        }
    }

    // MARK: - Snowball Collisions, Breaking, & Snowman Assembly

    private func findSnapCandidate(for dragged: Snowball) -> SnapPreview? {
        // 1. Stack onto ANY existing snowman (unlimited tiers & unlimited sizes!)
        var bestPreview: SnapPreview?
        var bestDist: CGFloat = .greatestFiniteMagnitude

        for man in snowmen where !man.isGrabbed {
            let snapPt = CGPoint(x: man.x, y: man.y + man.headTier.centerOffsetY + (man.headTier.radius + dragged.radius) * 0.76)
            let dist = hypot(dragged.x - snapPt.x, dragged.y - snapPt.y)
            let maxDist = man.headTier.radius + dragged.radius + 30
            if dist <= maxDist && dist < bestDist {
                bestDist = dist
                bestPreview = SnapPreview(center: snapPt, radius: dragged.radius, isUpgradeToThreeTier: true)
            }
        }
        if bestPreview != nil { return bestPreview }

        // 2. Stack onto ANY resting snowball to form a brand-new snowman!
        for other in snowballs where other.id != dragged.id && !other.isGrabbed {
            let expectedY = other.y + (other.radius + dragged.radius) * 0.76
            let dist = hypot(dragged.x - other.x, dragged.y - expectedY)
            let maxDist = other.radius + dragged.radius + 28
            if dist <= maxDist && dist < bestDist {
                bestDist = dist
                bestPreview = SnapPreview(
                    center: CGPoint(x: other.x, y: expectedY),
                    radius: dragged.radius,
                    isUpgradeToThreeTier: false
                )
            }
        }
        return bestPreview
    }

    private func attemptSnapMerge(ballIndex: Int) -> Bool {
        guard ballIndex < snowballs.count else { return false }
        let ball = snowballs[ballIndex]

        // 1. Stack onto ANY existing snowman (no tier cap, no size cap!)
        var bestMan: Snowman?
        var bestManDist: CGFloat = .greatestFiniteMagnitude
        for man in snowmen where !man.isGrabbed {
            let snapPt = CGPoint(x: man.x, y: man.y + man.headTier.centerOffsetY + (man.headTier.radius + ball.radius) * 0.76)
            let dist = hypot(ball.x - snapPt.x, ball.y - snapPt.y)
            if dist <= man.headTier.radius + ball.radius + 30 && dist < bestManDist {
                bestManDist = dist
                bestMan = man
            }
        }
        if let man = bestMan {
            snowballs.remove(at: ballIndex)
            man.addTier(radius: ball.radius)
            audioDelegate?.playSnowmanChime()
            spawnCelebrationSparkles(at: CGPoint(x: man.x, y: man.y + man.totalHeight * 0.82), count: 16)
            return true
        }

        // 2. Stack two snowballs -> brand new snowman (no snowman count limit, exact sizes preserved!)
        var candidateIdx: Int?
        var bestDist: CGFloat = .greatestFiniteMagnitude
        for (idx, other) in snowballs.enumerated() where idx != ballIndex && !other.isGrabbed {
            let expectedY = other.y + (other.radius + ball.radius) * 0.76
            let dist = hypot(ball.x - other.x, ball.y - expectedY)
            if dist <= other.radius + ball.radius + 28 && dist < bestDist {
                bestDist = dist
                candidateIdx = idx
            }
        }

        if let otherIdx = candidateIdx {
            let other = snowballs[otherIdx]
            let baseBall = other.y <= ball.y ? other : ball
            let topBall = other.y <= ball.y ? ball : other

            let radii = [baseBall.radius, topBall.radius]
            let snowman = Snowman(
                x: baseBall.x,
                y: baseBall.y - baseBall.radius * 0.9,
                tierRadii: radii,
                attachedSurfaceID: baseBall.attachedSurfaceID
            )
            snowman.isGrounded = baseBall.isGrounded

            // Remove higher index first
            let highIdx = max(ballIndex, otherIdx)
            let lowIdx = min(ballIndex, otherIdx)
            snowballs.remove(at: highIdx)
            snowballs.remove(at: lowIdx)

            snowmen.append(snowman)
            audioDelegate?.playSnowmanChime()
            spawnCelebrationSparkles(at: CGPoint(x: snowman.x, y: snowman.y + snowman.totalHeight * 0.65), count: 14)
            return true
        }

        return false
    }

    private func resolveSnowballInteractions() {
        var ballsToRemove = Set<UUID>()
        var newlyCreatedSnowmen: [Snowman] = []

        // 1. Snowball vs Snowball
        if snowballs.count >= 2 {
            for i in 0..<snowballs.count {
                let a = snowballs[i]
                if a.isGrabbed || ballsToRemove.contains(a.id) { continue }
                for j in (i + 1)..<snowballs.count {
                    let b = snowballs[j]
                    if b.isGrabbed || ballsToRemove.contains(b.id) { continue }

                    let dx = b.x - a.x
                    let dy = b.y - a.y
                    let dist = hypot(dx, dy)
                    let minDist = a.radius + b.radius
                    guard dist < minDist && dist > 0.001 else { continue }

                    let relVx = b.vx - a.vx
                    let relVy = b.vy - a.vy
                    let relSpeed = hypot(relVx, relVy)

                    // Fast throw collision -> SMASH both snowballs!
                    if relSpeed > 265 {
                        ballsToRemove.insert(a.id)
                        ballsToRemove.insert(b.id)
                        shatterSnowball(a, extraSpeed: relSpeed * 0.35)
                        shatterSnowball(b, extraSpeed: relSpeed * 0.35)
                        audioDelegate?.playSnowPoof(intensity: Float(min(1.0, relSpeed / 650.0)))
                        break
                    }

                    // Gentle vertical landing on top of another resting snowball -> Auto-build snowman (unlimited count & sizes!)
                    let verticalStack = abs(dy) > abs(dx) * 0.85
                    if verticalStack && relSpeed < 220 && a.mergeCooldown <= 0 && b.mergeCooldown <= 0 {
                        let lower = a.y < b.y ? a : b
                        let upper = a.y < b.y ? b : a
                        if lower.isGrounded {
                            ballsToRemove.insert(a.id)
                            ballsToRemove.insert(b.id)
                            let man = Snowman(
                                x: lower.x,
                                y: lower.y - lower.radius * 0.9,
                                tierRadii: [lower.radius, upper.radius],
                                attachedSurfaceID: lower.attachedSurfaceID
                            )
                            man.isGrounded = true
                            newlyCreatedSnowmen.append(man)
                            audioDelegate?.playSnowmanChime()
                            spawnCelebrationSparkles(at: CGPoint(x: man.x, y: man.y + man.totalHeight * 0.65), count: 14)
                            break
                        }
                    }

                    // Otherwise: gentle elastic snow bump separation
                    let nx = dx / dist
                    let ny = dy / dist
                    let overlap = (minDist - dist) * 0.52
                    a.x -= nx * overlap
                    a.y -= ny * overlap
                    b.x += nx * overlap
                    b.y += ny * overlap

                    let closingSpeed = relVx * nx + relVy * ny
                    if closingSpeed < 0 {
                        let impulse = -closingSpeed * 0.62
                        a.vx -= nx * impulse
                        a.vy -= ny * impulse
                        b.vx += nx * impulse
                        b.vy += ny * impulse
                    }
                }
            }
        }

        // 2. Snowball vs Snowman (upgrade 2-tier on gentle drop, OR knock over with thrown snowball!)
        var menToRemove = Set<UUID>()
        for ball in snowballs where !ball.isGrabbed && !ballsToRemove.contains(ball.id) {
            for man in snowmen where !man.isGrabbed && !menToRemove.contains(man.id) {
                let speed = hypot(ball.vx, ball.vy)

                // Check gentle drop onto head of ANY existing snowman -> stack another tier (unlimited tiers & sizes!)
                if speed < 230 && ball.mergeCooldown <= 0 {
                    let topPt = CGPoint(x: man.x, y: man.y + man.headTier.centerOffsetY + (man.headTier.radius + ball.radius) * 0.76)
                    if hypot(ball.x - topPt.x, ball.y - topPt.y) < man.headTier.radius + ball.radius + 14 &&
                        ball.y > man.y + man.headTier.centerOffsetY {
                        ballsToRemove.insert(ball.id)
                        man.addTier(radius: ball.radius)
                        audioDelegate?.playSnowmanChime()
                        spawnCelebrationSparkles(at: CGPoint(x: man.x, y: man.y + man.totalHeight * 0.82), count: 16)
                        break
                    }
                }

                // Body hit test
                if man.contains(point: CGPoint(x: ball.x, y: ball.y), extraMargin: ball.radius * 0.7) {
                    if speed > 215 {
                        // Thrown snowball hits snowman!
                        ballsToRemove.insert(ball.id)
                        shatterSnowball(ball, extraSpeed: speed * 0.35)

                        let damage = (speed - 170) / 300.0
                        man.stability -= damage
                        man.wobbleVel += (ball.vx >= 0 ? 1 : -1) * min(9.0, speed * 0.015)

                        if man.stability <= 0.15 || speed > 360 {
                            menToRemove.insert(man.id)
                            shatterSnowman(man, impactVX: ball.vx * 0.45, impactVY: max(90, ball.vy * 0.3 + 120))
                        } else {
                            audioDelegate?.playSnowPoof(intensity: 0.55)
                        }
                        break
                    } else if speed > 25 {
                        // Gentle roll bounce off snowman
                        let pushDir: CGFloat = ball.x >= man.x ? 1 : -1
                        ball.vx = pushDir * max(40, abs(ball.vx) * 0.5)
                        man.wobbleVel -= pushDir * 1.6
                    }
                }
            }
        }

        if !ballsToRemove.isEmpty {
            snowballs.removeAll { ballsToRemove.contains($0.id) }
        }
        if !menToRemove.isEmpty {
            snowmen.removeAll { menToRemove.contains($0.id) }
        }
        if !newlyCreatedSnowmen.isEmpty {
            snowmen.append(contentsOf: newlyCreatedSnowmen)
        }
    }

    private func shatterSnowball(_ ball: Snowball, extraSpeed: CGFloat) {
        let count = Int(max(10, min(28, ball.radius * 0.85)))
        for _ in 0..<count {
            let angle = CGFloat.random(in: 0...(2 * .pi))
            let spd = CGFloat.random(in: 40...(160 + extraSpeed))
            spawnBurst(
                x: ball.x + cos(angle) * CGFloat.random(in: 0...(ball.radius * 0.6)),
                y: ball.y + sin(angle) * CGFloat.random(in: 0...(ball.radius * 0.6)),
                vx: ball.vx * 0.25 + cos(angle) * spd,
                vy: ball.vy * 0.25 + sin(angle) * spd + CGFloat.random(in: 25...95),
                radius: CGFloat.random(in: 2.2...5.8),
                life: CGFloat.random(in: 0.55...1.35),
                canDeposit: true
            )
        }
    }

    private func shatterSnowman(_ man: Snowman, impactVX: CGFloat, impactVY: CGFloat) {
        audioDelegate?.playSnowPoof(intensity: 0.88)

        // Burst every tier into fluffy snow particles!
        for tier in man.tiers {
            let cx = man.x + sin(man.wobbleAngle) * tier.centerOffsetY
            let cy = man.y + cos(man.wobbleAngle) * tier.centerOffsetY
            let count = Int(max(10, tier.radius * 0.9))
            for _ in 0..<count {
                let angle = CGFloat.random(in: 0...(2 * .pi))
                let spd = CGFloat.random(in: 55...230)
                spawnBurst(
                    x: cx + cos(angle) * CGFloat.random(in: 0...tier.radius),
                    y: cy + sin(angle) * CGFloat.random(in: 0...tier.radius),
                    vx: impactVX + cos(angle) * spd,
                    vy: impactVY + sin(angle) * spd,
                    radius: CGFloat.random(in: 2.5...6.2),
                    life: CGFloat.random(in: 0.7...1.5),
                    canDeposit: true
                )
            }
        }

        // Launch its hat and carrot nose spinning into the air!
        let head = man.headTier
        let headX = man.x + sin(man.wobbleAngle) * head.centerOffsetY
        let headY = man.y + cos(man.wobbleAngle) * head.centerOffsetY

        if man.hatStyle != .none {
            fallingAccessories.append(FallingAccessory(
                kind: .hat(man.hatStyle),
                x: headX,
                y: headY + head.radius * 0.85,
                vx: impactVX * 0.75 + CGFloat.random(in: -90...90),
                vy: max(180, impactVY + CGFloat.random(in: 120...220)),
                angle: man.wobbleAngle,
                angularVel: CGFloat.random(in: -8.5...8.5),
                scale: head.radius / 16.0,
                life: 1.5,
                maxLife: 1.5
            ))
        }

        fallingAccessories.append(FallingAccessory(
            kind: .carrot,
            x: headX + (man.facingRight ? head.radius * 0.45 : -head.radius * 0.45),
            y: headY,
            vx: impactVX * 0.8 + CGFloat.random(in: -110...110),
            vy: max(140, impactVY + CGFloat.random(in: 80...180)),
            angle: 0,
            angularVel: CGFloat.random(in: -11...11),
            scale: head.radius / 16.0,
            life: 1.25,
            maxLife: 1.25
        ))
    }

    // MARK: - Rain, Liquid Pooling, Window Glass Droplets, Reflections & Squeegee Wipe

    func triggerLightning() {
        activeLightning = LightningBolt.generate(bounds: bounds)
        audioDelegate?.playThunder()
    }

    /// Launches a sleek top-to-bottom glossy squeegee wipe that visibly clears all
    /// window glass droplets, wet reflections, and leftover snow!
    func triggerWipeMoisture() {
        let startY = bounds.height + 24
        wipeSweep = WipeSweepState(
            y: startY,
            prevY: startY,
            speed: max(1850, bounds.height * 2.15)
        )
        audioDelegate?.playWaterSplash(intensity: 0.55)
    }

    private func releaseGlassDroplets(for surfaceID: SurfaceID, rect: CGRect) {
        var idx = 0
        while idx < glassDroplets.count {
            if glassDroplets[idx].surfaceID == surfaceID {
                let d = glassDroplets[idx]
                spawnRainSplash(
                    x: rect.minX + d.localX,
                    y: rect.minY + d.localY,
                    vx: CGFloat.random(in: -22...22),
                    vy: CGFloat.random(in: -30...15),
                    radius: max(1.3, d.radius * 0.55)
                )
                glassDroplets.swapAt(idx, glassDroplets.count - 1)
                glassDroplets.removeLast()
            } else {
                idx += 1
            }
        }
    }

    private func spawnRaindrops(dt: CGFloat, preferences: SnowPreferences) {
        let widthFactor = Double(max(bounds.width, 600)) / 1000.0
        let maxCount = Int(Double(preferences.intensity.maxRaindropsPer1000Pt) * widthFactor)
        guard raindrops.count < maxCount else { return }

        rainSpawnAccumulator += preferences.intensity.raindropsPerSecondPer1000Pt * widthFactor * Double(dt)
        let toSpawn = min(22, Int(rainSpawnAccumulator))
        rainSpawnAccumulator -= Double(toSpawn)

        for _ in 0..<toSpawn {
            if raindrops.count >= maxCount { break }
            raindrops.append(Raindrop.spawn(
                screenWidth: bounds.width,
                spawnY: bounds.height + CGFloat.random(in: 8...48),
                wind: currentWind,
                intensity: preferences.intensity
            ))
        }
    }

    private func updateRaindrops(dt: CGFloat, preferences: SnowPreferences) {
        let windTargetBase = currentWind * 220.0
        let cursorPt = lastCursorPoint

        var idx = 0
        while idx < raindrops.count {
            var drop = raindrops[idx]
            let targetVx = windTargetBase * (0.45 + drop.depth * 0.95)
            drop.vx += (targetVx - drop.vx) * min(1.0, dt * 4.5)

            let prevY = drop.y
            drop.x += drop.vx * dt
            drop.y += drop.vy * dt

            // Cursor umbrella splash! Moving or hovering pointer gently deflects/splashes foreground raindrops
            if let cp = cursorPt, drop.depth > 0.45 {
                let dx = drop.x - cp.x
                let dy = drop.y - cp.y
                if dx * dx + dy * dy < 16 * 16 {
                    spawnRainSplash(
                        x: drop.x,
                        y: drop.y,
                        vx: dx * 9.0 + cursorVelocity.dx * 0.25 + CGFloat.random(in: -35...35),
                        vy: CGFloat.random(in: 45...120),
                        radius: CGFloat.random(in: 1.1...2.2)
                    )
                    raindrops.swapAt(idx, raindrops.count - 1)
                    raindrops.removeLast()
                    continue
                }
            }

            // Surface splash collision on windows, widgets, Stage Manager cards, Dock & screen bottom
            var hit = false
            for id in orderedSurfaceIDs.reversed() {
                guard let surface = surfaces[id] else { continue }
                if surface.isWindowBottom { continue }
                if (surface.isWindow || surface.isWidget) && drop.depth < 0.34 { continue }
                if surface.isStageManager && drop.depth < 0.38 { continue }
                guard drop.x >= surface.xMin && drop.x <= surface.xMax else { continue }
                if let bin = surface.binIndex(forWorldX: drop.x), !surface.visibleMask[bin] { continue }

                let ly = surface.ledgeY(atWorldX: drop.x)
                if prevY >= ly - 2 && drop.y <= ly {
                    // Let half the drops pass through stacked widgets & Stage Manager cards so lower cards also splash!
                    if (surface.isWidget || surface.isStageManager) && CGFloat.random(in: 0...1) > 0.52 {
                        continue
                    }

                    surface.wetness = min(1.0, surface.wetness + 0.022)

                    // Crown micro-splash droplets
                    let splashCount = drop.depth > 0.7 ? 3 : 2
                    for _ in 0..<splashCount {
                        spawnRainSplash(
                            x: drop.x + CGFloat.random(in: -2...2),
                            y: ly + 1,
                            vx: drop.vx * 0.15 + CGFloat.random(in: -75...75),
                            vy: CGFloat.random(in: 55...155) * (0.55 + drop.depth * 0.55),
                            radius: CGFloat.random(in: 1.0...2.2)
                        )
                    }
                    // Expanding translucent water ripple ring
                    if drop.depth > 0.45 && CGFloat.random(in: 0...1) < 0.60 {
                        spawnRainRipple(x: drop.x, y: ly + 1, maxRadius: CGFloat.random(in: 9...20) * (0.6 + drop.depth * 0.5))
                    }
                    // Local reflective glass glint flash
                    if drop.depth > 0.72 && CGFloat.random(in: 0...1) < 0.24 {
                        spawnGlassGlint(x: drop.x, y: ly + 1, radius: CGFloat.random(in: 6...14))
                    }
                    hit = true
                    break
                }
            }

            if hit || drop.y < -30 || drop.x < -480 || drop.x > bounds.width + 480 {
                raindrops.swapAt(idx, raindrops.count - 1)
                raindrops.removeLast()
            } else {
                raindrops[idx] = drop
                idx += 1
            }
        }
    }

    private func spawnGlassDroplets(dt: CGFloat, preferences: SnowPreferences) {
        // Don't spawn new beads while squeegee sweep is actively wiping
        guard wipeSweep == nil else { return }

        let spawnRate: Double
        switch preferences.intensity {
        case .light: spawnRate = 4.0
        case .medium: spawnRate = 8.5
        case .heavy: spawnRate = 14.0
        case .blizzard: spawnRate = 20.0
        }
        glassDropletSpawnAccum += spawnRate * Double(dt)
        let toSpawn = min(3, Int(glassDropletSpawnAccum))
        guard toSpawn > 0 else { return }
        glassDropletSpawnAccum -= Double(toSpawn)

        // Gather candidate glass quads (open windows, desktop widgets, 3D Stage Manager trapezoids)
        var candidates: [(surface: SnowSurface, quad: GlassQuad, weight: CGFloat)] = []
        var totalWeight: CGFloat = 0
        for id in orderedSurfaceIDs {
            guard let surface = surfaces[id], !surface.visibleGlassQuads.isEmpty else { continue }
            for q in surface.visibleGlassQuads {
                let area = q.approxArea
                guard area > 1800 else { continue }
                let w = sqrt(area) * (surface.isStageManager ? 0.65 : 1.0)
                candidates.append((surface, q, w))
                totalWeight += w
            }
        }
        guard totalWeight > 0 else { return }

        for _ in 0..<toSpawn {
            var pick = CGFloat.random(in: 0...totalWeight)
            var chosen = candidates[0]
            for c in candidates {
                pick -= c.weight
                if pick <= 0 {
                    chosen = c
                    break
                }
            }

            let surface = chosen.surface
            let quad = chosen.quad
            guard quad.width > 36 && quad.height > 36 else { continue }

            // Sample directly inside normalized (u, v) trapezoid coordinates with generous corner/icon-safe margin!
            let uMin: CGFloat = surface.isStageManager ? 0.14 : 0.04
            let uMax: CGFloat = surface.isStageManager ? 0.90 : 0.96
            let vMin: CGFloat = surface.isStageManager ? 0.14 : 0.06
            let vMax: CGFloat = surface.isStageManager ? 0.90 : 0.94

            let u: CGFloat
            let v: CGFloat
            if CGFloat.random(in: 0...1) < 0.56 {
                let band = Int.random(in: 0...2)
                if band == 0 {
                    u = CGFloat.random(in: uMin...uMax)
                    v = CGFloat.random(in: max(vMin, 0.68)...vMax)
                } else if band == 1 {
                    u = CGFloat.random(in: uMin...min(uMax, uMin + 0.22))
                    v = CGFloat.random(in: vMin...vMax)
                } else {
                    u = CGFloat.random(in: max(uMin, uMax - 0.22)...uMax)
                    v = CGFloat.random(in: vMin...vMax)
                }
            } else {
                u = CGFloat.random(in: uMin...uMax)
                v = CGFloat.random(in: vMin...vMax)
            }

            let worldPt = quad.point(u: u, v: v)
            let localX = worldPt.x - surface.rect.minX
            let localY = worldPt.y - surface.rect.minY

            // Proportional bead radius so droplets look crisp and delicate on both full windows and miniature Stage Manager cards!
            let newR: CGFloat
            let maxMergeR: CGFloat
            if surface.isStageManager {
                newR = CGFloat.random(in: 1.5...2.9)
                maxMergeR = 3.5
            } else if surface.isWidget {
                newR = CGFloat.random(in: 1.8...3.6)
                maxMergeR = 4.4
            } else {
                newR = CGFloat.random(in: 2.0...4.3)
                maxMergeR = 5.5
            }

            surface.wetness = min(1.0, surface.wetness + 0.025)

            // If close to an existing droplet on the same window, merge & swell it!
            var merged = false
            for i in 0..<glassDroplets.count where glassDroplets[i].surfaceID == surface.id && !glassDroplets[i].isFadingOut {
                let dx = glassDroplets[i].localX - localX
                let dy = glassDroplets[i].localY - localY
                if dx * dx + dy * dy < 15 * 15 {
                    let r1 = glassDroplets[i].radius
                    glassDroplets[i].radius = min(maxMergeR, sqrt(r1 * r1 + newR * newR * 0.52))
                    if glassDroplets[i].radius > maxMergeR * 0.78 && glassDroplets[i].vy == 0 {
                        glassDroplets[i].vy = -CGFloat.random(in: 22...52)
                    }
                    merged = true
                    break
                }
            }

            if !merged {
                if glassDroplets.count >= maxGlassDroplets {
                    glassDroplets.removeFirst()
                }
                let startTrickle = newR > maxMergeR * 0.72 && CGFloat.random(in: 0...1) < 0.35
                glassDroplets.append(GlassDroplet(
                    surfaceID: surface.id,
                    localX: localX,
                    localY: localY,
                    radius: newR,
                    vy: startTrickle ? -CGFloat.random(in: 16...38) : 0,
                    wobblePhase: CGFloat.random(in: 0...(2 * .pi)),
                    wobbleSpeed: CGFloat.random(in: 3.5...7.5),
                    trail: [],
                    fadeAlpha: 0.05,
                    isFadingOut: false
                ))
            }
        }
    }

    private func updateGlassDroplets(dt: CGFloat, isRain: Bool) {
        guard !glassDroplets.isEmpty else { return }

        var idx = 0
        while idx < glassDroplets.count {
            var d = glassDroplets[idx]
            guard let surface = surfaces[d.surfaceID] else {
                glassDroplets.swapAt(idx, glassDroplets.count - 1)
                glassDroplets.removeLast()
                continue
            }

            if !isRain {
                d.isFadingOut = true
            }

            if d.isFadingOut {
                d.fadeAlpha -= dt * 0.55
                d.radius = max(0.8, d.radius - dt * 0.45)
                if d.fadeAlpha <= 0.02 {
                    glassDroplets.swapAt(idx, glassDroplets.count - 1)
                    glassDroplets.removeLast()
                    continue
                }
            } else {
                d.fadeAlpha = min(1.0, d.fadeAlpha + dt * 3.8)
            }

            // Shaking/dragging a window briskly loosens clinging rain beads!
            let windowShake = surface.isWindow ? hypot(surface.ax, surface.ay) : 0
            let trickleThresh: CGFloat = surface.isStageManager ? 2.5 : (surface.isWidget ? 3.2 : 3.8)
            if d.vy == 0 {
                if (d.radius > trickleThresh && CGFloat.random(in: 0...1) < dt * (d.radius - trickleThresh + 0.3) * 0.65) ||
                    (windowShake > 1800 && CGFloat.random(in: 0...1) < dt * 8.0) {
                    d.vy = -CGFloat.random(in: 22...50)
                }
            } else {
                // Organic gravity-driven trickle with subtle stick-slip & horizontal wobble
                d.wobblePhase += d.wobbleSpeed * dt
                let accelY: CGFloat = -(38.0 + d.radius * 11.0)
                d.vy = max(-155.0, d.vy + accelY * dt)
                // Gentle wind & sinusoidal wobble along window glass
                let vxWobble = sin(d.wobblePhase) * 12.0 + currentWind * 9.0
                d.localX += vxWobble * dt
                d.localY += d.vy * dt

                // Append glossy wet trail point behind moving bead
                let curPt = CGPoint(x: d.localX, y: d.localY)
                if let last = d.trail.last {
                    if hypot(curPt.x - last.x, curPt.y - last.y) >= 6.5 {
                        d.trail.append(curPt)
                        if d.trail.count > 12 { d.trail.removeFirst() }
                    }
                } else {
                    d.trail.append(curPt)
                }

                // Slightly lose micro-film into the trail; small droplets eventually stick again
                let minR: CGFloat = surface.isStageManager ? 1.4 : 1.9
                d.radius = max(minR, d.radius - dt * 0.08)
                if d.radius < minR + 0.55 && CGFloat.random(in: 0...1) < dt * 1.4 {
                    d.vy *= 0.25
                    if abs(d.vy) < 8 { d.vy = 0 }
                }
            }

            let worldPt = CGPoint(x: surface.rect.minX + d.localX, y: surface.rect.minY + d.localY)

            // Reached bottom of glass quad or moved into an occluded zone -> drip off cleanly!
            if !surface.isPointInVisibleGlass(worldPt, margin: d.radius + 3.0) {
                if d.vy < -10 {
                    spawnRainSplash(
                        x: worldPt.x,
                        y: worldPt.y,
                        vx: CGFloat.random(in: -14...14) + surface.vx * 0.12,
                        vy: min(-20, d.vy * 0.45),
                        radius: max(1.2, d.radius * 0.48)
                    )
                }
                glassDroplets.swapAt(idx, glassDroplets.count - 1)
                glassDroplets.removeLast()
                continue
            }

            glassDroplets[idx] = d
            idx += 1
        }

        // Merge trickling droplets with any smaller bead they run into!
        if glassDroplets.count >= 2 {
            var removeIndices = Set<Int>()
            for i in 0..<glassDroplets.count {
                if removeIndices.contains(i) || glassDroplets[i].vy == 0 { continue }
                let a = glassDroplets[i]
                let surf = surfaces[a.surfaceID]
                let capR: CGFloat = (surf?.isStageManager == true) ? 3.6 : ((surf?.isWidget == true) ? 4.5 : 5.6)
                for j in 0..<glassDroplets.count where j != i && !removeIndices.contains(j) {
                    let b = glassDroplets[j]
                    guard a.surfaceID == b.surfaceID else { continue }
                    let dx = a.localX - b.localX
                    let dy = a.localY - b.localY
                    let reach = (a.radius + b.radius) * 1.12
                    if dx * dx + dy * dy <= reach * reach {
                        glassDroplets[i].radius = min(capR, sqrt(a.radius * a.radius + b.radius * b.radius * 0.58))
                        glassDroplets[i].vy = max(-165, min(a.vy, b.vy) - 16)
                        removeIndices.insert(j)
                    }
                }
            }
            if !removeIndices.isEmpty {
                for i in removeIndices.sorted(by: >) {
                    glassDroplets.remove(at: i)
                }
            }
        }
    }

    private func spawnGlassGlint(x: CGFloat, y: CGFloat, radius: CGFloat) {
        if glassGlints.count >= maxGlassGlints {
            glassGlints.removeFirst()
        }
        let life = CGFloat.random(in: 0.18...0.34)
        glassGlints.append(GlassGlint(x: x, y: y, radius: radius, life: life, maxLife: life))
    }

    private func updateGlassGlints(dt: CGFloat) {
        var idx = 0
        while idx < glassGlints.count {
            var g = glassGlints[idx]
            g.life -= dt
            if g.life <= 0 {
                glassGlints.swapAt(idx, glassGlints.count - 1)
                glassGlints.removeLast()
            } else {
                glassGlints[idx] = g
                idx += 1
            }
        }
    }

    private func updateWipeSweep(dt: CGFloat) {
        guard var sweep = wipeSweep else { return }
        sweep.prevY = sweep.y
        sweep.y -= sweep.speed * dt

        // Wipe every glass droplet above the sweeping squeegee bar!
        var dIdx = 0
        while dIdx < glassDroplets.count {
            let d = glassDroplets[dIdx]
            let wy = (surfaces[d.surfaceID]?.rect.minY ?? 0) + d.localY
            if wy >= sweep.y {
                let wx = (surfaces[d.surfaceID]?.rect.minX ?? 0) + d.localX
                spawnGlassGlint(x: wx, y: wy, radius: d.radius * 2.4)
                glassDroplets.swapAt(dIdx, glassDroplets.count - 1)
                glassDroplets.removeLast()
            } else {
                dIdx += 1
            }
        }

        // Wipe wetness and snow from every surface crossed by the squeegee!
        for surface in surfaces.values {
            let surfTop = max(surface.yLeft, surface.yRight)
            if surfTop >= sweep.y || (surface.id == .screenBottom && sweep.y <= 16) {
                if surface.wetness > 0.05 {
                    surface.clearWater()
                }
                if surface.hasVisibleSnow {
                    surface.clear()
                }
            }
        }

        // Clean ripples & splashes passed by the wiper
        rainRipples.removeAll { $0.y >= sweep.y }
        rainSplashes.removeAll { $0.y >= sweep.y }

        if sweep.y < -36 {
            for surface in surfaces.values {
                surface.clearWater()
            }
            glassDroplets.removeAll()
            rainRipples.removeAll()
            wipeSweep = nil
        } else {
            wipeSweep = sweep
        }
    }

    private func spawnRainSplash(x: CGFloat, y: CGFloat, vx: CGFloat, vy: CGFloat, radius: CGFloat) {
        if rainSplashes.count >= maxRainSplashes {
            rainSplashes.removeFirst()
        }
        let life = CGFloat.random(in: 0.22...0.48)
        rainSplashes.append(RainSplashDrop(
            x: x, y: y, vx: vx, vy: vy, radius: radius, life: life, maxLife: life
        ))
    }

    private func spawnRainRipple(x: CGFloat, y: CGFloat, maxRadius: CGFloat) {
        if rainRipples.count >= maxRainRipples {
            rainRipples.removeFirst()
        }
        let life = CGFloat.random(in: 0.28...0.52)
        rainRipples.append(RainRipple(
            x: x, y: y, radius: 2.0, maxRadius: maxRadius, life: life, maxLife: life
        ))
    }

    private func updateRainSplashesAndRipples(dt: CGFloat) {
        var sIdx = 0
        while sIdx < rainSplashes.count {
            var s = rainSplashes[sIdx]
            s.life -= dt
            s.vy += gravity * 0.95 * dt
            s.x += s.vx * dt
            s.y += s.vy * dt
            if s.life <= 0 || s.y < -15 {
                rainSplashes.swapAt(sIdx, rainSplashes.count - 1)
                rainSplashes.removeLast()
            } else {
                rainSplashes[sIdx] = s
                sIdx += 1
            }
        }

        var rIdx = 0
        while rIdx < rainRipples.count {
            var r = rainRipples[rIdx]
            r.life -= dt
            r.radius = 2.0 + (r.maxRadius - 2.0) * r.progress
            if r.life <= 0 {
                rainRipples.swapAt(rIdx, rainRipples.count - 1)
                rainRipples.removeLast()
            } else {
                rainRipples[rIdx] = r
                rIdx += 1
            }
        }
    }

    private func updateLightningScheduler(dt: CGFloat, preferences: SnowPreferences) {
        guard preferences.lightningEnabled else { return }
        // Only trigger natural lightning in medium/heavy/storm rain (or very rare in drizzle)
        let rateScale: Double
        switch preferences.intensity {
        case .light: rateScale = 0.22
        case .medium: rateScale = 0.55
        case .heavy: rateScale = 1.0
        case .blizzard: rateScale = 1.85
        }
        lightningTimer -= Double(dt) * rateScale
        if lightningTimer <= 0 {
            triggerLightning()
            lightningTimer = Double.random(in: 9.0...19.0)
        }
    }

    private func updateActiveLightning(dt: CGFloat) {
        guard var bolt = activeLightning else { return }
        bolt.life -= dt
        if bolt.life <= 0 {
            activeLightning = nil
        } else {
            activeLightning = bolt
        }
    }

    // MARK: - Burst Particles, Sparkles & Falling Accessories

    private func spawnBurst(
        x: CGFloat,
        y: CGFloat,
        vx: CGFloat,
        vy: CGFloat,
        radius: CGFloat,
        life: CGFloat,
        canDeposit: Bool
    ) {
        if currentMaxBurstParticles < Int.max && burstParticles.count >= currentMaxBurstParticles {
            burstParticles.removeFirst()
        }
        burstParticles.append(BurstParticle(
            x: x,
            y: y,
            vx: vx,
            vy: vy,
            radius: radius,
            life: life,
            maxLife: life,
            canDeposit: canDeposit
        ))
    }

    private func spawnCelebrationSparkles(at point: CGPoint, count: Int) {
        for i in 0..<count {
            let angle = (CGFloat(i) / CGFloat(max(1, count))) * 2 * .pi + CGFloat.random(in: -0.25...0.25)
            let speed = CGFloat.random(in: 45...135)
            sparkles.append(SparkleParticle(
                x: point.x,
                y: point.y,
                vx: cos(angle) * speed,
                vy: sin(angle) * speed + 35,
                size: CGFloat.random(in: 4.5...9.5),
                life: CGFloat.random(in: 0.55...0.95),
                maxLife: 0.95,
                rotation: CGFloat.random(in: 0...(.pi)),
                hueWarm: i % 3 == 0
            ))
        }
    }

    private func updateBurstParticles(dt: CGFloat, preferences: SnowPreferences) {
        var idx = 0
        while idx < burstParticles.count {
            var p = burstParticles[idx]
            p.life -= dt
            p.vy += gravity * 0.58 * dt
            p.vx += currentWind * 40.0 * dt
            p.vx *= pow(0.35, dt)

            let prevY = p.y
            p.x += p.vx * dt
            p.y += p.vy * dt

            var settled = false
            if p.canDeposit && p.vy < 0 && !preferences.isMelting {
                for id in orderedSurfaceIDs.reversed() {
                    guard let surface = surfaces[id] else { continue }
                    guard p.x >= surface.xMin && p.x <= surface.xMax else { continue }
                    let topY = surface.surfaceTopY(atWorldX: p.x)
                    if prevY >= topY - 4 && p.y <= topY {
                        let maxDepth: CGFloat
                        if surface.isStageManager {
                            maxDepth = min(16.0, preferences.maxSnowDepth.maxWindowDepth * 0.68)
                        } else if surface.isWidget {
                            maxDepth = min(13.0, preferences.maxSnowDepth.maxWindowDepth * 0.58)
                        } else if surface.isWindowBottom {
                            maxDepth = min(22.0, preferences.maxSnowDepth.maxWindowDepth * 0.68)
                        } else if surface.isWindow {
                            maxDepth = preferences.maxSnowDepth.maxWindowDepth
                        } else {
                            maxDepth = preferences.maxSnowDepth.maxBottomDepth
                        }
                        _ = surface.deposit(atWorldX: p.x, amount: p.radius * 0.42, maxDepth: maxDepth)
                        settled = true
                        break
                    }
                }
            }

            if settled || p.life <= 0 || p.y < -15 {
                burstParticles.swapAt(idx, burstParticles.count - 1)
                burstParticles.removeLast()
            } else {
                burstParticles[idx] = p
                idx += 1
            }
        }
    }

    private func updateSparkles(dt: CGFloat) {
        var idx = 0
        while idx < sparkles.count {
            var s = sparkles[idx]
            s.life -= dt
            s.x += s.vx * dt
            s.y += s.vy * dt
            s.vx *= pow(0.15, dt)
            s.vy *= pow(0.15, dt)
            s.rotation += dt * 2.8
            if s.life <= 0 {
                sparkles.swapAt(idx, sparkles.count - 1)
                sparkles.removeLast()
            } else {
                sparkles[idx] = s
                idx += 1
            }
        }
    }

    private func updateFallingAccessories(dt: CGFloat) {
        var idx = 0
        while idx < fallingAccessories.count {
            var a = fallingAccessories[idx]
            a.life -= dt
            a.vy += gravity * 0.65 * dt
            a.x += a.vx * dt
            a.y += a.vy * dt
            a.angle += a.angularVel * dt
            if a.life <= 0 || a.y < -40 {
                fallingAccessories.swapAt(idx, fallingAccessories.count - 1)
                fallingAccessories.removeLast()
            } else {
                fallingAccessories[idx] = a
                idx += 1
            }
        }
    }

    // MARK: - User Utility Actions

    func summonSnowball() {
        guard snowballs.count < maxSnowballs else { return }
        let spawnX = bounds.width * CGFloat.random(in: 0.25...0.75)
        let spawnY = bounds.height * CGFloat.random(in: 0.58...0.76)
        let radius = CGFloat.random(in: 14...24)
        let ball = Snowball(
            x: spawnX,
            y: spawnY,
            radius: radius,
            vx: CGFloat.random(in: -70...70),
            vy: 40
        )
        snowballs.append(ball)
        audioDelegate?.playPop()
        spawnCelebrationSparkles(at: CGPoint(x: spawnX, y: spawnY), count: 6)
    }

    func clearAllSnow() {
        for surface in surfaces.values {
            surface.clear()
        }
        snowballs.removeAll()
        snowmen.removeAll()
        snowplows.removeAll()
        rainSplashes.removeAll()
        rainRipples.removeAll()
        glassDroplets.removeAll()
        glassGlints.removeAll()
        wipeSweep = nil
        burstParticles.removeAll()
        fallingAccessories.removeAll()
        grabbedTarget = nil
        hoveredTarget = nil
        snapPreview = nil
    }

    private func shrinkEntitiesForMelt(dt: CGFloat) {
        var bIdx = 0
        while bIdx < snowballs.count {
            snowballs[bIdx].radius -= dt * 8.0
            if snowballs[bIdx].radius < 4.5 {
                snowballs.remove(at: bIdx)
            } else {
                bIdx += 1
            }
        }

        var mIdx = 0
        while mIdx < snowmen.count {
            snowmen[mIdx].popScale -= dt * 0.45
            if snowmen[mIdx].popScale < 0.15 {
                snowmen.remove(at: mIdx)
            } else {
                mIdx += 1
            }
        }
    }
}
