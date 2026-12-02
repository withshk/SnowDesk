import CoreGraphics
import Foundation

/// A single horizontal or tilted accumulation surface (screen bottom, Dock, desktop widget, Stage Manager card, or open window).
/// Uses dual-buffer height smoothing (`targetHeights` -> `heights`) for organic, buttery-soft snow growth,
/// plus instant carving/pushing and inertial trailing-edge snow cascade when dragging windows.
final class SnowSurface {
    static let binWidth: CGFloat = 5.0

    let id: SurfaceID
    let isWindow: Bool
    let isWindowBottom: Bool
    let isWidget: Bool
    let isStageManager: Bool

    var xMin: CGFloat
    var xMax: CGFloat
    var yLeft: CGFloat
    var yRight: CGFloat
    var y: CGFloat { (yLeft + yRight) * 0.5 }
    var rect: CGRect
    var topClearance: CGFloat
    /// Unoccluded convex glass quads (axis-aligned for windows/widgets, exact 3D trapezoid for Stage Manager cards)
    var visibleGlassQuads: [GlassQuad]

    /// Ledge slope dy/dx: negative = slopes DOWN to right (↘), positive = slopes DOWN to left (↙)
    var slope: CGFloat {
        (yRight - yLeft) / max(1.0, xMax - xMin)
    }

    // Smoothed velocity and acceleration for window drag/shake physics
    var vx: CGFloat = 0
    var vy: CGFloat = 0
    var ax: CGFloat = 0
    var ay: CGFloat = 0

    /// Relative sliding velocity of the snow sheet on top of a moving window (pt/s in window-local X)
    var snowSlipVel: CGFloat = 0
    /// Surface water wetness (0...1) built up during Rain mode for glossy window reflections & edge wet sheen
    var wetness: CGFloat = 0
    private var spillAccumLeft: CGFloat = 0
    private var spillAccumRight: CGFloat = 0
    private var slopeSpillAccum: CGFloat = 0
    private var bottomEdgeSpillLeft: CGFloat = 0
    private var bottomEdgeSpillRight: CGFloat = 0

    /// Rendered smoothed snow height in each bin (eases softly toward `targetHeights`)
    var heights: [CGFloat]
    /// Accumulated target snow height (receives soft wide snowflake deposits)
    var targetHeights: [CGFloat]
    /// Whether each bin is currently visible (not occluded by a front window)
    var visibleMask: [Bool]

    /// Organic rolling variation so snowdrifts naturally form soft pillows rather than flat bars
    private var organicBias: [CGFloat]

    var binCount: Int { heights.count }

    init(ledge: TrackedLedge) {
        self.id = ledge.id
        self.isWindow = ledge.isWindow
        self.isWindowBottom = ledge.isWindowBottom
        self.isWidget = ledge.isWidget
        self.isStageManager = ledge.isStageManager
        self.xMin = ledge.xMin
        self.xMax = ledge.xMax
        self.yLeft = ledge.yLeft
        self.yRight = ledge.yRight
        self.rect = ledge.rect
        self.topClearance = ledge.topClearance
        self.visibleGlassQuads = ledge.visibleGlassQuads

        let count = max(4, Int(ceil((ledge.xMax - ledge.xMin) / Self.binWidth)) + 1)
        self.heights = Array(repeating: 0, count: count)
        self.targetHeights = Array(repeating: 0, count: count)
        self.visibleMask = Array(repeating: true, count: count)
        self.organicBias = Self.makeOrganicBias(count: count)
        updateVisibleMask(spans: ledge.visibleSpans)
    }

    private static func makeOrganicBias(count: Int) -> [CGFloat] {
        (0..<count).map { i in
            let t = CGFloat(i) * 0.19
            return 0.86 + 0.14 * sin(t) + 0.08 * cos(t * 2.13)
        }
    }

    /// Sets both rendered and target height immediately (used for startup welcome dusting)
    func setImmediateHeight(at bin: Int, value: CGFloat) {
        guard bin >= 0 && bin < heights.count else { return }
        heights[bin] = value
        targetHeights[bin] = value
    }

    /// Moves a cursor-locked dragged window directly at 120Hz VSync without waiting for slow IPC updates!
    func applyLiveDragPosition(
        newXMin: CGFloat,
        newY: CGFloat,
        dt: CGFloat,
        maxEmit: Int = 12
    ) -> [(x: CGFloat, y: CGFloat, vx: CGFloat, vy: CGFloat, size: CGFloat)] {
        let width = xMax - xMin
        let dx = newXMin - xMin
        let dy = newY - yLeft
        let oldY = yLeft

        xMin = newXMin
        xMax = newXMin + width
        yLeft = newY
        yRight = newY
        rect.origin.x += dx
        rect.origin.y += dy
        if !visibleGlassQuads.isEmpty {
            visibleGlassQuads = visibleGlassQuads.map { $0.offsetBy(dx: dx, dy: dy) }
        }

        return stepWindowMotionPhysics(dx: dx, dy: dy, oldY: oldY, dt: dt, maxEmit: maxEmit)
    }

