import CoreGraphics
import Foundation

/// A single horizontal accumulation surface (screen bottom, Dock top, or an open window's top edge).
/// Uses a smooth 1D heightfield with angle-of-repose relaxation, lateral cursor pushing, and window-motion shedding.
final class SnowSurface {
    static let binWidth: CGFloat = 5.0

    let id: SurfaceID
    let isWindow: Bool

    var xMin: CGFloat
    var xMax: CGFloat
    var y: CGFloat
    var rect: CGRect
    var topClearance: CGFloat

    // Smoothed velocity and acceleration for window drag/shake physics
    var vx: CGFloat = 0
    var vy: CGFloat = 0
    var ax: CGFloat = 0
    var ay: CGFloat = 0

    /// Relative sliding velocity of the snow sheet on top of a moving window (pt/s in window-local X)
    var snowSlipVel: CGFloat = 0
    private var spillAccumLeft: CGFloat = 0
    private var spillAccumRight: CGFloat = 0
    private var lastFrameDx: CGFloat = 0
    private var lastFrameDy: CGFloat = 0

    /// Height of accumulated snow in each horizontal bin (in points)
    var heights: [CGFloat]
    /// Whether each bin is currently visible (not occluded by a front window)
    var visibleMask: [Bool]

    /// Subtle per-bin noise seed so drifts look organic rather than flat bars
    private var organicBias: [CGFloat]

    var binCount: Int { heights.count }

    init(ledge: TrackedLedge) {
        self.id = ledge.id
        self.isWindow = ledge.isWindow
        self.xMin = ledge.xMin
        self.xMax = ledge.xMax
        self.y = ledge.y
        self.rect = ledge.rect
        self.topClearance = ledge.topClearance

        let count = max(4, Int(ceil((ledge.xMax - ledge.xMin) / Self.binWidth)) + 1)
        self.heights = Array(repeating: 0, count: count)
        self.visibleMask = Array(repeating: true, count: count)
        self.organicBias = (0..<count).map { i in
            let t = CGFloat(i) * 0.23
            return 0.88 + 0.12 * sin(t) + 0.06 * cos(t * 2.17)
        }
        updateVisibleMask(spans: ledge.visibleSpans)
    }

