import CoreGraphics
import Foundation

struct SnowballSpeckle {
    /// Polar coordinates relative to snowball radius
    let angle: CGFloat
    let distFactor: CGFloat
    let sizeFactor: CGFloat
    let isHighlight: Bool
}

final class Snowball: Identifiable {
    let id = UUID()
    var x: CGFloat
    var y: CGFloat
    var vx: CGFloat
    var vy: CGFloat
    var radius: CGFloat
    var rotation: CGFloat = 0
    var angularVelocity: CGFloat = 0

    /// The surface this snowball is currently resting/rolling on (for riding along with windows)
    var attachedSurfaceID: SurfaceID?
    var isGrounded: Bool = false
    var isGrabbed: Bool = false

    /// Subtle bounce scale when spawned or landing
    var squashY: CGFloat = 1.0
    var squashVel: CGFloat = 0.0
    /// Smooth visual emerge scale (0.35 -> 1.0) so newly rolled snowballs swell naturally out of the snowdrift
    var spawnScale: CGFloat = 1.0

    /// Subtle interior texture speckles that spin as the snowball rolls
    let speckles: [SnowballSpeckle]

    /// Cooldown preventing newly spawned ball from immediately merging
    var mergeCooldown: CGFloat = 0.25

    static let minRadius: CGFloat = 6.0

    init(x: CGFloat, y: CGFloat, radius: CGFloat, vx: CGFloat = 0, vy: CGFloat = 0) {
        self.x = x
        self.y = y
        self.radius = max(Self.minRadius, radius)
        self.vx = vx
        self.vy = vy
        self.speckles = (0..<5).map { idx in
            SnowballSpeckle(
                angle: CGFloat(idx) * 1.28 + CGFloat.random(in: -0.3...0.3),
                distFactor: CGFloat.random(in: 0.22...0.64),
                sizeFactor: CGFloat.random(in: 0.09...0.16),
                isHighlight: idx % 2 == 0
            )
        }
    }

    func contains(point: CGPoint, extraMargin: CGFloat = 14.0) -> Bool {
        let dx = point.x - x
        let dy = point.y - y
        let hitR = max(radius + extraMargin, 24.0)
        return dx * dx + dy * dy <= hitR * hitR
    }

    func grow(byMass mass: CGFloat) {
        guard mass > 0 else { return }
        // Realistic 3D sphere volume conservation (V ∝ r^3) with no upper size limit:
        // Calibrated for 100% path snow absorption so snowballs grow strictly in proportion to cleared snow!
        let currentVol = radius * radius * radius
        let newVol = currentVol + mass * 26.0
        radius = cbrt(newVol)
    }

    func triggerSquash(_ amount: CGFloat) {
        squashY = max(0.76, min(1.18, 1.0 - amount))
        squashVel = 0
    }

    func updateSquash(dt: CGFloat) {
        let k: CGFloat = 190.0
        let damping: CGFloat = 14.0
        let force = (1.0 - squashY) * k - squashVel * damping
        squashVel += force * dt
        squashY += squashVel * dt
        if spawnScale < 0.999 {
            spawnScale += (1.0 - spawnScale) * min(1.0, dt * 15.0)
            if spawnScale > 0.996 { spawnScale = 1.0 }
        }
    }
}