    /// Updates position, width, visibility, and computes velocity/acceleration from WindowTracker snapshots.
    /// When `skipPositionUpdate` is true (window is currently 120Hz cursor-locked), only updates visibility & width!
    func sync(
        with ledge: TrackedLedge,
        dt: CGFloat,
        maxDepth: CGFloat,
        skipPositionUpdate: Bool = false,
        maxEmit: Int = 12
    ) -> [(x: CGFloat, y: CGFloat, vx: CGFloat, vy: CGFloat, size: CGFloat)] {
        let oldXMin = self.xMin
        let oldY = self.y
        let oldWidth = self.xMax - self.xMin
        let newWidth = ledge.xMax - ledge.xMin

        if skipPositionUpdate {
            self.topClearance = ledge.topClearance
            updateVisibleMask(spans: ledge.visibleSpans)
            return []
        }

        let dx = ledge.xMin - self.xMin
        let dy = ledge.y - self.y

        // Detect Stage Manager / Space teleport jumps: gently shed snow from OLD position
        let isTeleportJump = (isWindow || isWindowBottom) && (hypot(dx, dy) > 260 || abs(newWidth - oldWidth) > 220)
        if isTeleportJump {
            var released: [(x: CGFloat, y: CGFloat, vx: CGFloat, vy: CGFloat, size: CGFloat)] = []
            let step = max(1, heights.count / 24)
            for i in stride(from: 0, to: heights.count, by: step) {
                let h = heights[i]
                if h > 1.2 {
                    released.append((
                        x: oldXMin + CGFloat(i) * Self.binWidth,
                        y: oldY + h * 0.6,
                        vx: CGFloat.random(in: -22...22),
                        vy: CGFloat.random(in: -18...16),
                        size: min(5.4, max(2.0, h * 0.32))
                    ))
                }
            }
            self.xMin = ledge.xMin
            self.xMax = ledge.xMax
            self.yLeft = ledge.yLeft
            self.yRight = ledge.yRight
            self.rect = ledge.rect
            self.topClearance = ledge.topClearance
            self.visibleGlassQuads = ledge.visibleGlassQuads
            self.vx = 0
            self.vy = 0
            self.ax = 0
            self.ay = 0
            self.snowSlipVel = 0
            let targetCount = max(4, Int(ceil(newWidth / Self.binWidth)) + 1)
            self.heights = Array(repeating: 0, count: targetCount)
            self.targetHeights = Array(repeating: 0, count: targetCount)
            self.visibleMask = Array(repeating: true, count: targetCount)
            self.organicBias = Self.makeOrganicBias(count: targetCount)
            updateVisibleMask(spans: ledge.visibleSpans)
            return released
        }

        self.xMin = ledge.xMin
        self.xMax = ledge.xMax
        self.yLeft = ledge.yLeft
        self.yRight = ledge.yRight
        self.rect = ledge.rect
        self.topClearance = ledge.topClearance
        self.visibleGlassQuads = ledge.visibleGlassQuads

        let targetCount = max(4, Int(ceil(newWidth / Self.binWidth)) + 1)
        if targetCount != heights.count {
            var resizedH = Array(repeating: CGFloat(0), count: targetCount)
            var resizedT = Array(repeating: CGFloat(0), count: targetCount)
            let copyCount = min(heights.count, targetCount)
            for i in 0..<copyCount {
                resizedH[i] = heights[i]
                resizedT[i] = targetHeights[i]
            }
            self.heights = resizedH
            self.targetHeights = resizedT
            self.visibleMask = Array(repeating: true, count: targetCount)
            self.organicBias = Self.makeOrganicBias(count: targetCount)
        }

        updateVisibleMask(spans: ledge.visibleSpans)

        let effectiveCap = min(maxDepth, topClearance)
        for i in 0..<heights.count {
            if !visibleMask[i] {
                heights[i] *= max(0, 1.0 - dt * 5.0)
                targetHeights[i] *= max(0, 1.0 - dt * 5.0)
                if heights[i] < 0.12 { heights[i] = 0; targetHeights[i] = 0 }
            } else {
                if heights[i] > effectiveCap { heights[i] = effectiveCap }
                if targetHeights[i] > effectiveCap { targetHeights[i] = effectiveCap }
            }
        }

        return stepWindowMotionPhysics(dx: dx, dy: dy, oldY: oldY, dt: dt, maxEmit: maxEmit)
    }