    /// Updates position, width, visibility, and computes velocity/acceleration.
    /// Returns displaced/shedded snow clumps `(worldX, worldY, vx, vy, amount)` if the window moved fast or shrank!
    func sync(
        with ledge: TrackedLedge,
        dt: CGFloat,
        maxDepth: CGFloat
    ) -> [(x: CGFloat, y: CGFloat, vx: CGFloat, vy: CGFloat, size: CGFloat)] {
        let safeDt = max(dt, 1.0 / 120.0)
        let dx = ledge.xMin - self.xMin
        let dy = ledge.y - self.y
        let oldY = self.y
        self.lastFrameDx = dx
        self.lastFrameDy = dy

        let newVx = dx / safeDt
        let newVy = dy / safeDt

        let instAx = (newVx - self.vx) / safeDt
        let instAy = (newVy - self.vy) / safeDt

        // Smooth acceleration slightly to detect vigorous shakes without single-frame jitter
        self.ax = self.ax * 0.40 + instAx * 0.60
        self.ay = self.ay * 0.40 + instAy * 0.60
        self.vx = self.vx * 0.25 + newVx * 0.75
        self.vy = self.vy * 0.25 + newVy * 0.75

        let newWidth = ledge.xMax - ledge.xMin

        self.xMin = ledge.xMin
        self.xMax = ledge.xMax
        self.y = ledge.y
        self.rect = ledge.rect
        self.topClearance = ledge.topClearance

        // Resize height array if window width changed significantly
        let targetCount = max(4, Int(ceil(newWidth / Self.binWidth)) + 1)
        if targetCount != heights.count {
            var resized = Array(repeating: CGFloat(0), count: targetCount)
            let copyCount = min(heights.count, targetCount)
            for i in 0..<copyCount {
                resized[i] = heights[i]
            }
            self.heights = resized
            self.visibleMask = Array(repeating: true, count: targetCount)
            self.organicBias = (0..<targetCount).map { i in
                let t = CGFloat(i) * 0.23
                return 0.88 + 0.12 * sin(t) + 0.06 * cos(t * 2.17)
            }
        }

        updateVisibleMask(spans: ledge.visibleSpans)

        var shedParticles: [(x: CGFloat, y: CGFloat, vx: CGFloat, vy: CGFloat, size: CGFloat)] = []

        // If a window gets newly occluded or clearance shrinks, trim occluded heights gently
        let effectiveCap = min(maxDepth, topClearance)
        for i in 0..<heights.count {
            if !visibleMask[i] {
                heights[i] *= max(0, 1.0 - dt * 5.0)
                if heights[i] < 0.2 { heights[i] = 0 }
            } else if heights[i] > effectiveCap {
                heights[i] = effectiveCap
            }
        }

        // Natural inertial snow sliding & trailing-edge spilloff when dragging a window!
        // Example: dragging window RIGHT (dx > 0) makes snow slide LEFT and cascade off the LEFT edge!
        if isWindow && heights.count >= 4 {
            let staticGripSpeed: CGFloat = 28.0
            let absNewVx = abs(newVx)

            // 1. Update relative snow slip velocity from window inertia
            if absNewVx > staticGripSpeed {
                // Dragging window right (newVx > 0) pushes snow sheet left (negative slipVel)
                let excessSign: CGFloat = newVx >= 0 ? 1.0 : -1.0
                let targetSlip = -excessSign * (absNewVx - staticGripSpeed) * 0.72
                snowSlipVel += (targetSlip - snowSlipVel) * min(1.0, safeDt * 14.0)
            } else {
                // Window slowed or stopped: sudden stop gives slight forward inertia, then friction brakes smoothly
                if abs(instAx) > 1200 {
                    snowSlipVel -= instAx * safeDt * 0.18
                }
                snowSlipVel *= pow(0.015, safeDt)
                if abs(snowSlipVel) < 4.0 { snowSlipVel = 0 }
            }
            snowSlipVel = max(-1400, min(1400, snowSlipVel))

            // 2. Mass-conserving sub-bin advection across the top ledge
            let shiftPt = snowSlipVel * safeDt
            if abs(shiftPt) > 0.08 {
                let shiftBins = shiftPt / Self.binWidth
                let n = heights.count

                if shiftBins < 0 {
                    // Sliding LEFT -> snow spills off the LEFT edge (xMin)!
                    let edgeH = max(heights[0], heights[min(1, n - 1)])
                    let spilled = advectLeft(byBins: -shiftBins)
                    spillAccumLeft += spilled
                    emitTrailingEdgeCascade(
                        accum: &spillAccumLeft,
                        edgeX: xMin,
                        edgeHeight: edgeH,
                        dirOutward: -1,
                        windowVx: newVx,
                        windowVy: newVy,
                        into: &shedParticles
                    )
                } else {
                    // Sliding RIGHT -> snow spills off the RIGHT edge (xMax)!
                    let edgeH = max(heights[n - 1], heights[max(0, n - 2)])
                    let spilled = advectRight(byBins: shiftBins)
                    spillAccumRight += spilled
                    emitTrailingEdgeCascade(
                        accum: &spillAccumRight,
                        edgeX: xMax,
                        edgeHeight: edgeH,
                        dirOutward: 1,
                        windowVx: newVx,
                        windowVy: newVy,
                        into: &shedParticles
                    )
                }
            }

            // 3. Downward drag (dy < 0, pulling window down out from under the snow):
            // Snow briefly hangs behind in the air and falls cleanly under gravity!
            if newVy < -110 {
                let liftRatio = min(0.42, (abs(newVy) - 110) / 850.0)
                let step = max(1, heights.count / 26)
                for i in stride(from: 0, to: heights.count, by: step) {
                    let h = heights[i]
                    guard h > 1.2 else { continue }
                    let lost = h * liftRatio
                    heights[i] = max(0, h - lost)
                    let wx = worldX(forBin: i)
                    shedParticles.append((
                        x: wx + CGFloat.random(in: -3...3),
                        y: oldY + h * CGFloat.random(in: 0.45...0.95),
                        vx: newVx * 0.15 + CGFloat.random(in: -28...28),
                        vy: CGFloat.random(in: -35...18),
                        size: min(6.2, max(2.2, lost * 0.72 + 1.4))
                    ))
                }
            }

            // 4. Vigorous shake / rapid flinging also kicks snow wisps into the air
            let accel = hypot(ax, ay)
            if accel > 3200 {
                let shakeRatio = min(0.32, (accel - 3200) / 11000.0)
                let step = max(1, heights.count / 18)
                for i in stride(from: 0, to: heights.count, by: step) {
                    let h = heights[i]
                    guard h > 1.6 else { continue }
                    let lost = h * shakeRatio
                    heights[i] = max(0, h - lost)
                    shedParticles.append((
                        x: worldX(forBin: i),
                        y: y + h * 0.8,
                        vx: newVx * 0.18 - ax * 0.012 + CGFloat.random(in: -65...65),
                        vy: CGFloat.random(in: 25...120),
                        size: min(6.0, max(2.2, lost * 0.75 + 1.2))
                    ))
                }
            }
        }

        return shedParticles
    }

