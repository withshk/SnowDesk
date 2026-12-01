import CoreGraphics
import Foundation

/// Cute draggable mini snowplow that drives along windows, desktop widgets, Dock, and screen bottom,
/// scooping piled snowdrifts into dramatic arching snow-spray fountains!
final class Snowplow: Identifiable {
    let id = UUID()

    /// Bottom-center wheel contact point in screen-local coordinates (Y up)
    var x: CGFloat
    var y: CGFloat
    var vx: CGFloat = 0
    var vy: CGFloat = 0

    let width: CGFloat = 46.0
    let height: CGFloat = 26.0

    var facingRight: Bool
    var attachedSurfaceID: SurfaceID?
    var isGrounded: Bool = false
    var isGrabbed: Bool = false

    // Animations & state
    var wheelAngle: CGFloat = 0
    var beaconPhase: CGFloat = CGFloat.random(in: 0...(2 * .pi))
    var bladeLoad: CGFloat = 0 // 0...1 depending on how much snow is being pushed right now
    var engineRumblePhase: CGFloat = 0
    var squashY: CGFloat = 1.0
    var squashVel: CGFloat = 0

    /// Tracks how many edge reversals happened on the current surface so it clears both halves cleanly
    var turnCountOnSurface: Int = 0
    var cleanRunTimer: CGFloat = 0
    var fadeAlpha: CGFloat = 1.0
    var shouldDespawn: Bool = false
    var snowmanAvoidCooldown: CGFloat = 0

    /// Base driving cruise speed (pt/s)
    let cruiseSpeed: CGFloat = 92.0

    init(x: CGFloat, y: CGFloat, facingRight: Bool = true) {
        self.x = x
        self.y = y
        self.facingRight = facingRight
    }

    var bladeWorldX: CGFloat {
        x + (facingRight ? (width * 0.5 + 7.0) : -(width * 0.5 + 7.0))
    }

    func contains(point: CGPoint, extraMargin: CGFloat = 10.0) -> Bool {
        let halfW = width * 0.5 + extraMargin + 6.0
        let minX = x - halfW
        let maxX = x + halfW
        let minY = y - extraMargin
        let maxY = y + height + extraMargin + 6.0
        return point.x >= minX && point.x <= maxX && point.y >= minY && point.y <= maxY
    }

    func flipDirection() {
        facingRight.toggle()
        vx = facingRight ? 35 : -35
        triggerSquash(0.10)
    }

    func resetCleanupTimers() {
        turnCountOnSurface = 0
        cleanRunTimer = 0
        fadeAlpha = 1.0
        shouldDespawn = false
    }

    func triggerSquash(_ amount: CGFloat) {
        squashY = max(0.76, min(1.18, 1.0 - amount))
        squashVel = 0
    }

    func updateAnimation(dt: CGFloat) {
        beaconPhase += dt * 7.5
        engineRumblePhase += dt * (22.0 + bladeLoad * 18.0)

        let k: CGFloat = 210.0
        let damping: CGFloat = 15.0
        let force = (1.0 - squashY) * k - squashVel * damping
        squashVel += force * dt
        squashY += squashVel * dt

        snowmanAvoidCooldown = max(0, snowmanAvoidCooldown - dt)
    }
}