    /// Inertial trailing-edge snow sliding & cascade physics when moving or shaking a window.
    private func stepWindowMotionPhysics(
        dx: CGFloat,
        dy: CGFloat,
        oldY: CGFloat,
        dt: CGFloat,
        maxEmit: Int = 12
    ) -> [(x: CGFloat, y: CGFloat, vx: CGFloat, vy: CGFloat, size: CGFloat)] {
        let safeDt = max(dt, 1.0 / 240.0)
        let newVx = dx / safeDt
        let newVy = dy / safeDt

        let instAx = (newVx - self.vx) / safeDt
        let instAy = (newVy - self.vy) / safeDt

        let velAlpha = min(1.0, safeDt * 24.0)
        let accAlpha = min(1.0, safeDt * 18.0)
        self.ax += (instAx - self.ax) * accAlpha
        self.ay += (instAy - self.ay) * accAlpha
        self.vx += (newVx - self.vx) * velAlpha
        self.vy += (newVy - self.vy) * velAlpha

        var shedParticles: [(x: CGFloat, y: CGFloat, vx: CGFloat, vy: CGFloat, size: CGFloat)] = []
        guard (isWindow || isWindowBottom) && heights.count >= 4 else { return shedParticles }

        let staticGripSpeed: CGFloat = 18.0
        let absSmoothVx = abs(self.vx)

        if absSmoothVx > staticGripSpeed {
            let excessSign: CGFloat = self.vx >= 0 ? 1.0 : -1.0
            let targetSlip = -excessSign * (absSmoothVx - staticGripSpeed) * 0.86
            snowSlipVel += (targetSlip - snowSlipVel) * min(1.0, safeDt * 16.0)
        } else {
            if abs(self.ax) > 1100 {
                snowSlipVel -= self.ax * safeDt * 0.16
            }
            snowSlipVel *= pow(0.025, safeDt)
            if abs(snowSlipVel) < 4.0 { snowSlipVel = 0 }
        }
        snowSlipVel = max(-1400, min(1400, snowSlipVel))

        let shiftPt = snowSlipVel * safeDt
        if abs(shiftPt) > 0.04 {
            let shiftBins = shiftPt / Self.binWidth
            let n = heights.count

            if shiftBins < 0 {
                let edgeH = max(heights[0], heights[min(1, n - 1)])
                let spilled = advectLeft(byBins: -shiftBins)
                spillAccumLeft += spilled
                emitTrailingEdgeCascade(
                    accum: &spillAccumLeft,
                    edgeX: xMin,
                    edgeHeight: edgeH,
                    dirOutward: -1,
                    windowVx: self.vx,
                    windowVy: self.vy,
                    maxEmit: maxEmit,
                    into: &shedParticles
                )
            } else {
                let edgeH = max(heights[n - 1], heights[max(0, n - 2)])
                let spilled = advectRight(byBins: shiftBins)
                spillAccumRight += spilled
                emitTrailingEdgeCascade(
                    accum: &spillAccumRight,
                    edgeX: xMax,
                    edgeHeight: edgeH,
                    dirOutward: 1,
                    windowVx: self.vx,
                    windowVy: self.vy,
                    maxEmit: maxEmit,
                    into: &shedParticles
                )
            }
        }

        // Downward drag pulls window out from under snow
        if self.vy < -85 {
            let liftRatio = min(0.38, (abs(self.vy) - 85) / 820.0) * min(1.0, safeDt * 60.0)
            let maxSamples = max(8, maxEmit * 2)
            let step = max(1, heights.count / maxSamples)
            for i in stride(from: 0, to: heights.count, by: step) {
                let h = heights[i]
                guard h > 1.2 else { continue }
                let lost = h * liftRatio
                heights[i] = max(0, h - lost)
                targetHeights[i] = min(targetHeights[i], heights[i])
                let wx = worldX(forBin: i)
                shedParticles.append((
                    x: wx + CGFloat.random(in: -3...3),
                    y: oldY + h * CGFloat.random(in: 0.45...0.95),
                    vx: self.vx * 0.15 + CGFloat.random(in: -28...28),
                    vy: CGFloat.random(in: -35...18),
                    size: min(6.0, max(2.0, lost * 0.72 + 1.4))
                ))
            }
        }

        // Vigorous shaking kicks up wisps
        let accel = hypot(ax, ay)
        if accel > 3400 {
            let shakeRatio = min(0.28, (accel - 3400) / 12000.0) * min(1.0, safeDt * 60.0)
            let step = max(1, heights.count / 18)
            for i in stride(from: 0, to: heights.count, by: step) {
                let h = heights[i]
                guard h > 1.6 else { continue }
                let lost = h * shakeRatio
                heights[i] = max(0, h - lost)
                targetHeights[i] = min(targetHeights[i], heights[i])
                shedParticles.append((
                    x: worldX(forBin: i),
                    y: y + h * 0.8,
                    vx: self.vx * 0.18 - ax * 0.012 + CGFloat.random(in: -65...65),
                    vy: CGFloat.random(in: 25...120),
                    size: min(5.8, max(2.0, lost * 0.75 + 1.2))
                ))
            }
        }

        return shedParticles
    }

