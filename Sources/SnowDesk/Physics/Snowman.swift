import CoreGraphics
import Foundation

enum HatStyle: Int, CaseIterable {
    case beanie = 0
    case topHat = 1
    case earmuffs = 2
    case santaHat = 3
    case none = 4

    func next() -> HatStyle {
        let all = Self.allCases
        return all[(rawValue + 1) % all.count]
    }
}

enum ScarfPalette: Int, CaseIterable {
    case crimson = 0
    case pineGreen = 1
    case warmMustard = 2
    case nordicBlue = 3
    case berryPlum = 4

    var primaryRGB: (CGFloat, CGFloat, CGFloat) {
        switch self {
        case .crimson: return (0.84, 0.23, 0.26)
        case .pineGreen: return (0.18, 0.54, 0.36)
        case .warmMustard: return (0.88, 0.65, 0.19)
        case .nordicBlue: return (0.24, 0.50, 0.78)
        case .berryPlum: return (0.58, 0.25, 0.52)
        }
    }

    var stripeRGB: (CGFloat, CGFloat, CGFloat) {
        switch self {
        case .crimson: return (0.98, 0.94, 0.88)
        case .pineGreen: return (0.94, 0.86, 0.66)
        case .warmMustard: return (0.98, 0.96, 0.90)
        case .nordicBlue: return (0.90, 0.96, 1.0)
        case .berryPlum: return (0.97, 0.88, 0.92)
        }
    }

    func next() -> ScarfPalette {
        let all = Self.allCases
        return all[(rawValue + 1) % all.count]
    }
}

enum SnowmanExpression: Int, CaseIterable {
    case happy = 0
    case wink = 1
    case cozy = 2
    case surprised = 3

    func next() -> SnowmanExpression {
        let all = Self.allCases
        return all[(rawValue + 1) % all.count]
    }
}

struct SnowmanTier {
    var radius: CGFloat
    /// Vertical center offset above the snowman's base (y = 0 at ground contact)
    var centerOffsetY: CGFloat
}

final class Snowman: Identifiable {
    let id = UUID()

    /// Base contact point (bottom center of bottom snowball)
    var x: CGFloat
    var y: CGFloat
    var vx: CGFloat = 0
    var vy: CGFloat = 0

    /// Tiers ordered bottom -> top (2 or 3 tiers)
    var tiers: [SnowmanTier]

    var attachedSurfaceID: SurfaceID?
    var isGrounded: Bool = false
    var isGrabbed: Bool = false

    // Cozy illustration cosmetics
    var hatStyle: HatStyle
    var scarfPalette: ScarfPalette
    var expression: SnowmanExpression
    var facingRight: Bool

    // Spring-based animations
    var popScale: CGFloat = 0.28
    var popScaleVel: CGFloat = 7.5
    var wobbleAngle: CGFloat = 0
    var wobbleVel: CGFloat = 0
    var scarfSwayPhase: CGFloat = CGFloat.random(in: 0...(2 * .pi))

    /// Health/stability: hard snowball hits or violent window shakes topple the snowman
    var stability: CGFloat = 1.0

    var tierCount: Int { tiers.count }

    var totalHeight: CGFloat {
        guard let top = tiers.last else { return 40 }
        return top.centerOffsetY + top.radius
    }

    var bottomRadius: CGFloat {
        tiers.first?.radius ?? 20
    }

    var headTier: SnowmanTier {
        tiers.last ?? SnowmanTier(radius: 14, centerOffsetY: 34)
    }

    var neckY: CGFloat {
        guard tiers.count >= 2 else { return y + bottomRadius * 1.4 }
        let head = tiers[tiers.count - 1]
        let below = tiers[tiers.count - 2]
        let neckOffset = (below.centerOffsetY + below.radius * 0.72 + (head.centerOffsetY - head.radius * 0.72)) * 0.5
        return y + neckOffset
    }

