import CoreGraphics
import Foundation

/// Falling atmospheric snowflake with depth-of-field parallax
struct Snowflake {
    var x: CGFloat
    var y: CGFloat
    var vx: CGFloat
    var vy: CGFloat
    var radius: CGFloat
    /// 0.0 = distant dreamy bokeh, 1.0 = crisp foreground flake
    var depth: CGFloat
    var swayPhase: CGFloat
    var swaySpeed: CGFloat
    var swayAmp: CGFloat
    var spriteIndex: Int
    var opacity: CGFloat

    static func spawn(screenWidth: CGFloat, spawnY: CGFloat, wind: CGFloat) -> Snowflake {
        let depth = CGFloat.random(in: 0.15...1.0)
        // Larger, faster, crisper when closer
        let radius = 1.6 + depth * 4.2 + CGFloat.random(in: -0.3...0.5)
        let fallSpeed = -(26.0 + depth * 58.0 + CGFloat.random(in: -6...10))
        // Spawn slightly wider horizontally when wind is blowing so screen edges stay full
        let extraMargin = abs(wind) * 260
        let x = CGFloat.random(in: -extraMargin...(screenWidth + extraMargin))

        let spriteIndex: Int
        if depth < 0.38 {
            spriteIndex = 0 // soft bokeh far flake
        } else if depth < 0.72 {
            spriteIndex = 1 // soft mid flake
        } else {
            spriteIndex = 2 // crisp near flake
        }

        return Snowflake(
            x: x,
            y: spawnY,
            vx: wind * (25 + depth * 75),
            vy: fallSpeed,
            radius: max(1.4, radius),
            depth: depth,
            swayPhase: CGFloat.random(in: 0...(2 * .pi)),
            swaySpeed: CGFloat.random(in: 1.2...2.8),
            swayAmp: CGFloat.random(in: 10...28) * (0.5 + depth * 0.6),
            spriteIndex: spriteIndex,
            opacity: 0.42 + depth * 0.56
        )
    }
}

/// Short-lived snow spray / impact burst particle (can settle back onto snowdrifts!)
struct BurstParticle {
    var x: CGFloat
    var y: CGFloat
    var vx: CGFloat
    var vy: CGFloat
    var radius: CGFloat
    var life: CGFloat
    var maxLife: CGFloat
    var canDeposit: Bool

    var alpha: CGFloat {
        let ratio = life / max(maxLife, 0.01)
        // Stay crisp white during fall, gently fade only in final 25% of lifetime
        return max(0, min(1, ratio * 4.0))
    }
}

/// Sparkling magical star/frost glint when a snowman snaps together!
struct SparkleParticle {
    var x: CGFloat
    var y: CGFloat
    var vx: CGFloat
    var vy: CGFloat
    var size: CGFloat
    var life: CGFloat
    var maxLife: CGFloat
    var rotation: CGFloat
    var hueWarm: Bool
}

/// Spinning accessory (hat / carrot) that flies off when a snowman is knocked over!
struct FallingAccessory {
    enum Kind {
        case hat(HatStyle)
        case carrot
    }

    var kind: Kind
    var x: CGFloat
    var y: CGFloat
    var vx: CGFloat
    var vy: CGFloat
    var angle: CGFloat
    var angularVel: CGFloat
    var scale: CGFloat
    var life: CGFloat
    var maxLife: CGFloat
}