    private func advectArrayLeft(_ arr: inout [CGFloat], byBins bins: CGFloat) -> CGFloat {
        let n = arr.count
        guard n >= 2, bins > 0 else { return 0 }
        var spilled: CGFloat = 0
        let whole = Int(floor(bins))
        let frac = bins - CGFloat(whole)

        if whole > 0 {
            let cw = min(whole, n)
            for i in 0..<cw { spilled += arr[i] }
            if cw < n {
                for i in 0..<(n - cw) { arr[i] = arr[i + cw] }
                for i in (n - cw)..<n { arr[i] = 0 }
            } else {
                for i in 0..<n { arr[i] = 0 }
                return spilled
            }
        }
        if frac > 0.0001 {
            spilled += arr[0] * frac
            for i in 0..<(n - 1) { arr[i] = arr[i] * (1.0 - frac) + arr[i + 1] * frac }
            arr[n - 1] *= (1.0 - frac)
        }
        return spilled
    }

    private func advectArrayRight(_ arr: inout [CGFloat], byBins bins: CGFloat) -> CGFloat {
        let n = arr.count
        guard n >= 2, bins > 0 else { return 0 }
        var spilled: CGFloat = 0
        let whole = Int(floor(bins))
        let frac = bins - CGFloat(whole)

        if whole > 0 {
            let cw = min(whole, n)
            for i in (n - cw)..<n { spilled += arr[i] }
            if cw < n {
                for i in stride(from: n - 1, through: cw, by: -1) { arr[i] = arr[i - cw] }
                for i in 0..<cw { arr[i] = 0 }
            } else {
                for i in 0..<n { arr[i] = 0 }
                return spilled
            }
        }
        if frac > 0.0001 {
            spilled += arr[n - 1] * frac
            for i in stride(from: n - 1, through: 1, by: -1) { arr[i] = arr[i] * (1.0 - frac) + arr[i - 1] * frac }
            arr[0] *= (1.0 - frac)
        }
        return spilled
    }

    private func advectLeft(byBins bins: CGFloat) -> CGFloat {
        let spilled = advectArrayLeft(&heights, byBins: bins)
        _ = advectArrayLeft(&targetHeights, byBins: bins)
        return spilled
    }

    private func advectRight(byBins bins: CGFloat) -> CGFloat {
        let spilled = advectArrayRight(&heights, byBins: bins)
        _ = advectArrayRight(&targetHeights, byBins: bins)
        return spilled
    }

    private func emitTrailingEdgeCascade(
        accum: inout CGFloat,
        edgeX: CGFloat,
        edgeHeight: CGFloat,
        dirOutward: CGFloat,
        windowVx: CGFloat,
        windowVy: CGFloat,
        maxEmit: Int,
        into output: inout [(x: CGFloat, y: CGFloat, vx: CGFloat, vy: CGFloat, size: CGFloat)]
    ) {
        let unitMass: CGFloat = 1.05
        var emitted = 0
        while accum >= unitMass && emitted < maxEmit {
            accum -= unitMass
            emitted += 1
            let px = edgeX + dirOutward * CGFloat.random(in: 2.5...10.5)
            let py = y + CGFloat.random(in: 0...max(3.5, edgeHeight * 0.95))
            let pvX = windowVx * 0.08 + dirOutward * CGFloat.random(in: 14...46) + CGFloat.random(in: -12...12)
            let pvY = min(30, windowVy * 0.22) + CGFloat.random(in: -22...20)
            let clumpSize = CGFloat.random(in: 2.4...5.2)
            output.append((x: px, y: py, vx: pvX, vy: pvY, size: clumpSize))
        }
        let maxAccum = CGFloat(max(24, maxEmit * 2))
        if accum > maxAccum { accum = maxAccum }
    }

    func updateVisibleMask(spans: [(CGFloat, CGFloat)]) {
        for i in 0..<visibleMask.count {
            let wx = worldX(forBin: i)
            var isVis = false
            for (a, b) in spans {
                if wx >= a && wx <= b {
                    isVis = true
                    break
                }
            }
            visibleMask[i] = isVis
        }
    }

    @inline(__always)
    func worldX(forBin index: Int) -> CGFloat {
        xMin + CGFloat(index) * Self.binWidth
    }

    @inline(__always)
    func binIndex(forWorldX x: CGFloat) -> Int? {
        guard x >= xMin && x <= xMax else { return nil }
        let idx = Int(round((x - xMin) / Self.binWidth))
        guard idx >= 0 && idx < heights.count else { return nil }
        return idx
    }

    func heightAt(worldX x: CGFloat) -> CGFloat {
        guard x >= xMin && x <= xMax, heights.count >= 2 else { return 0 }
        let exact = (x - xMin) / Self.binWidth
        let i0 = max(0, min(heights.count - 1, Int(floor(exact))))
        let i1 = min(heights.count - 1, i0 + 1)
        let frac = exact - CGFloat(i0)
        return heights[i0] * (1 - frac) + heights[i1] * frac
    }

