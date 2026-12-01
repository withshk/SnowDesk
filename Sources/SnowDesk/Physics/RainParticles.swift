import CoreGraphics
import Foundation

/// Falling multi-depth parallax raindrop aligned along its velocity vector
struct Raindrop {
    var x: CGFloat
    var y: CGFloat
    var vx: CGFloat
    var vy: CGFloat
    var length: CGFloat
    var thickness: CGFloat
    /// 0.0 = distant misty drizzle, 1.0 = crisp foreground raindrop
    var depth: CGFloat
    var opacity: CGFloat

    static func spawn(screenWidth: CGFloat, spawnY: CGFloat, wind: CGFloat, intensity: SnowIntensity) -> Raindrop {
        let depth = CGFloat.random(in: 0.18...1.0)
        let speedScale: CGFloat = (intensity == .blizzard ? 1.25 : (intensity == .heavy ? 1.12 : 1.0))
        let fallSpeed = -(460.0 + depth * 520.0 + CGFloat.random(in: -40...70)) * speedScale
        let windVx = wind * (140.0 + depth * 290.0) + CGFloat.random(in: -12...12)
        let extraMargin = abs(wind) * 420.0 + 80.0
        let x = CGFloat.random(in: -extraMargin...(screenWidth + extraMargin))

        let length = (10.0 + depth * 22.0) * speedScale
        let thickness = 0.75 + depth * 1.15
        let opacity = 0.22 + depth * 0.56

        return Raindrop(
            x: x,
            y: spawnY,
            vx: windVx,
            vy: fallSpeed,
            length: length,
            thickness: thickness,
            depth: depth,
            opacity: opacity
        )
    }
}

/// Tiny glistening water droplet arcing up from a rain impact or cursor splash
struct RainSplashDrop {
    var x: CGFloat
    var y: CGFloat
    var vx: CGFloat
    var vy: CGFloat
    var radius: CGFloat
    var life: CGFloat
    var maxLife: CGFloat

    var alpha: CGFloat {
        max(0, min(1, life / max(maxLife, 0.01)))
    }
}

/// Expanding horizontal water ripple ring along a wet window, widget, Dock, or floor surface
struct RainRipple {
    var x: CGFloat
    var y: CGFloat
    var radius: CGFloat
    var maxRadius: CGFloat
    var life: CGFloat
    var maxLife: CGFloat

    var progress: CGFloat {
        1.0 - max(0, min(1, life / max(maxLife, 0.01)))
    }
}

/// Atmospheric jagged forked lightning bolt + soft eye-friendly sky veil
struct LightningBolt {
    var mainSegments: [(CGPoint, CGPoint)]
    var branchSegments: [(CGPoint, CGPoint)]
    var life: CGFloat
    var maxLife: CGFloat
    var peakVeilAlpha: CGFloat

    var intensity: CGFloat {
        let t = 1.0 - max(0, min(1, life / max(maxLife, 0.01)))
        // Classic natural double-flicker lightning envelope!
        if t < 0.14 {
            return t / 0.14
        } else if t < 0.26 {
            return 0.45 + 0.55 * (1.0 - (t - 0.14) / 0.12)
        } else if t < 0.36 {
            return 0.45 + 0.50 * ((t - 0.26) / 0.10)
        } else {
            return max(0, 0.95 * (1.0 - (t - 0.36) / 0.64))
        }
    }

    static func generate(bounds: CGSize) -> LightningBolt {
        let startX = CGFloat.random(in: bounds.width * 0.14 ... bounds.width * 0.86)
        let startY = bounds.height + 10
        let endY = bounds.height * CGFloat.random(in: 0.26 ... 0.58)

        var main: [(CGPoint, CGPoint)] = []
        var branches: [(CGPoint, CGPoint)] = []

        let steps = Int.random(in: 10...15)
        var cur = CGPoint(x: startX, y: startY)
        let stepY = (startY - endY) / CGFloat(steps)

        for i in 0..<steps {
            let next = CGPoint(
                x: cur.x + CGFloat.random(in: -34...34),
                y: cur.y - stepY * CGFloat.random(in: 0.82...1.18)
            )
            main.append((cur, next))

            // Spawn 1–2 delicate side forks in the middle section
            if i >= 2 && i <= steps - 3 && CGFloat.random(in: 0...1) < 0.36 {
                var bCur = next
                let bDir: CGFloat = Bool.random() ? 1 : -1
                let bSteps = Int.random(in: 3...5)
                for _ in 0..<bSteps {
                    let bNext = CGPoint(
                        x: bCur.x + bDir * CGFloat.random(in: 12...30) + CGFloat.random(in: -8...8),
                        y: bCur.y - stepY * CGFloat.random(in: 0.55...0.95)
                    )
                    branches.append((bCur, bNext))
                    bCur = bNext
                }
            }
            cur = next
        }

        return LightningBolt(
            mainSegments: main,
            branchSegments: branches,
            life: 0.44,
            maxLife: 0.44,
            peakVeilAlpha: 0.16
        )
    }
}

/// A real 3D-refracting raindrop bead clinging to or trickling down an open window/widget glass pane.
/// Anchored in surface-local coordinates so it rides 1:1 with dragged windows at 120Hz ProMotion!
struct GlassDroplet {
    var surfaceID: SurfaceID
    /// Offset from `surface.rect.minX`
    var localX: CGFloat
    /// Offset from `surface.rect.minY`
    var localY: CGFloat
    /// Bead radius in points (2.0...6.2)
    var radius: CGFloat
    /// Downward trickle speed (0 while clinging stationary, negative while running down glass)
    var vy: CGFloat
    var wobblePhase: CGFloat
    var wobbleSpeed: CGFloat
    /// Recent local trail points left behind as a trickling bead runs down glass
    var trail: [CGPoint]
    var fadeAlpha: CGFloat
    var isFadingOut: Bool
    /// Subtle vertical elongation ratio when sliding down glass
    var stretchY: CGFloat {
        1.06 + min(0.38, abs(vy) / 180.0)
    }
}

/// Short-lived specular light glint where a raindrop hits a wet window edge or pane
struct GlassGlint {
    var x: CGFloat
    var y: CGFloat
    var radius: CGFloat
    var life: CGFloat
    var maxLife: CGFloat

    var alpha: CGFloat {
        let t = max(0, min(1, life / max(maxLife, 0.01)))
        return sin(t * .pi)
    }
}

/// Glossy squeegee wipe animation sweeping top-to-bottom when the user clicks "물기 닦기"
struct WipeSweepState {
    var y: CGFloat
    var prevY: CGFloat
    var speed: CGFloat
}