    init(
        x: CGFloat,
        y: CGFloat,
        tierRadii: [CGFloat],
        attachedSurfaceID: SurfaceID? = nil
    ) {
        self.x = x
        self.y = y
        self.attachedSurfaceID = attachedSurfaceID
        self.tiers = Self.layoutTiers(radii: tierRadii)

        // Pick a charming random outfit (avoid .none on initial creation so it always delights!)
        let defaultHats: [HatStyle] = [.beanie, .topHat, .earmuffs, .santaHat]
        self.hatStyle = defaultHats.randomElement() ?? .beanie
        self.scarfPalette = ScarfPalette.allCases.randomElement() ?? .crimson
        self.expression = [.happy, .happy, .wink, .cozy].randomElement() ?? .happy
        self.facingRight = Bool.random()
    }

    static func layoutTiers(radii: [CGFloat]) -> [SnowmanTier] {
        // Ensure descending graceful snowman proportions (clamped nicely so it always looks cute)
        let sorted = radii.sorted(by: >)
        var result: [SnowmanTier] = []
        var cursorY: CGFloat = 0
        for (idx, rawR) in sorted.enumerated() {
            var r = rawR
            if idx > 0 {
                let prevR = result[idx - 1].radius
                // Keep upper tier pleasantly proportioned relative to the lower tier
                r = min(r, prevR * 0.86)
                r = max(r, prevR * 0.52)
                r = max(9.5, r)
            }
            if idx == 0 {
                cursorY = r * 0.92 // slight sink into snow
            } else {
                let prevR = result[idx - 1].radius
                cursorY += (prevR + r) * 0.76 // cozy snow overlap
            }
            result.append(SnowmanTier(radius: r, centerOffsetY: cursorY))
        }
        return result
    }

    /// Upgrade a 2-tier snowman into a 3-tier snowman when a 3rd snowball is stacked on top!
    func addThirdTier(headRadius: CGFloat) {
        guard tiers.count == 2 else { return }
        var radii = tiers.map { $0.radius }
        radii.append(headRadius)
        tiers = Self.layoutTiers(radii: radii)
        popScale = 0.84
        popScaleVel = 4.2
        wobbleVel += CGFloat.random(in: -2.2...2.2)
    }

    func cycleAppearance() {
        hatStyle = hatStyle.next()
        scarfPalette = scarfPalette.next()
        expression = expression.next()
        popScale = 0.90
        popScaleVel = 3.2
        wobbleVel += CGFloat.random(in: -2.0...2.0)
    }

    func topSnapPoint() -> CGPoint {
        let head = headTier
        return CGPoint(x: x, y: y + head.centerOffsetY + head.radius * 0.82)
    }

    func contains(point: CGPoint, extraMargin: CGFloat = 8.0) -> Bool {
        for tier in tiers {
            let cx = x + sin(wobbleAngle) * tier.centerOffsetY
            let cy = y + cos(wobbleAngle) * tier.centerOffsetY
            let dx = point.x - cx
            let dy = point.y - cy
            let hr = tier.radius + extraMargin
            if dx * dx + dy * dy <= hr * hr {
                return true
            }
        }
        return false
    }

    func updateAnimation(dt: CGFloat, wind: CGFloat) {
        // Spring pop-in scale
        let popK: CGFloat = 210.0
        let popDamp: CGFloat = 14.5
        let popForce = (1.0 - popScale) * popK - popScaleVel * popDamp
        popScaleVel += popForce * dt
        popScale += popScaleVel * dt

        // Spring wobble pendulum
        let wobK: CGFloat = 110.0
        let wobDamp: CGFloat = 7.5
        let windLean = wind * 0.035
        let wobForce = (windLean - wobbleAngle) * wobK - wobbleVel * wobDamp
        wobbleVel += wobForce * dt
        wobbleAngle += wobbleVel * dt

        // Recover stability slowly when undisturbed
        stability = min(1.0, stability + dt * 0.25)

        scarfSwayPhase += dt * (2.2 + abs(wind) * 2.8)
    }
}