    @inline(__always)
    func ledgeY(atWorldX x: CGFloat) -> CGFloat {
        if abs(yRight - yLeft) < 0.01 { return yLeft }
        let span = max(1.0, xMax - xMin)
        let t = max(0.0, min(1.0, (x - xMin) / span))
        return yLeft + (yRight - yLeft) * t
    }

    func surfaceTopY(atWorldX x: CGFloat) -> CGFloat {
        ledgeY(atWorldX: x) + heightAt(worldX: x)
    }

    /// Naturally slides snow downhill on tilted Stage Manager ledges and emits trickling snow drops.
    func stepSlopeSlide(dt: CGFloat) -> [(x: CGFloat, y: CGFloat, vx: CGFloat, vy: CGFloat, size: CGFloat)] {
        let s = slope
        let absSlope = abs(s)
        guard absSlope > 0.032, heights.count >= 4, hasVisibleSnow else { return [] }

        let holdDepth = max(1.8, 8.5 - absSlope * 32.0)
        let flowBins = min(0.85, absSlope * 19.0 * dt)
        let creepFraction: CGFloat = absSlope > 0.14 ? 0.30 : 0.14
        let n = heights.count

        var spilled: CGFloat = 0

        if s < 0 {
            var carry: CGFloat = 0
            for i in 0..<n {
                let h = heights[i]
                let excess = max(0, h - holdDepth)
                let mobile = excess + min(h, holdDepth) * creepFraction
                let moved = min(h, mobile * flowBins)
                heights[i] = max(0, h - moved) + carry
                targetHeights[i] = max(0, targetHeights[i] - moved * 0.9) + carry
                carry = moved
            }
            spilled = carry
        } else {
            var carry: CGFloat = 0
            for i in stride(from: n - 1, through: 0, by: -1) {
                let h = heights[i]
                let excess = max(0, h - holdDepth)
                let mobile = excess + min(h, holdDepth) * creepFraction
                let moved = min(h, mobile * flowBins)
                heights[i] = max(0, h - moved) + carry
                targetHeights[i] = max(0, targetHeights[i] - moved * 0.9) + carry
                carry = moved
            }
            spilled = carry
        }

        // Smoothly roll downhill snow off the very edge instead of stacking a vertical wall at the last bin
        if n >= 4 {
            let downEdge = s < 0 ? (n - 1) : 0
            let downShoulder = s < 0 ? (n - 2) : 1
            let downInner = s < 0 ? (n - 3) : 2

            if heights[downEdge] > 0 {
                spilled += heights[downEdge]
                heights[downEdge] = 0
                targetHeights[downEdge] = 0
            }
            let shoulderCap = heights[downInner] * 0.58
            if heights[downShoulder] > shoulderCap {
                let overflow = (heights[downShoulder] - shoulderCap) * min(1.0, dt * 8.0)
                heights[downShoulder] -= overflow
                targetHeights[downShoulder] = min(targetHeights[downShoulder], heights[downShoulder])
                spilled += overflow
            }
        }

        guard spilled > 0 else { return [] }
        slopeSpillAccum += spilled

        var drips: [(x: CGFloat, y: CGFloat, vx: CGFloat, vy: CGFloat, size: CGFloat)] = []
        let unitMass: CGFloat = 0.72
        let downDir: CGFloat = s < 0 ? 1.0 : -1.0
        let cornerX = s < 0 ? xMax : xMin
        let cornerY = s < 0 ? yRight : yLeft

        var emitted = 0
        while slopeSpillAccum >= unitMass && emitted < 4 {
            slopeSpillAccum -= unitMass
            emitted += 1
            drips.append((
                x: cornerX + downDir * CGFloat.random(in: 1.5...6.0),
                y: cornerY + CGFloat.random(in: 0...4.0),
                vx: downDir * CGFloat.random(in: 16...48),
                vy: -absSlope * 45.0 + CGFloat.random(in: -18...6),
                size: CGFloat.random(in: 2.0...4.0)
            ))
        }
        if slopeSpillAccum > 10 { slopeSpillAccum = 10 }
        return drips
    }