    /// Shifts heightfield LEFT by `bins > 0`, returning exact snow mass spilled past bin 0 (left edge).
    private func advectLeft(byBins bins: CGFloat) -> CGFloat {
        let n = heights.count
        guard n >= 2, bins > 0 else { return 0 }

        var spilled: CGFloat = 0
        let whole = Int(floor(bins))
        let frac = bins - CGFloat(whole)

        if whole > 0 {
            let clampedWhole = min(whole, n)
            for i in 0..<clampedWhole {
                spilled += heights[i]
            }
            if clampedWhole < n {
                for i in 0..<(n - clampedWhole) {
                    heights[i] = heights[i + clampedWhole]
                }
                for i in (n - clampedWhole)..<n {
                    heights[i] = 0
                }
            } else {
                for i in 0..<n { heights[i] = 0 }
                return spilled
            }
        }

        if frac > 0.0001 {
            spilled += heights[0] * frac
            for i in 0..<(n - 1) {
                heights[i] = heights[i] * (1.0 - frac) + heights[i + 1] * frac
            }
            heights[n - 1] *= (1.0 - frac)
        }
        return spilled
    }

    /// Shifts heightfield RIGHT by `bins > 0`, returning exact snow mass spilled past bin n-1 (right edge).
    private func advectRight(byBins bins: CGFloat) -> CGFloat {
        let n = heights.count
        guard n >= 2, bins > 0 else { return 0 }

        var spilled: CGFloat = 0
        let whole = Int(floor(bins))
        let frac = bins - CGFloat(whole)

        if whole > 0 {
            let clampedWhole = min(whole, n)
            for i in (n - clampedWhole)..<n {
                spilled += heights[i]
            }
            if clampedWhole < n {
                for i in stride(from: n - 1, through: clampedWhole, by: -1) {
                    heights[i] = heights[i - clampedWhole]
                }
                for i in 0..<clampedWhole {
                    heights[i] = 0
                }
            } else {
                for i in 0..<n { heights[i] = 0 }
                return spilled
            }
        }

        if frac > 0.0001 {
            spilled += heights[n - 1] * frac
            for i in stride(from: n - 1, through: 1, by: -1) {
                heights[i] = heights[i] * (1.0 - frac) + heights[i - 1] * frac
            }
            heights[0] *= (1.0 - frac)
        }
        return spilled
    }

