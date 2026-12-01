import CoreGraphics
import Foundation

enum InteractiveTarget: Equatable {
    case snowball(UUID)
    case snowman(UUID)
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
    var burstParticles: [BurstParticle] = []
    var sparkles: [SparkleParticle] = []
    var fallingAccessories: [FallingAccessory] = []

    var snowballs: [Snowball] = []
    var snowmen: [Snowman] = []

    // Interactive pointer state
    var hoveredTarget: InteractiveTarget?
    var grabbedTarget: InteractiveTarget?
    var snapPreview: SnapPreview?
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
    private var crunchSoundCooldown: TimeInterval = 0
    private(set) var currentWind: CGFloat = 0

    private let gravity: CGFloat = -780.0
    private let maxSnowballs = 24
    private let maxSnowmen = 10
    private let maxBurstParticles = 280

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
        for (id, surface) in surfaces where !surface.isWindow {
            let count = surface.binCount
            guard count > 6 else { continue }
            for i in 0..<count where surface.visibleMask[i] {
                let wave = sin(CGFloat(i) * 0.14) * 3.5 + cos(CGFloat(i) * 0.06) * 2.5
                let baseDepth: CGFloat = (id == .dock) ? 9.5 : 13.5
                let edgeDist = min(i, count - 1 - i)
                let edgeScale: CGFloat = (id == .dock) ? min(1.0, CGFloat(edgeDist + 1) / 5.0) : 1.0
                surface.heights[i] = max(surface.heights[i], (baseDepth + wave) * edgeScale)
            }
        }
    }

    // MARK: - Window & Ledge Sync

    func syncSurfaces(with ledges: [TrackedLedge], dt: CGFloat, preferences: SnowPreferences) {
        let isFirstSync = surfaces.isEmpty
        var activeIDs = Set<SurfaceID>()
        var nextOrder: [SurfaceID] = []

        for ledge in ledges {
            activeIDs.insert(ledge.id)
            nextOrder.append(ledge.id)
            let maxDepth = ledge.isWindow
                ? preferences.maxSnowDepth.maxWindowDepth
                : preferences.maxSnowDepth.maxBottomDepth

            if let existing = surfaces[ledge.id] {
                let prevX = existing.xMin
                let prevY = existing.y
                let shed = existing.sync(with: ledge, dt: dt, maxDepth: maxDepth)

                // Move snowballs & snowmen riding on this moving window!
                let dx = existing.xMin - prevX
                let dy = existing.y - prevY
                if ledge.isWindow && (abs(dx) > 0.01 || abs(dy) > 0.01) {
                    applyWindowMotionToEntities(surface: existing, dx: dx, dy: dy, dt: dt)
                }

                for p in shed {
                    spawnBurst(x: p.x, y: p.y, vx: p.vx, vy: p.vy, radius: p.size, life: CGFloat.random(in: 2.2...3.4), canDeposit: true)
                }
            } else {
                surfaces[ledge.id] = SnowSurface(ledge: ledge)
            }
        }

        // Handle closed or minimized windows: let their snow fall down into snow particles!
        for (id, removedSurface) in surfaces where !activeIDs.contains(id) {
            if removedSurface.isWindow && removedSurface.hasVisibleSnow {
                let step = max(1, removedSurface.binCount / 22)
                for i in stride(from: 0, to: removedSurface.binCount, by: step) {
                    let h = removedSurface.heights[i]
                    if h > 1.5 {
                        spawnBurst(
                            x: removedSurface.worldX(forBin: i),
                            y: removedSurface.y + h * 0.5,
                            vx: CGFloat.random(in: -30...30),
                            vy: CGFloat.random(in: -20...35),
                            radius: min(6.0, max(2.2, h * 0.35)),
                            life: CGFloat.random(in: 1.2...2.2),
                            canDeposit: true
                        )
                    }
                }
            }
            // Detach any snowballs / snowmen standing on the disappeared window so they fall gracefully
            for ball in snowballs where ball.attachedSurfaceID == id {
                ball.attachedSurfaceID = nil
                ball.isGrounded = false
            }
            for man in snowmen where man.attachedSurfaceID == id {
                man.attachedSurfaceID = nil
                man.isGrounded = false
            }
            surfaces.removeValue(forKey: id)
        }

        orderedSurfaceIDs = nextOrder
        if isFirstSync {
            seedWelcomeDusting()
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
        crunchSoundCooldown = max(0, crunchSoundCooldown - Double(dt))

        // Natural gust modulation around configured wind strength
        let baseWind = CGFloat(preferences.windStrength)
        let gust = sin(CGFloat(simTime) * 0.47) * 0.14 + sin(CGFloat(simTime) * 1.31) * 0.06
        currentWind = baseWind + gust

        // Update passive cursor tracking & snow sweeping
        updateCursorState(
            cursorLocalPoint: cursorLocalPoint,
            dt: dt,
            preferences: preferences,
            optionPressed: optionPressed
        )

        // Step falling snowflakes
        if !preferences.isMelting {
            spawnSnowflakes(dt: dt, preferences: preferences)
        }
        updateSnowflakes(dt: dt, preferences: preferences)

        // Relax snowdrift heightfields (and melt if melting mode active)
        for surface in surfaces.values {
            surface.relax(dt: dt)
            if preferences.isMelting {
                surface.melt(rate: 22.0, dt: dt)
            }
        }

        if preferences.isMelting {
            shrinkEntitiesForMelt(dt: dt)
            let anySnowLeft = surfaces.values.contains { $0.hasVisibleSnow }
                || !snowballs.isEmpty
                || !snowmen.isEmpty
            if !anySnowLeft {
                preferences.isMelting = false
            }
        }

        // Step snowballs, snowmen, collisions, burst particles, sparkles, accessories
        updateSnowballs(dt: dt, preferences: preferences)
        updateSnowmen(dt: dt)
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
                    if surface.isWindow && f.depth < 0.32 { continue }
                    guard f.x >= surface.xMin && f.x <= surface.xMax else { continue }
                    let topY = surface.surfaceTopY(atWorldX: f.x)
                    if prevY >= topY - 3 && f.y <= topY {
                        let maxDepth = surface.isWindow
                            ? preferences.maxSnowDepth.maxWindowDepth
                            : preferences.maxSnowDepth.maxBottomDepth
                        let amount = (0.34 + f.radius * 0.14) * accumScale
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
        }

        // Decay sweep accumulator slowly over time
        cursorSweepMass = max(0, cursorSweepMass - dt * 11.0)

        // When dragging a grabbed snowball/snowman, skip passive pushing
        if grabbedTarget != nil { return }

        let speed = hypot(cursorVelocity.dx, cursorVelocity.dy)
        guard speed > 36 else { return }

        // 1. Gently nudge resting snowballs & wobble snowmen when cursor brushes past them!
        if !isOptionScoopDragging {
            for ball in snowballs where !ball.isGrabbed {
                let dx = ball.x - pt.x
                let dy = ball.y - pt.y
                let dist = hypot(dx, dy)
                let touchR = ball.radius + 14
                if dist < touchR && dist > 0.1 {
                    let pushStrength = min(1.0, (touchR - dist) / touchR)
                    ball.vx += cursorVelocity.dx * pushStrength * 0.34
                    if cursorVelocity.dy > 40 {
                        ball.vy += min(180, cursorVelocity.dy * pushStrength * 0.18)
                    }
                    ball.vx = max(-520, min(520, ball.vx))
                }
            }

            for man in snowmen where !man.isGrabbed {
                if man.contains(point: pt, extraMargin: 4) {
                    man.wobbleVel += max(-4.0, min(4.0, cursorVelocity.dx * 0.006)) * dt * 28.0
                }
            }
        }

        // 2. Sweep & push accumulated snowdrifts along surfaces!
        var totalSwept: CGFloat = 0
        var touchedSurface: SnowSurface?
        let pushRadius: CGFloat = (isOptionScoopDragging || optionPressed || preferences.isPlayMode) ? 28.0 : 21.0

        for surface in surfaces.values {
            let maxDepth = surface.isWindow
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

            // Track consistent horizontal sweep direction to organically roll a snowball!
            let dir: CGFloat = cursorVelocity.dx >= 0 ? 1 : -1
            if abs(cursorVelocity.dx) > 55 {
                if cursorSweepDirection != 0 && cursorSweepDirection != dir {
                    cursorSweepMass *= 0.45
                }
                cursorSweepDirection = dir
                cursorSweepMass += totalSwept * (isOptionScoopDragging ? 1.85 : 1.0)
            }

            // Threshold to roll a brand-new snowball out of the snowdrift!
            let spawnThreshold: CGFloat = isOptionScoopDragging ? 12.0 : 24.0
            let minInterval: TimeInterval = isOptionScoopDragging ? 0.35 : 0.85
            if cursorSweepMass >= spawnThreshold &&
                (simTime - lastSnowballSpawnTime) >= minInterval &&
                snowballs.count < maxSnowballs {
                // Avoid spawning directly on top of an already-rolling nearby snowball
                let hasNearbyBall = snowballs.contains { hypot($0.x - pt.x, $0.y - pt.y) < $0.radius + 26 }
                if !hasNearbyBall {
                    let initialRadius: CGFloat = isOptionScoopDragging ? 12.5 : 11.0
                    let spawnX = pt.x + dir * 10
                    let surfaceY = surface.surfaceTopY(atWorldX: spawnX)
                    let rollVX = max(-300, min(300, cursorVelocity.dx * 0.52))
                    let ball = Snowball(
                        x: spawnX,
                        y: surfaceY + initialRadius * 0.85,
                        radius: initialRadius,
                        vx: rollVX,
                        vy: 35
                    )
                    ball.attachedSurfaceID = surface.id
                    ball.isGrounded = true
                    ball.triggerSquash(0.14)
                    snowballs.append(ball)

                    cursorSweepMass = 0
                    lastSnowballSpawnTime = simTime
                    audioDelegate?.playPop()

                    for _ in 0..<6 {
                        spawnBurst(
                            x: spawnX,
                            y: surfaceY + 4,
                            vx: rollVX * 0.35 + CGFloat.random(in: -55...55),
                            vy: CGFloat.random(in: 30...95),
                            radius: CGFloat.random(in: 2.0...4.2),
                            life: CGFloat.random(in: 0.4...0.8),
                            canDeposit: false
                        )
                    }
                }
            }
        }
    }

    // MARK: - Pointer Hit Testing & Grab/Drag/Throw/Right-Click

    func interactiveTarget(at point: CGPoint) -> InteractiveTarget? {
        // Check snowballs topmost first
        for ball in snowballs.reversed() {
            if ball.contains(point: point, extraMargin: 7) {
                return .snowball(ball.id)
            }
        }
        for man in snowmen.reversed() {
            if man.contains(point: point, extraMargin: 6) {
                return .snowman(man.id)
            }
        }
        return nil
    }

    func isPointNearSnow(at point: CGPoint, margin: CGFloat = 26) -> Bool {
        for surface in surfaces.values {
            guard point.x >= surface.xMin - margin && point.x <= surface.xMax + margin else { continue }
            let h = surface.heightAt(worldX: max(surface.xMin, min(surface.xMax, point.x)))
            if h > 1.5 && point.y >= surface.y - 12 && point.y <= surface.y + h + margin {
                return true
            }
        }
        return false
    }

    func handleMouseDown(at point: CGPoint, optionPressed: Bool, playMode: Bool) -> Bool {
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
            }
            return true
        }

        // Option-click or Play Mode click on snow -> actively scoop/roll snow!
        if optionPressed || playMode {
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
            let targetX = point.x + dragOffset.dx
            let targetY = point.y + dragOffset.dy
            ball.x = max(ball.radius, min(bounds.width - ball.radius, targetX))
            ball.y = max(ball.radius, min(bounds.height - ball.radius, targetY))
            ball.rotation -= dragVelocity.dx * 0.002

            // Allow rolling along snow while dragging close to a snow surface!
            for surface in surfaces.values {
                guard ball.x >= surface.xMin && ball.x <= surface.xMax else { continue }
                let topY = surface.surfaceTopY(atWorldX: ball.x)
                if abs((ball.y - ball.radius) - topY) < 12 && abs(dragVelocity.dx) > 40 {
                    let scooped = surface.scoop(atWorldX: ball.x, radius: ball.radius * 0.72, strength: 0.24)
                    if scooped > 0.1 {
                        ball.grow(byMass: scooped)
                        if crunchSoundCooldown <= 0 {
                            audioDelegate?.playSnowCrunch(intensity: 0.45)
                            crunchSoundCooldown = 0.13
                        }
                    }
                }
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
        }

        snapPreview = nil
    }

    func handleRightMouseDown(at point: CGPoint) -> Bool {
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

            let prevBottom = ball.y - ball.radius
            ball.x += ball.vx * dt
            ball.y += ball.vy * dt

            // Screen side bounds bounce
            if ball.x - ball.radius < 0 {
                ball.x = ball.radius
                ball.vx = abs(ball.vx) * 0.52
                ball.triggerSquash(0.08)
            } else if ball.x + ball.radius > bounds.width {
                ball.x = bounds.width - ball.radius
                ball.vx = -abs(ball.vx) * 0.52
                ball.triggerSquash(0.08)
            }
            if ball.y + ball.radius > bounds.height {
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

                let topY = surface.surfaceTopY(atWorldX: ball.x)
                let newBottom = ball.y - ball.radius

                // Land if descending onto surface or staying stuck to current surface
                let wasOnThisSurface = (ball.attachedSurfaceID == id)
                if (ball.vy <= 0 && prevBottom >= topY - 12 && newBottom <= topY + 3) ||
                    (wasOnThisSurface && newBottom <= topY + 8 && ball.vy <= 25) {
                    if topY > bestSurfaceY {
                        bestSurfaceY = topY
                        landedSurface = surface
                    }
                }
            }

            if let surface = landedSurface {
                let impactSpeed = abs(ball.vy)
                let wasAirborne = !ball.isGrounded

                ball.y = bestSurfaceY + ball.radius * 0.88 // cozy slight sink into soft snow
                ball.attachedSurfaceID = surface.id
                ball.isGrounded = true

                if wasAirborne && impactSpeed > 180 {
                    // Bounce gently in snow & kick up landing puff!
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

                // Slope rolling acceleration!
                let leftH = surface.heightAt(worldX: max(surface.xMin, ball.x - 10))
                let rightH = surface.heightAt(worldX: min(surface.xMax, ball.x + 10))
                let slope = (rightH - leftH) / 20.0
                ball.vx -= slope * 210.0 * dt

                // Rolling friction
                ball.vx *= pow(0.22, dt)
                if abs(ball.vx) < 4 { ball.vx = 0 }

                // Spin rotation & grow by picking up snow as it rolls!
                let rollDist = abs(ball.vx * dt)
                ball.rotation -= (ball.vx * dt) / max(ball.radius, 6.0)

                if rollDist > 0.35 && abs(ball.vx) > 22 {
                    let scooped = surface.scoop(
                        atWorldX: ball.x,
                        radius: ball.radius * 0.78,
                        strength: min(0.32, rollDist * 0.045)
                    )
                    if scooped > 0.08 {
                        ball.grow(byMass: scooped)
                        if crunchSoundCooldown <= 0 && abs(ball.vx) > 55 {
                            audioDelegate?.playSnowCrunch(intensity: Float(min(0.75, abs(ball.vx) / 360.0)))
                            crunchSoundCooldown = 0.16
                        }
                        if CGFloat.random(in: 0...1) < 0.38 {
                            spawnBurst(
                                x: ball.x - (ball.vx > 0 ? ball.radius * 0.6 : -ball.radius * 0.6),
                                y: bestSurfaceY + 2,
                                vx: -ball.vx * 0.18 + CGFloat.random(in: -25...25),
                                vy: CGFloat.random(in: 18...55),
                                radius: CGFloat.random(in: 1.8...3.5),
                                life: CGFloat.random(in: 0.3...0.65),
                                canDeposit: false
                            )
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

    // MARK: - Snowball Collisions, Breaking, & Snowman Assembly

    private func findSnapCandidate(for dragged: Snowball) -> SnapPreview? {
        // 1. Check snapping onto a 2-tier snowman to make a classic 3-tier snowman!
        for man in snowmen where man.tierCount == 2 && !man.isGrabbed {
            let snapPt = man.topSnapPoint()
            let dist = hypot(dragged.x - snapPt.x, dragged.y - snapPt.y)
            let maxDist = man.headTier.radius + dragged.radius + 26
            if dist <= maxDist && dragged.radius <= man.headTier.radius * 1.25 {
                return SnapPreview(center: snapPt, radius: dragged.radius, isUpgradeToThreeTier: true)
            }
        }

        // 2. Check snapping onto another resting snowball to form a 2-tier snowman!
        var bestPreview: SnapPreview?
        var bestDist: CGFloat = .greatestFiniteMagnitude
        for other in snowballs where other.id != dragged.id && !other.isGrabbed {
            let expectedY = other.y + (other.radius + dragged.radius) * 0.78
            let dist = hypot(dragged.x - other.x, dragged.y - expectedY)
            let maxDist = other.radius + dragged.radius + 24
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

        // 1. Upgrade existing 2-tier snowman -> 3-tier snowman
        for man in snowmen where man.tierCount == 2 && !man.isGrabbed {
            let snapPt = man.topSnapPoint()
            let dist = hypot(ball.x - snapPt.x, ball.y - snapPt.y)
            if dist <= man.headTier.radius + ball.radius + 26 && ball.radius <= man.headTier.radius * 1.25 {
                snowballs.remove(at: ballIndex)
                man.addThirdTier(headRadius: ball.radius)
                audioDelegate?.playSnowmanChime()
                spawnCelebrationSparkles(at: CGPoint(x: man.x, y: man.y + man.totalHeight * 0.78), count: 16)
                return true
            }
        }

        // 2. Stack two snowballs -> brand new 2-tier snowman!
        guard snowmen.count < maxSnowmen else { return false }
        var candidateIdx: Int?
        var bestDist: CGFloat = .greatestFiniteMagnitude
        for (idx, other) in snowballs.enumerated() where idx != ballIndex && !other.isGrabbed {
            let expectedY = other.y + (other.radius + ball.radius) * 0.78
            let dist = hypot(ball.x - other.x, ball.y - expectedY)
            if dist <= other.radius + ball.radius + 24 && dist < bestDist {
                bestDist = dist
                candidateIdx = idx
            }
        }

        if let otherIdx = candidateIdx {
            let other = snowballs[otherIdx]
            let baseBall = other.y <= ball.y ? other : ball
            let topBall = other.y <= ball.y ? ball : other

            let radii = [max(baseBall.radius, topBall.radius), min(baseBall.radius, topBall.radius)]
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

                    // Gentle vertical landing on top of another resting snowball -> Auto-build snowman!
                    let verticalStack = abs(dy) > abs(dx) * 0.85
                    if verticalStack && relSpeed < 220 && a.mergeCooldown <= 0 && b.mergeCooldown <= 0 &&
                        (snowmen.count + newlyCreatedSnowmen.count) < maxSnowmen {
                        let lower = a.y < b.y ? a : b
                        let upper = a.y < b.y ? b : a
                        if lower.isGrounded {
                            ballsToRemove.insert(a.id)
                            ballsToRemove.insert(b.id)
                            let man = Snowman(
                                x: lower.x,
                                y: lower.y - lower.radius * 0.9,
                                tierRadii: [max(lower.radius, upper.radius), min(lower.radius, upper.radius)],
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

                // Check gentle drop onto head of 2-tier snowman -> upgrade to 3-tier!
                if man.tierCount == 2 && speed < 230 && ball.mergeCooldown <= 0 {
                    let topPt = man.topSnapPoint()
                    if hypot(ball.x - topPt.x, ball.y - topPt.y) < man.headTier.radius + ball.radius + 10 &&
                        ball.y > man.y + man.headTier.centerOffsetY &&
                        ball.radius <= man.headTier.radius * 1.25 {
                        ballsToRemove.insert(ball.id)
                        man.addThirdTier(headRadius: ball.radius)
                        audioDelegate?.playSnowmanChime()
                        spawnCelebrationSparkles(at: CGPoint(x: man.x, y: man.y + man.totalHeight * 0.78), count: 16)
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
        if burstParticles.count >= maxBurstParticles {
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
                        let maxDepth = surface.isWindow
                            ? preferences.maxSnowDepth.maxWindowDepth
                            : preferences.maxSnowDepth.maxBottomDepth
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