    /// Gently creeps accumulated snow near BOTH left & right rounded corners of a window's bottom sill
    /// outward and spills cascading snow clumps off the ends!
    func stepBottomEdgeOverflow(dt: CGFloat, wind: CGFloat) -> [(x: CGFloat, y: CGFloat, vx: CGFloat, vy: CGFloat, size: CGFloat)] {
        guard isWindowBottom, heights.count >= 8, hasVisibleSnow else { return [] }
        let n = heights.count
        let edgeZone = min(7, n / 3)
        let holdDepth: CGFloat = 1.9
        let baseFlow = min(0.55, dt * 2.15)
        let leftWindBoost = 1.0 + max(0, -wind) * 0.75
        let rightWindBoost = 1.0 + max(0, wind) * 0.75

        // Left end creep (bins edgeZone ... 1 -> spills off left corner!)
        if visibleMask[1] {
            var carry: CGFloat = 0
            for i in stride(from: edgeZone, through: 1, by: -1) {
                let h = heights[i]
                let excess = max(0, h - holdDepth)
                let creep = (excess + min(h, holdDepth) * 0.16) * baseFlow * leftWindBoost
                let moved = min(h, creep)
                heights[i] = max(0, h - moved) + carry
                targetHeights[i] = max(0, targetHeights[i] - moved * 0.92) + carry
                carry = moved
            }
            if heights[0] > 0 {
                carry += heights[0]
                heights[0] = 0
                targetHeights[0] = 0
            }
            bottomEdgeSpillLeft = min(10.0, bottomEdgeSpillLeft + carry)
        }

        // Right end creep (bins (n - 1 - edgeZone) ... (n - 2) -> spills off right corner!)
        if visibleMask[n - 2] {
            var carry: CGFloat = 0
            for i in (n - 1 - edgeZone)...(n - 2) {
                let h = heights[i]
                let excess = max(0, h - holdDepth)
                let creep = (excess + min(h, holdDepth) * 0.16) * baseFlow * rightWindBoost
                let moved = min(h, creep)
                heights[i] = max(0, h - moved) + carry
                targetHeights[i] = max(0, targetHeights[i] - moved * 0.92) + carry
                carry = moved
            }
            if heights[n - 1] > 0 {
                carry += heights[n - 1]
                heights[n - 1] = 0
                targetHeights[n - 1] = 0
            }
            bottomEdgeSpillRight = min(10.0, bottomEdgeSpillRight + carry)
        }

        var drips: [(x: CGFloat, y: CGFloat, vx: CGFloat, vy: CGFloat, size: CGFloat)] = []
        let unitMass: CGFloat = 0.52

        var emittedL = 0
        while bottomEdgeSpillLeft >= unitMass && emittedL < 3 {
            bottomEdgeSpillLeft -= unitMass
            emittedL += 1
            drips.append((
                x: xMin - CGFloat.random(in: 0.5...5.5),
                y: yLeft + CGFloat.random(in: -0.5...3.5),
                vx: -CGFloat.random(in: 12...36) + wind * 18.0,
                vy: CGFloat.random(in: -14...10),
                size: CGFloat.random(in: 2.0...4.0)
            ))
        }

        var emittedR = 0
        while bottomEdgeSpillRight >= unitMass && emittedR < 3 {
            bottomEdgeSpillRight -= unitMass
            emittedR += 1
            drips.append((
                x: xMax + CGFloat.random(in: 0.5...5.5),
                y: yRight + CGFloat.random(in: -0.5...3.5),
                vx: CGFloat.random(in: 12...36) + wind * 18.0,
                vy: CGFloat.random(in: -14...10),
                size: CGFloat.random(in: 2.0...4.0)
            ))
        }

        return drips
    }

    /// Deposits snow into `targetHeights` using a WIDE, silky 11-bin bell-curve kernel
    /// so snow grows softly and organically instead of popping up in stiff bumps!
    func deposit(atWorldX x: CGFloat, amount: CGFloat, maxDepth: CGFloat) -> Bool {
        guard let center = binIndex(forWorldX: x) else { return false }
        guard visibleMask[center] else { return false }

        let effectiveCap = min(maxDepth, topClearance)
        guard effectiveCap > 2.0 else { return false }

        // Wide 11-bin Gaussian (~55pt soft pillow spread)
        let kernel: [CGFloat] = [0.04, 0.08, 0.14, 0.21, 0.27, 0.30, 0.27, 0.21, 0.14, 0.08, 0.04]
        let half = kernel.count / 2
        var depositedAny = false

        for offset in -half...half {
            let idx = center + offset
            guard idx >= 0 && idx < targetHeights.count && visibleMask[idx] else { continue }
            let cap = effectiveCap * organicBias[idx]
            let edgeDist = min(idx, targetHeights.count - 1 - idx)
            let isBoundedLedge = isWindow || isWindowBottom || isWidget || isStageManager || id == .dock
            let edgeFactor: CGFloat = isBoundedLedge
                ? (edgeDist == 0 ? 0.0 : sin(min(1.0, CGFloat(edgeDist) / 5.0) * .pi * 0.5))
                : 1.0
            let localCap = cap * edgeFactor

            let next = min(localCap, targetHeights[idx] + amount * kernel[offset + half])
            if next > targetHeights[idx] {
                targetHeights[idx] = next
                depositedAny = true
            }
        }
        return depositedAny
    }