    /// Emits natural cascading snow clumps peeling off the trailing edge of a dragged window.
    private func emitTrailingEdgeCascade(
        accum: inout CGFloat,
        edgeX: CGFloat,
        edgeHeight: CGFloat,
        dirOutward: CGFloat,
        windowVx: CGFloat,
        windowVy: CGFloat,
        into output: inout [(x: CGFloat, y: CGFloat, vx: CGFloat, vy: CGFloat, size: CGFloat)]
    ) {
        let unitMass: CGFloat = 1.05
        var emitted = 0
        while accum >= unitMass && emitted < 12 {
            accum -= unitMass
            emitted += 1

            // Snow stays nearly stationary in world space as window pulls away, cleanly clearing the edge & falling
            let px = edgeX + dirOutward * CGFloat.random(in: 2.5...10.5)
            let py = y + CGFloat.random(in: 0...max(3.5, edgeHeight * 0.95))
            let pvX = windowVx * 0.08 + dirOutward * CGFloat.random(in: 14...46) + CGFloat.random(in: -12...12)
            let pvY = min(30, windowVy * 0.22) + CGFloat.random(in: -22...20)
            let clumpSize = CGFloat.random(in: 2.6...5.6)

            output.append((x: px, y: py, vx: pvX, vy: pvY, size: clumpSize))
        }
        // Prevent unbounded backlog if huge mound dumps in a single frame
        if accum > 24.0 { accum = 24.0 }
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

    /// Interpolated snow height at world X coordinate (0 if outside bounds)
    func heightAt(worldX x: CGFloat) -> CGFloat {
        guard x >= xMin && x <= xMax, heights.count >= 2 else { return 0 }
        let exact = (x - xMin) / Self.binWidth
        let i0 = max(0, min(heights.count - 1, Int(floor(exact))))
        let i1 = min(heights.count - 1, i0 + 1)
        let frac = exact - CGFloat(i0)
        return heights[i0] * (1 - frac) + heights[i1] * frac
    }

    /// Surface top Y (ledge Y + snow height) at world X
    func surfaceTopY(atWorldX x: CGFloat) -> CGFloat {
        y + heightAt(worldX: x)
    }

    /// Deposit snow smoothly using a wide Gaussian-like kernel so piles look plush and curved
    func deposit(atWorldX x: CGFloat, amount: CGFloat, maxDepth: CGFloat) -> Bool {
        guard let center = binIndex(forWorldX: x) else { return false }
        guard visibleMask[center] else { return false }

        let effectiveCap = min(maxDepth, topClearance)
        guard effectiveCap > 2.0 else { return false }

        let kernel: [CGFloat] = [0.14, 0.28, 0.46, 0.28, 0.14]
        let half = kernel.count / 2
        var depositedAny = false

        for offset in -half...half {
            let idx = center + offset
            guard idx >= 0 && idx < heights.count && visibleMask[idx] else { continue }
            let cap = effectiveCap * organicBias[idx]
            // Natural edge taper near ends of window or Dock
            let edgeDist = min(idx, heights.count - 1 - idx)
            let edgeFactor: CGFloat = isWindow || id == .dock
                ? min(1.0, CGFloat(edgeDist + 1) / 5.0)
                : 1.0
            let localCap = cap * edgeFactor

            let next = min(localCap, heights[idx] + amount * kernel[offset + half])
            if next > heights[idx] {
                heights[idx] = next
                depositedAny = true
            }
        }
        return depositedAny
    }

    /// Removes snow around `worldX` within `radius` (used when rolling snowballs or scooping).
    /// Returns total snow mass scooped (in pt * bin units).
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
                scooped += removeAmt
            }
        }
        return scooped
    }

    /// Pushes snow laterally when the cursor sweeps across the snowdrift!
    /// Displaces snow in the direction of movement (creating realistic snow ridges/furrows)
    /// and returns total swept mass + kicked-up spray points.
    func pushSnow(
        atWorldX x: CGFloat,
        cursorY: CGFloat,
        vx: CGFloat,
        vy: CGFloat,
        radius: CGFloat,
        maxDepth: CGFloat
    ) -> (sweptMass: CGFloat, spray: [(x: CGFloat, y: CGFloat, vx: CGFloat, vy: CGFloat, size: CGFloat)]) {
        guard x + radius >= xMin && x - radius <= xMax else { return (0, []) }
        // Only interact if cursor is near or inside the snowdrift band
        let localH = heightAt(worldX: x)
        guard localH > 1.2 else { return (0, []) }
        guard cursorY >= y - 10 && cursorY <= y + localH + radius * 0.75 else { return (0, []) }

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
            guard h > 0.8 else { continue }
            let bx = worldX(forBin: i)
            let normDist = abs(bx - x) / max(radius, 1.0)
            guard normDist < 1.0 else { continue }

            // Only carve above cursor's bottom penetration depth (with gentle carve floor)
            let desiredFloor = max(0, (cursorY - y) - radius * 0.35)
            let available = max(0, h - desiredFloor)
            guard available > 0.3 else { continue }

            let falloff = cos(normDist * .pi * 0.5)
            let moved = min(available, available * pushFactor * falloff + 0.55 * falloff)
            heights[i] -= moved
            sweptMass += moved

            // Push 62% of displaced snow ahead into a plow ridge; kick up ~20% as spray
            let targetIdx = i + dir * max(2, Int(radius / (Self.binWidth * 1.6)))
            if targetIdx >= 0 && targetIdx < heights.count && visibleMask[targetIdx] {
                heights[targetIdx] = min(effectiveCap, heights[targetIdx] + moved * 0.62)
            }

            if moved > 0.75 && spray.count < 8 && CGFloat.random(in: 0...1) < 0.45 {
                let svx = vx * CGFloat.random(in: 0.22...0.52) + CGFloat.random(in: -35...35)
                let svy = max(30, abs(vx) * CGFloat.random(in: 0.14...0.34) + max(0, vy * 0.3) + CGFloat.random(in: 20...65))
                spray.append((
                    x: bx,
                    y: y + heights[i] + 2,
                    vx: svx,
                    vy: svy,
                    size: CGFloat.random(in: 2.0...4.6)
                ))
            }
        }

        return (sweptMass, spray)
    }

    /// Relaxes steep height differences so snowdrifts stay silky smooth and softly mounded (angle of repose).
    func relax(dt: CGFloat) {
        guard heights.count >= 3 else { return }
        let maxSlope: CGFloat = 2.4 // gentle smooth snow slope per 5pt bin
        let rate = min(0.32, dt * 8.5)

        // Two alternating sweeps for symmetric settling
        for i in 0..<(heights.count - 1) {
            let diff = heights[i] - heights[i + 1]
            if abs(diff) > maxSlope {
                let excess = (abs(diff) - maxSlope) * rate * 0.5
                if diff > 0 {
                    heights[i] -= excess
                    if visibleMask[i + 1] { heights[i + 1] += excess * 0.96 }
                } else {
                    heights[i + 1] -= excess
                    if visibleMask[i] { heights[i] += excess * 0.96 }
                }
            }
        }

        // Gentle smoothing pass on tiny noise spikes
        if heights.count >= 5 {
            let smoothAlpha: CGFloat = min(0.12, dt * 2.2)
            var prev = heights[0]
            for i in 1..<(heights.count - 1) {
                let curr = heights[i]
                let avg = (prev + curr * 2.0 + heights[i + 1]) * 0.25
                heights[i] = curr + (avg - curr) * smoothAlpha
                prev = curr
            }
        }

        // Soft edge roll-off when stationary (don't eat snow that is actively sliding off the edge!)
        if (isWindow || id == .dock) && abs(snowSlipVel) < 12 {
            heights[0] *= 0.92
            heights[heights.count - 1] *= 0.92
        }
    }

    /// Smoothly melts snow across this surface
    func melt(rate: CGFloat, dt: CGFloat) {
        let delta = rate * dt
        for i in 0..<heights.count {
            if heights[i] > 0 {
                heights[i] = max(0, heights[i] - delta)
            }
        }
    }

    func clear() {
        for i in 0..<heights.count {
            heights[i] = 0
        }
    }

    var hasVisibleSnow: Bool {
        for h in heights where h > 0.6 {
            return true
        }
        return false
    }
}