    /// Instantly removes snow around `worldX` (for snowballs rolling & snowplow blade carving)
    func scoop(atWorldX x: CGFloat, radius: CGFloat, strength: CGFloat) -> CGFloat {
        guard x + radius >= xMin && x - radius <= xMax else { return 0 }
        let startBin = max(0, Int(floor((x - radius - xMin) / Self.binWidth)))
        let endBin = min(heights.count - 1, Int(ceil((x + radius - xMin) / Self.binWidth)))
        guard startBin <= endBin else { return 0 }

        var scooped: CGFloat = 0
        let invR = 1.0 / max(radius, 1.0)
        for i in startBin...endBin {
            let bx = worldX(forBin: i)
            let dist = abs(bx - x) * invR
            guard dist < 1.0 else { continue }
            let falloff = (1.0 - dist * dist)
            let removeAmt = min(heights[i], heights[i] * strength * falloff + strength * 0.65 * falloff)
            if removeAmt > 0 {
                heights[i] = max(0, heights[i] - removeAmt)
                targetHeights[i] = min(targetHeights[i], heights[i])
                scooped += removeAmt
            }
        }
        return scooped
    }

    /// Cleanly absorbs 100% of all snow horizontally along a snowball's rolled path [fromX, toX]
    /// with no artificial top-down shrinking animation ahead of the ball.
    func absorbPath(fromX: CGFloat, toX: CGFloat, contactHalfWidth: CGFloat) -> CGFloat {
        let lo = min(fromX, toX)
        let hi = max(fromX, toX)
        let halfW = max(4.0, contactHalfWidth * 0.55)
        let coreMin = lo - halfW
        let coreMax = hi + halfW
        guard coreMax >= xMin && coreMin <= xMax else { return 0 }

        let startBin = max(0, Int(floor((coreMin - xMin) / Self.binWidth)))
        let endBin = min(heights.count - 1, Int(ceil((coreMax - xMin) / Self.binWidth)))
        guard startBin <= endBin else { return 0 }

        var absorbed: CGFloat = 0
        for i in startBin...endBin {
            let h = heights[i]
            let th = targetHeights[i]
            guard h > 0.01 || th > 0.01 else { continue }
            let bx = worldX(forBin: i)
            if bx >= coreMin && bx <= coreMax {
                absorbed += max(h, th * 0.85)
                heights[i] = 0
                targetHeights[i] = 0
            }
        }
        return absorbed
    }

    /// Pushes snow laterally when the cursor sweeps across a snowdrift
    func pushSnow(
        atWorldX x: CGFloat,
        cursorY: CGFloat,
        vx: CGFloat,
        vy: CGFloat,
        radius: CGFloat,
        maxDepth: CGFloat
    ) -> (sweptMass: CGFloat, spray: [(x: CGFloat, y: CGFloat, vx: CGFloat, vy: CGFloat, size: CGFloat)]) {
        guard x + radius >= xMin && x - radius <= xMax else { return (0, []) }
        let localH = heightAt(worldX: x)
        guard localH > 1.0 else { return (0, []) }
        let baseYAtX = ledgeY(atWorldX: x)
        guard cursorY >= baseYAtX - 10 && cursorY <= baseYAtX + localH + radius * 0.75 else { return (0, []) }

        let speed = hypot(vx, vy)
        guard speed > 28 else { return (0, []) }

        let startBin = max(0, Int(floor((x - radius - xMin) / Self.binWidth)))
        let endBin = min(heights.count - 1, Int(ceil((x + radius - xMin) / Self.binWidth)))
        guard startBin <= endBin else { return (0, []) }

        let dir: Int = vx >= 0 ? 1 : -1
        let pushFactor = min(0.55, speed / 950.0)
        let effectiveCap = min(maxDepth * 1.25, topClearance)

        var sweptMass: CGFloat = 0
        var spray: [(x: CGFloat, y: CGFloat, vx: CGFloat, vy: CGFloat, size: CGFloat)] = []

        for i in startBin...endBin {
            let h = heights[i]
            guard h > 0.6 else { continue }
            let bx = worldX(forBin: i)
            let normDist = abs(bx - x) / max(radius, 1.0)
            guard normDist < 1.0 else { continue }

            let binBaseY = ledgeY(atWorldX: bx)
            let desiredFloor = max(0, (cursorY - binBaseY) - radius * 0.35)
            let available = max(0, h - desiredFloor)
            guard available > 0.25 else { continue }

            let falloff = cos(normDist * .pi * 0.5)
            let moved = min(available, available * pushFactor * falloff + 0.55 * falloff)
            heights[i] -= moved
            targetHeights[i] = min(targetHeights[i], heights[i])
            sweptMass += moved

            let targetIdx = i + dir * max(2, Int(radius / (Self.binWidth * 1.6)))
            if targetIdx >= 0 && targetIdx < heights.count && visibleMask[targetIdx] {
                let added = min(effectiveCap, heights[targetIdx] + moved * 0.62)
                heights[targetIdx] = added
                targetHeights[targetIdx] = max(targetHeights[targetIdx], added)
            }

            if moved > 0.75 && spray.count < 8 && CGFloat.random(in: 0...1) < 0.45 {
                let svx = vx * CGFloat.random(in: 0.22...0.52) + CGFloat.random(in: -35...35)
                let svy = max(30, abs(vx) * CGFloat.random(in: 0.14...0.34) + max(0, vy * 0.3) + CGFloat.random(in: 20...65))
                spray.append((
                    x: bx,
                    y: binBaseY + heights[i] + 2,
                    vx: svx,
                    vy: svy,
                    size: CGFloat.random(in: 2.0...4.4)
                ))
            }
        }

        return (sweptMass, spray)
    }

    /// Gently eases `heights` toward `targetHeights` AND smoothly diffuses pillows for a dreamy soft KoiArt look!
    func relax(dt: CGFloat) {
        let n = heights.count
        guard n >= 3 else { return }

        // 1. Soft organic swell: rendered height eases gradually toward deposited target height
        let swellAlpha = min(1.0, dt * 3.4)
        for i in 0..<n {
            if targetHeights[i] > heights[i] {
                heights[i] += (targetHeights[i] - heights[i]) * swellAlpha
            } else {
                targetHeights[i] = heights[i]
            }
        }

        // 2. Smooth angle-of-repose relaxation on both target and rendered buffers
        let maxSlope: CGFloat = 1.9
        let rate = min(0.35, dt * 9.0)
        for i in 0..<(n - 1) {
            let diff = targetHeights[i] - targetHeights[i + 1]
            if abs(diff) > maxSlope {
                let excess = (abs(diff) - maxSlope) * rate * 0.5
                if diff > 0 {
                    targetHeights[i] -= excess
                    heights[i] = max(0, heights[i] - excess * 0.6)
                    if visibleMask[i + 1] { targetHeights[i + 1] += excess * 0.96 }
                } else {
                    targetHeights[i + 1] -= excess
                    heights[i + 1] = max(0, heights[i + 1] - excess * 0.6)
                    if visibleMask[i] { targetHeights[i] += excess * 0.96 }
                }
            }
        }

        // 3. Continuous silky pillow diffusion so contours never look blocky or stiff
        if n >= 5 {
            let smoothAlpha: CGFloat = min(0.22, dt * 4.5)
            var prevH = heights[0]
            var prevT = targetHeights[0]
            for i in 1..<(n - 1) {
                let currH = heights[i]
                let avgH = (prevH + currH * 2.0 + heights[i + 1]) * 0.25
                heights[i] = currH + (avgH - currH) * smoothAlpha
                prevH = currH

                let currT = targetHeights[i]
                let avgT = (prevT + currT * 2.0 + targetHeights[i + 1]) * 0.25
                targetHeights[i] = currT + (avgT - currT) * smoothAlpha
                prevT = currT
            }
        }

        // Soft pillow edge rounding when stationary (NEVER wipe edge bins while a window is sliding,
        // otherwise advectLeft/advectRight cannot spill trailing-edge snow when dragging windows!)
        if (isWindow || isWindowBottom || isWidget || isStageManager || id == .dock) && abs(snowSlipVel) < 8 && abs(vx) < 20 {
            let edgeDecay = pow(0.28, dt)
            heights[0] *= edgeDecay
            heights[n - 1] *= edgeDecay
            targetHeights[0] *= edgeDecay
            targetHeights[n - 1] *= edgeDecay
            if n >= 5 {
                let edgeEase = min(1.0, dt * 8.0)
                let leftCap = heights[2] * 0.62
                if heights[1] > leftCap {
                    heights[1] += (leftCap - heights[1]) * edgeEase
                    targetHeights[1] = min(targetHeights[1], heights[1])
                }
                let rightCap = heights[n - 3] * 0.62
                if heights[n - 2] > rightCap {
                    heights[n - 2] += (rightCap - heights[n - 2]) * edgeEase
                    targetHeights[n - 2] = min(targetHeights[n - 2], heights[n - 2])
                }
            }
        }
    }

    func melt(rate: CGFloat, dt: CGFloat) {
        let delta = rate * dt
        for i in 0..<heights.count {
            if heights[i] > 0 { heights[i] = max(0, heights[i] - delta) }
            if targetHeights[i] > 0 { targetHeights[i] = max(0, targetHeights[i] - delta) }
        }
    }

    func isPointInVisibleGlass(_ pt: CGPoint, margin: CGFloat = 0) -> Bool {
        for q in visibleGlassQuads {
            if q.contains(pt, inset: margin) { return true }
        }
        return false
    }

    func clearWater() {
        wetness = 0
    }

    func clear() {
        for i in 0..<heights.count {
            heights[i] = 0
            targetHeights[i] = 0
        }
        clearWater()
    }

    var hasVisibleSnow: Bool {
        for h in heights where h > 0.15 {
            return true
        }
        return false
    }
}
