import AppKit
import CoreGraphics

/// High-FPS KoiArt-inspired soft 2D renderer for falling snow, plush snowdrifts, shaded snowballs,
/// and illustrated interactive snowmen.
@MainActor
final class SnowCanvasView: NSView {
    let world: SnowWorld
    unowned let preferences: SnowPreferences
    let isPrimaryScreen: Bool

    private var flakeSprites: [CGImage] = []
    private var sphereSprite: CGImage?
    private let colorSpace = CGColorSpaceCreateDeviceRGB()

    // Cached gradients for fast 60fps rendering
    private var driftGradient: CGGradient?

    private var lastEventTime: CFTimeInterval = CACurrentMediaTime()
    private var animPhase: CGFloat = 0

    init(frame: NSRect, world: SnowWorld, preferences: SnowPreferences, isPrimaryScreen: Bool) {
        self.world = world
        self.preferences = preferences
        self.isPrimaryScreen = isPrimaryScreen
        super.init(frame: frame)

        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.isOpaque = false
        // Synchronous VSync-locked layer presentation eliminates async triple-buffer lag behind dragged windows!
        layer?.drawsAsynchronously = false

        buildSpritesAndGradients()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isOpaque: Bool { false }
    override var acceptsFirstResponder: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    // MARK: - Mouse Interaction Forwarding

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let opt = event.modifierFlags.contains(.option)
        lastEventTime = CACurrentMediaTime()
        _ = world.handleMouseDown(at: pt, optionPressed: opt, playMode: preferences.isPlayMode, preferences: preferences)
        updateCursorShape()
    }

    override func mouseDragged(with event: NSEvent) {
        let now = CACurrentMediaTime()
        let dt = CGFloat(max(1.0 / 240.0, min(0.05, now - lastEventTime)))
        lastEventTime = now
        let pt = convert(event.locationInWindow, from: nil)
        world.handleMouseDragged(to: pt, dt: dt)
        updateCursorShape()
    }

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        world.handleMouseUp(at: pt)
        updateCursorShape()
    }

    override func rightMouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let opt = event.modifierFlags.contains(.option)
        _ = world.handleRightMouseDown(at: pt, optionPressed: opt, preferences: preferences)
    }

    func updateCursorShape() {
        if preferences.isPlacingSnowplow {
            NSCursor.closedHand.set()
        } else if world.grabbedTarget != nil {
            NSCursor.closedHand.set()
        } else if world.hoveredTarget != nil {
            NSCursor.openHand.set()
        } else if preferences.isPlayMode || NSEvent.modifierFlags.contains(.option) {
            NSCursor.crosshair.set()
        }
    }

    // MARK: - Sprite & Gradient Caching

    private func buildSpritesAndGradients() {
        // 3 depth-of-field soft snowflake sprites (far dreamy bokeh, mid plush, near crisp)
        flakeSprites = [
            makeSoftFlakeSprite(size: 32, coreStop: 0.10, midAlpha: 0.42),
            makeSoftFlakeSprite(size: 32, coreStop: 0.28, midAlpha: 0.68),
            makeSoftFlakeSprite(size: 32, coreStop: 0.50, midAlpha: 0.85)
        ]

        // Plush Nordic snowdrift gradient: crisp white -> airy ice white -> gentle cool sky shadow
        let driftColors = [
            CGColor(colorSpace: colorSpace, components: [1.00, 1.00, 1.00, 0.98])!,
            CGColor(colorSpace: colorSpace, components: [0.94, 0.97, 1.00, 0.96])!,
            CGColor(colorSpace: colorSpace, components: [0.81, 0.89, 0.97, 0.94])!
        ] as CFArray
        driftGradient = CGGradient(colorsSpace: colorSpace, colors: driftColors, locations: [0.0, 0.56, 1.0])

        // Pre-rendered soft-shaded snow sphere sprite (includes gentle soft shadow & contour; zero per-frame Gaussian blur!)
        sphereSprite = makeSnowSphereSprite(size: 144)
    }

    private func makeSnowSphereSprite(size: Int) -> CGImage? {
        guard let ctx = CGContext(
            data: nil,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        let s = CGFloat(size)
        let center = CGPoint(x: s * 0.5, y: s * 0.5)
        let r = s * 0.42
        let rect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)

        // Bake soft drop shadow once into the sprite
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -s * 0.025),
            blur: s * 0.055,
            color: CGColor(colorSpace: colorSpace, components: [0.14, 0.25, 0.42, 0.24])!
        )
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.96, 0.98, 1.0, 1.0])!)
        ctx.fillEllipse(in: rect)
        ctx.restoreGState()

        // Shaded radial sphere gradient
        let ballColors = [
            CGColor(colorSpace: colorSpace, components: [1.00, 1.00, 1.00, 1.00])!,
            CGColor(colorSpace: colorSpace, components: [0.95, 0.98, 1.00, 0.99])!,
            CGColor(colorSpace: colorSpace, components: [0.78, 0.87, 0.96, 0.98])!
        ] as CFArray
        if let grad = CGGradient(colorsSpace: colorSpace, colors: ballColors, locations: [0.0, 0.58, 1.0]) {
            ctx.saveGState()
            ctx.addEllipse(in: rect)
            ctx.clip()
            let lightCenter = CGPoint(x: center.x - r * 0.30, y: center.y + r * 0.32)
            ctx.drawRadialGradient(
                grad,
                startCenter: lightCenter,
                startRadius: r * 0.06,
                endCenter: center,
                endRadius: r * 1.18,
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
            ctx.restoreGState()
        }

        // Crisp subtle rim contour for light-mode legibility
        ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [0.58, 0.72, 0.88, 0.44])!)
        ctx.setLineWidth(s * 0.016)
        ctx.strokeEllipse(in: rect)

        return ctx.makeImage()
    }

    private func makeSoftFlakeSprite(size: Int, coreStop: CGFloat, midAlpha: CGFloat) -> CGImage {
        let ctx = CGContext(
            data: nil,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        let center = CGPoint(x: CGFloat(size) * 0.5, y: CGFloat(size) * 0.5)
        let radius = CGFloat(size) * 0.48
        let colors = [
            CGColor(colorSpace: colorSpace, components: [1.0, 1.0, 1.0, 1.0])!,
            CGColor(colorSpace: colorSpace, components: [0.95, 0.98, 1.0, midAlpha])!,
            CGColor(colorSpace: colorSpace, components: [0.90, 0.95, 1.0, 0.0])!
        ] as CFArray
        let grad = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0.0, coreStop, 1.0])!
        ctx.drawRadialGradient(
            grad,
            startCenter: center,
            startRadius: 0,
            endCenter: center,
            endRadius: radius,
            options: []
        )
        return ctx.makeImage()!
    }

    // MARK: - Main Draw Pass

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        animPhase += 0.06

        ctx.clear(dirtyRect)
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)

        // 1. Distant snowflakes (behind drifts & snowmen for depth)
        drawSnowflakes(in: ctx, foreground: false)

        // 2. Accumulated plush snowdrifts on windows, Dock, and screen bottom
        for id in world.orderedSurfaceIDs {
            guard let surface = world.surfaces[id], surface.hasVisibleSnow else { continue }
            drawSnowSurface(surface, in: ctx)
        }

        // 3. Snap preview halo when hovering a dragged snowball over a stackable base
        if let preview = world.snapPreview {
            drawSnapPreview(preview, in: ctx)
        }

        // 4. Illustrated cozy snowmen
        for man in world.snowmen {
            let isHighlighted = (world.hoveredTarget == .snowman(man.id) || world.grabbedTarget == .snowman(man.id))
            drawSnowman(man, highlighted: isHighlighted, in: ctx)
        }

        // 5. Shaded rolling snowballs
        for ball in world.snowballs {
            let isHighlighted = (world.hoveredTarget == .snowball(ball.id) || world.grabbedTarget == .snowball(ball.id))
            drawSnowball(ball, highlighted: isHighlighted, in: ctx)
        }

        // 5.5 Draggable mini snowplows + placement ghost preview
        for plow in world.snowplows {
            let isHighlighted = (world.hoveredTarget == .snowplow(plow.id) || world.grabbedTarget == .snowplow(plow.id))
            drawSnowplow(plow, highlighted: isHighlighted, in: ctx)
        }
        if preferences.isPlacingSnowplow, let pt = world.plowPlacementCursor {
            drawSnowplowPlacementPreview(at: pt, facingRight: preferences.snowplowPlacementFacingRight, in: ctx)
        }

        // 6. Burst particles, sparkles, and spinning knocked-off accessories
        drawBurstParticles(in: ctx)
        drawFallingAccessories(in: ctx)
        drawSparkles(in: ctx)

        // 7. Foreground snowflakes (crisp close flakes passing in front)
        drawSnowflakes(in: ctx, foreground: true)

        // 8. Subtle mode pill banner on primary screen
        if isPrimaryScreen {
            if preferences.isPlacingSnowplow {
                drawModeBanner(
                    text: "🚜 제설차 배치  ·  원하는 창·위젯·바닥 클릭해서 놓기  (우클릭: 방향 전환 · ESC: 취소)",
                    in: ctx
                )
            } else if preferences.isPlayMode {
                drawModeBanner(
                    text: "❄️ 눈놀이 모드  ·  드래그로 눈 뭉치기·던지기·쌓기  (⌘⇧S 해제)",
                    in: ctx
                )
            }
        }
    }

    // MARK: - Snowflakes

    private func drawSnowflakes(in ctx: CGContext, foreground: Bool) {
        guard flakeSprites.count == 3 else { return }
        ctx.saveGState()
        // Pre-blurred radial bokeh sprites blit twice as fast at .low interpolation with identical visual softness
        ctx.interpolationQuality = .low
        for flake in world.snowflakes {
            let isFg = flake.depth >= 0.72
            if isFg != foreground { continue }

            let sprite = flakeSprites[min(2, max(0, flake.spriteIndex))]
            let drawR = flake.radius * (flake.spriteIndex == 0 ? 1.85 : 1.45)
            let rect = CGRect(x: flake.x - drawR, y: flake.y - drawR, width: drawR * 2, height: drawR * 2)
            ctx.setAlpha(flake.opacity)
            ctx.draw(sprite, in: rect)
        }
        ctx.restoreGState()
    }

    // MARK: - Plush KoiArt Snowdrifts

    private func drawSnowSurface(_ surface: SnowSurface, in ctx: CGContext) {
        let count = surface.binCount
        guard count >= 2, let driftGradient else { return }

        // Split into contiguous visible segments with silky frost-to-pillow fade-in (zero abrupt popping!)
        var i = 0
        while i < count {
            while i < count && (!surface.visibleMask[i] || surface.heights[i] <= 0.12) {
                i += 1
            }
            if i >= count { break }

            let segStart = max(0, i - 1)
            var j = i
            while j < count && surface.visibleMask[j] && surface.heights[j] > 0.08 {
                j += 1
            }
            let segEnd = min(count - 1, j)
            i = j + 1

            guard segEnd > segStart else { continue }

            // Compute top & base contours along ledgeY(atWorldX:) so tilted Stage Manager cards hug flush!
            var maxH: CGFloat = 0
            for k in segStart...segEnd {
                if surface.visibleMask[k] && surface.heights[k] > maxH {
                    maxH = surface.heights[k]
                }
            }
            guard maxH > 0.15 else { continue }

            // Smooth frost-to-snow maturity factor (0 -> 1 over first 4.8pt): eliminates rigid abrupt pop-in!
            let maturity = min(1.0, maxH / 4.8)
            let smoothAlpha = 0.18 + 0.82 * sqrt(maturity)
            let targetInset: CGFloat = (surface.isWindow || surface.isWidget || surface.isStageManager) ? 1.8 : 0.8
            let baseInset = targetInset * maturity

            var minBaseY: CGFloat = .greatestFiniteMagnitude
            var maxTopY: CGFloat = -.greatestFiniteMagnitude
            var pts: [CGPoint] = []
            pts.reserveCapacity(segEnd - segStart + 1)

            for k in segStart...segEnd {
                let wx = surface.worldX(forBin: k)
                let ly = surface.ledgeY(atWorldX: wx)
                let h = surface.visibleMask[k] ? surface.heights[k] : 0
                let ty = ly + h
                let by = ly - baseInset
                if by < minBaseY { minBaseY = by }
                if ty > maxTopY { maxTopY = ty }
                pts.append(CGPoint(x: wx, y: ty))
            }

            let leftX = pts.first!.x
            let rightX = pts.last!.x
            let leftBaseY = surface.ledgeY(atWorldX: leftX) - baseInset
            let rightBaseY = surface.ledgeY(atWorldX: rightX) - baseInset

            // Build smooth quadratic midpoint spline along top profile and straight sloped base edge
            let fillPath = CGMutablePath()
            let topStrokePath = CGMutablePath()

            fillPath.move(to: CGPoint(x: leftX, y: leftBaseY))
            fillPath.addLine(to: CGPoint(x: leftX, y: max(leftBaseY, pts[0].y)))
            topStrokePath.move(to: CGPoint(x: leftX, y: max(leftBaseY, pts[0].y)))

            if pts.count == 2 {
                fillPath.addLine(to: pts[1])
                topStrokePath.addLine(to: pts[1])
            } else {
                for idx in 1..<(pts.count - 1) {
                    let mid = CGPoint(
                        x: (pts[idx].x + pts[idx + 1].x) * 0.5,
                        y: (pts[idx].y + pts[idx + 1].y) * 0.5
                    )
                    fillPath.addQuadCurve(to: mid, control: pts[idx])
                    topStrokePath.addQuadCurve(to: mid, control: pts[idx])
                }
                let last = pts[pts.count - 1]
                fillPath.addLine(to: last)
                topStrokePath.addLine(to: last)
            }

            fillPath.addLine(to: CGPoint(x: rightX, y: rightBaseY))
            fillPath.closeSubpath()

            ctx.saveGState()
            ctx.setAlpha(smoothAlpha)

            // Whisper-soft contact under-shadow (gentle depth without hard edges)
            ctx.saveGState()
            ctx.translateBy(x: 0, y: -1.6)
            ctx.addPath(fillPath)
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.22, 0.34, 0.52, 0.09 * maturity])!)
            ctx.fillPath()
            ctx.restoreGState()

            // Clipped vertical velvety snow gradient
            ctx.saveGState()
            ctx.addPath(fillPath)
            ctx.clip()
            ctx.drawLinearGradient(
                driftGradient,
                start: CGPoint(x: leftX, y: maxTopY + 1),
                end: CGPoint(x: leftX, y: minBaseY),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
            ctx.restoreGState()

            // Feathered soft luminous top highlight
            ctx.saveGState()
            ctx.addPath(topStrokePath)
            ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [1.0, 1.0, 1.0, 0.72])!)
            ctx.setLineWidth(1.6)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.strokePath()

            // Subtle pastel-ice contrast veil (soft, never harsh)
            ctx.addPath(topStrokePath)
            ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [0.62, 0.76, 0.90, 0.16 * maturity])!)
            ctx.setLineWidth(0.75)
            ctx.strokePath()
            ctx.restoreGState()

            ctx.restoreGState()
        }
    }

    // MARK: - Shaded Snowballs

    private func drawSnowball(_ ball: Snowball, highlighted: Bool, in ctx: CGContext) {
        let r = ball.radius
        let sy = ball.squashY
        let sx = 1.0 / sqrt(max(0.65, sy))

        // Ground contact shadow
        if ball.isGrounded {
            ctx.saveGState()
            let shadowRect = CGRect(
                x: ball.x - r * 0.88 * sx,
                y: ball.y - r * 0.96,
                width: r * 1.76 * sx,
                height: max(4.0, r * 0.34)
            )
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.16, 0.28, 0.46, 0.20])!)
            ctx.fillEllipse(in: shadowRect)
            ctx.restoreGState()
        }

        ctx.saveGState()
        // Anchor squash & stretch at bottom of snowball
        let baseY = ball.y - r
        ctx.translateBy(x: ball.x, y: baseY)
        ctx.scaleBy(x: sx, y: sy)
        ctx.translateBy(x: 0, y: r)

        // Hover / grab interactive icy halo
        if highlighted {
            ctx.saveGState()
            let haloR = r + 3.5 + sin(animPhase * 2.2) * 1.0
            let haloRect = CGRect(x: -haloR, y: -haloR, width: haloR * 2, height: haloR * 2)
            ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [0.46, 0.78, 1.0, 0.82])!)
            ctx.setLineWidth(2.2)
            ctx.strokeEllipse(in: haloRect)
            ctx.restoreGState()
        }

        // Main shaded snow sphere
        drawShadedSnowSphere(center: .zero, radius: r, in: ctx)

        // Rotating interior snow speckles so rolling visibly spins!
        ctx.saveGState()
        ctx.addEllipse(in: CGRect(x: -r, y: -r, width: r * 2, height: r * 2))
        ctx.clip()
        for sp in ball.speckles {
            let a = sp.angle + ball.rotation
            let d = r * sp.distFactor
            let sr = max(1.2, r * sp.sizeFactor)
            let px = cos(a) * d
            let py = sin(a) * d
            if sp.isHighlight {
                ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [1.0, 1.0, 1.0, 0.65])!)
            } else {
                ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.74, 0.85, 0.96, 0.42])!)
            }
            ctx.fillEllipse(in: CGRect(x: px - sr, y: py - sr, width: sr * 2, height: sr * 2))
        }
        ctx.restoreGState()

        ctx.restoreGState()
    }

    private func drawShadedSnowSphere(center: CGPoint, radius r: CGFloat, in ctx: CGContext) {
        if let sphereSprite {
            // Sphere radius inside sprite is 0.42 of sprite width -> scale box by 1 / 0.84 ≈ 1.1905
            let halfBox = r / 0.42 * 0.5
            let spriteRect = CGRect(
                x: center.x - halfBox,
                y: center.y - halfBox,
                width: halfBox * 2,
                height: halfBox * 2
            )
            ctx.draw(sphereSprite, in: spriteRect)
            return
        }
        let rect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.95, 0.98, 1.0, 1.0])!)
        ctx.fillEllipse(in: rect)
    }

    // MARK: - Cozy Illustrated Snowman

    private func drawSnowman(_ man: Snowman, highlighted: Bool, in ctx: CGContext) {
        let scale = max(0.15, man.popScale)

        // Contact shadow beneath base
        if man.isGrounded {
            ctx.saveGState()
            let br = man.bottomRadius * scale
            let shadowRect = CGRect(x: man.x - br * 1.05, y: man.y - br * 0.14, width: br * 2.1, height: max(5, br * 0.36))
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.14, 0.26, 0.44, 0.24])!)
            ctx.fillEllipse(in: shadowRect)
            ctx.restoreGState()
        }

        ctx.saveGState()
        ctx.translateBy(x: man.x, y: man.y)
        ctx.rotate(by: -man.wobbleAngle)
        ctx.scaleBy(x: scale, y: scale)

        // Subtle interactive glow behind hovered/grabbed snowman
        if highlighted {
            ctx.saveGState()
            ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [0.45, 0.78, 1.0, 0.75])!)
            ctx.setLineWidth(2.4)
            for tier in man.tiers {
                let r = tier.radius + 3.0
                ctx.strokeEllipse(in: CGRect(x: -r, y: tier.centerOffsetY - r, width: r * 2, height: r * 2))
            }
            ctx.restoreGState()
        }

        // 1. Twig arms (drawn behind/emerging from body torso)
        let torsoTier = man.tiers.count >= 3 ? man.tiers[1] : man.tiers[0]
        drawTwigArms(torso: torsoTier, in: ctx)

        // 2. Layered snow tiers bottom -> top
        for tier in man.tiers {
            drawShadedSnowSphere(center: CGPoint(x: 0, y: tier.centerOffsetY), radius: tier.radius, in: ctx)
        }

        // 3. Coal buttons on torso
        let buttonCount = man.tiers.count >= 3 ? 3 : 2
        for b in 0..<buttonCount {
            let frac = CGFloat(b - (buttonCount - 1) / 2)
            let by = torsoTier.centerOffsetY + (man.tiers.count >= 3 ? frac * (torsoTier.radius * 0.36) : (b == 0 ? 3 : -4))
            let bx: CGFloat = man.facingRight ? torsoTier.radius * 0.08 : -torsoTier.radius * 0.08
            let br = max(1.9, torsoTier.radius * 0.115)
            drawCoalDot(at: CGPoint(x: bx, y: by), radius: br, in: ctx)
        }

        // 4. Cozy knit scarf around neck with gently swaying tails!
        let head = man.headTier
        let neckLocalY = man.neckY - man.y
        drawScarf(
            neckY: neckLocalY,
            neckWidth: head.radius * 1.45,
            palette: man.scarfPalette,
            swayPhase: man.scarfSwayPhase,
            wind: world.currentWind,
            facingRight: man.facingRight,
            in: ctx
        )

        // 5. Expressive face + carrot nose
        drawSnowmanFace(head: head, expression: man.expression, facingRight: man.facingRight, in: ctx)

        // 6. Hat / Earmuffs
        drawHat(
            style: man.hatStyle,
            headCenter: CGPoint(x: 0, y: head.centerOffsetY),
            headRadius: head.radius,
            palette: man.scarfPalette,
            in: ctx
        )

        ctx.restoreGState()
    }

    private func drawTwigArms(torso: SnowmanTier, in ctx: CGContext) {
        let r = torso.radius
        let cy = torso.centerOffsetY + r * 0.12

        ctx.saveGState()
        ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [0.43, 0.28, 0.19, 0.96])!)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        for side in [-1.0, 1.0] as [CGFloat] {
            let start = CGPoint(x: side * r * 0.78, y: cy)
            let mid = CGPoint(x: side * (r + r * 0.62), y: cy + r * 0.24)
            let tip = CGPoint(x: side * (r + r * 1.08), y: cy + r * 0.56)

            ctx.setLineWidth(max(1.8, r * 0.11))
            ctx.beginPath()
            ctx.move(to: start)
            ctx.addQuadCurve(to: tip, control: mid)
            ctx.strokePath()

            // Little twig fork fingers
            ctx.setLineWidth(max(1.3, r * 0.075))
            let forkBase = CGPoint(x: (mid.x + tip.x) * 0.52, y: (mid.y + tip.y) * 0.52)
            ctx.beginPath()
            ctx.move(to: forkBase)
            ctx.addLine(to: CGPoint(x: forkBase.x + side * r * 0.18, y: forkBase.y + r * 0.34))
            ctx.move(to: forkBase)
            ctx.addLine(to: CGPoint(x: forkBase.x + side * r * 0.30, y: forkBase.y - r * 0.06))
            ctx.strokePath()
        }
        ctx.restoreGState()
    }

    private func drawScarf(
        neckY: CGFloat,
        neckWidth: CGFloat,
        palette: ScarfPalette,
        swayPhase: CGFloat,
        wind: CGFloat,
        facingRight: Bool,
        in ctx: CGContext
    ) {
        let (pr, pg, pb) = palette.primaryRGB
        let (sr, sg, sb) = palette.stripeRGB
        let primary = CGColor(colorSpace: colorSpace, components: [pr, pg, pb, 1.0])!
        let stripe = CGColor(colorSpace: colorSpace, components: [sr, sg, sb, 0.95])!

        let bandH = max(4.6, neckWidth * 0.25)
        let tailSide: CGFloat = facingRight ? -1 : 1
        let sway = sin(swayPhase) * 3.8 + wind * 8.0

        ctx.saveGState()

        // Flowing scarf tail dangling & swaying in the breeze
        let tailStartX = tailSide * neckWidth * 0.30
        let tailStartY = neckY
        let tailLen = neckWidth * 0.72
        let tailTip = CGPoint(x: tailStartX + tailSide * 4 + sway, y: tailStartY - tailLen)
        let tailCtrl = CGPoint(x: tailStartX + tailSide * 6 + sway * 0.45, y: tailStartY - tailLen * 0.52)

        ctx.setStrokeColor(primary)
        ctx.setLineWidth(max(4.0, bandH * 0.85))
        ctx.setLineCap(.round)
        ctx.beginPath()
        ctx.move(to: CGPoint(x: tailStartX, y: tailStartY))
        ctx.addQuadCurve(to: tailTip, control: tailCtrl)
        ctx.strokePath()

        // Cute stripe accent near scarf tail tip
        ctx.setStrokeColor(stripe)
        ctx.setLineWidth(max(3.4, bandH * 0.72))
        let s1 = CGPoint(
            x: tailStartX + (tailTip.x - tailStartX) * 0.72,
            y: tailStartY + (tailTip.y - tailStartY) * 0.72
        )
        let s2 = CGPoint(
            x: tailStartX + (tailTip.x - tailStartX) * 0.86,
            y: tailStartY + (tailTip.y - tailStartY) * 0.86
        )
        ctx.beginPath()
        ctx.move(to: s1)
        ctx.addLine(to: s2)
        ctx.strokePath()

        // Main wrapped neck band
        let bandRect = CGRect(x: -neckWidth * 0.52, y: neckY - bandH * 0.5, width: neckWidth * 1.04, height: bandH)
        let bandPath = CGPath(roundedRect: bandRect, cornerWidth: bandH * 0.48, cornerHeight: bandH * 0.48, transform: nil)
        ctx.addPath(bandPath)
        ctx.setFillColor(primary)
        ctx.fillPath()

        // Knit stripes on wrapped band
        ctx.saveGState()
        ctx.addPath(bandPath)
        ctx.clip()
        ctx.setFillColor(stripe)
        let stripeW = max(1.8, neckWidth * 0.085)
        for offset in [-0.28, 0.04, 0.34] as [CGFloat] {
            ctx.fill(CGRect(x: neckWidth * offset, y: bandRect.minY, width: stripeW, height: bandH))
        }
        ctx.restoreGState()

        ctx.restoreGState()
    }

    private func drawSnowmanFace(
        head: SnowmanTier,
        expression: SnowmanExpression,
        facingRight: Bool,
        in ctx: CGContext
    ) {
        let r = head.radius
        let cy = head.centerOffsetY
        let dir: CGFloat = facingRight ? 1 : -1
        let faceShiftX = dir * r * 0.12

        // Soft rosy winter cheeks
        ctx.saveGState()
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.96, 0.55, 0.60, 0.40])!)
        let cheekR = r * 0.19
        ctx.fillEllipse(in: CGRect(x: faceShiftX - r * 0.42 - cheekR, y: cy - r * 0.10 - cheekR * 0.7, width: cheekR * 2, height: cheekR * 1.4))
        ctx.fillEllipse(in: CGRect(x: faceShiftX + r * 0.42 - cheekR, y: cy - r * 0.10 - cheekR * 0.7, width: cheekR * 2, height: cheekR * 1.4))
        ctx.restoreGState()

        // Eyes
        let eyeY = cy + r * 0.18
        let leftEye = CGPoint(x: faceShiftX - r * 0.28, y: eyeY)
        let rightEye = CGPoint(x: faceShiftX + r * 0.28, y: eyeY)
        let eyeR = max(1.6, r * 0.125)

        switch expression {
        case .happy:
            drawCoalDot(at: leftEye, radius: eyeR, in: ctx)
            drawCoalDot(at: rightEye, radius: eyeR, in: ctx)
        case .wink:
            drawCoalDot(at: facingRight ? leftEye : rightEye, radius: eyeR, in: ctx)
            let winkCenter = facingRight ? rightEye : leftEye
            ctx.saveGState()
            ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [0.16, 0.20, 0.26, 0.95])!)
            ctx.setLineWidth(max(1.4, r * 0.09))
            ctx.setLineCap(.round)
            ctx.addArc(center: CGPoint(x: winkCenter.x, y: winkCenter.y - eyeR * 0.3), radius: eyeR * 1.25, startAngle: 0.2, endAngle: .pi - 0.2, clockwise: false)
            ctx.strokePath()
            ctx.restoreGState()
        case .cozy:
            ctx.saveGState()
            ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [0.16, 0.20, 0.26, 0.95])!)
            ctx.setLineWidth(max(1.4, r * 0.09))
            ctx.setLineCap(.round)
            for pt in [leftEye, rightEye] {
                ctx.beginPath()
                ctx.addArc(center: CGPoint(x: pt.x, y: pt.y - eyeR * 0.35), radius: eyeR * 1.2, startAngle: 0.25, endAngle: .pi - 0.25, clockwise: false)
                ctx.strokePath()
            }
            ctx.restoreGState()
        case .surprised:
            drawCoalDot(at: leftEye, radius: eyeR * 1.15, in: ctx)
            drawCoalDot(at: rightEye, radius: eyeR * 1.15, in: ctx)
        }

        // Smile / mouth
        if expression == .surprised {
            drawCoalDot(at: CGPoint(x: faceShiftX, y: cy - r * 0.34), radius: max(1.5, r * 0.11), in: ctx)
        } else {
            let dotR = max(0.95, r * 0.062)
            for i in -2...2 {
                let t = CGFloat(i) / 2.0
                let mx = faceShiftX + t * r * 0.32
                let my = cy - r * 0.36 + (t * t) * r * 0.11
                drawCoalDot(at: CGPoint(x: mx, y: my), radius: dotR, in: ctx)
            }
        }

        // Tapered carrot nose!
        drawCarrot(
            origin: CGPoint(x: faceShiftX + dir * r * 0.02, y: cy - r * 0.02),
            length: r * 0.88,
            baseHalfWidth: max(2.0, r * 0.16),
            pointingRight: facingRight,
            in: ctx
        )
    }

    private func drawCoalDot(at point: CGPoint, radius r: CGFloat, in ctx: CGContext) {
        ctx.saveGState()
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.15, 0.18, 0.24, 0.96])!)
        ctx.fillEllipse(in: CGRect(x: point.x - r, y: point.y - r, width: r * 2, height: r * 2))
        // Tiny luminous specular glint
        let gr = r * 0.34
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [1.0, 1.0, 1.0, 0.72])!)
        ctx.fillEllipse(in: CGRect(x: point.x - r * 0.36 - gr * 0.5, y: point.y + r * 0.30 - gr * 0.5, width: gr, height: gr))
        ctx.restoreGState()
    }

    private func drawCarrot(
        origin: CGPoint,
        length: CGFloat,
        baseHalfWidth: CGFloat,
        pointingRight: Bool,
        in ctx: CGContext
    ) {
        let dir: CGFloat = pointingRight ? 1 : -1
        let path = CGMutablePath()
        path.move(to: CGPoint(x: origin.x, y: origin.y + baseHalfWidth))
        path.addQuadCurve(
            to: CGPoint(x: origin.x + dir * length, y: origin.y - baseHalfWidth * 0.15),
            control: CGPoint(x: origin.x + dir * length * 0.55, y: origin.y + baseHalfWidth * 0.65)
        )
        path.addQuadCurve(
            to: CGPoint(x: origin.x, y: origin.y - baseHalfWidth),
            control: CGPoint(x: origin.x + dir * length * 0.55, y: origin.y - baseHalfWidth * 0.85)
        )
        path.addArc(center: origin, radius: baseHalfWidth, startAngle: -.pi * 0.5, endAngle: .pi * 0.5, clockwise: pointingRight)
        path.closeSubpath()

        ctx.saveGState()
        ctx.addPath(path)
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.95, 0.48, 0.17, 1.0])!)
        ctx.fillPath()

        // Warm highlight along upper edge of carrot
        ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [1.0, 0.74, 0.44, 0.75])!)
        ctx.setLineWidth(max(0.8, baseHalfWidth * 0.32))
        ctx.setLineCap(.round)
        ctx.beginPath()
        ctx.move(to: CGPoint(x: origin.x + dir * length * 0.12, y: origin.y + baseHalfWidth * 0.42))
        ctx.addLine(to: CGPoint(x: origin.x + dir * length * 0.62, y: origin.y + baseHalfWidth * 0.14))
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func drawHat(
        style: HatStyle,
        headCenter: CGPoint,
        headRadius r: CGFloat,
        palette: ScarfPalette,
        in ctx: CGContext
    ) {
        let topY = headCenter.y + r * 0.74
        let (pr, pg, pb) = palette.primaryRGB
        let (sr, sg, sb) = palette.stripeRGB

        ctx.saveGState()
        ctx.translateBy(x: headCenter.x, y: topY)

        switch style {
        case .none:
            break

        case .beanie:
            // Snug knit dome
            let domeW = r * 1.72
            let domeH = r * 1.15
            let domePath = CGMutablePath()
            domePath.addArc(center: CGPoint(x: 0, y: 0), radius: domeW * 0.5, startAngle: 0, endAngle: .pi, clockwise: false)
            domePath.closeSubpath()
            ctx.addPath(domePath)
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [pr, pg, pb, 1.0])!)
            ctx.fillPath()

            // Ribbed knit cuff
            let cuffH = max(4.2, r * 0.34)
            let cuffRect = CGRect(x: -domeW * 0.54, y: -cuffH * 0.35, width: domeW * 1.08, height: cuffH)
            let cuffPath = CGPath(roundedRect: cuffRect, cornerWidth: cuffH * 0.45, cornerHeight: cuffH * 0.45, transform: nil)
            ctx.addPath(cuffPath)
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [sr, sg, sb, 1.0])!)
            ctx.fillPath()

            ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [pr, pg, pb, 0.35])!)
            ctx.setLineWidth(1.0)
            ctx.addPath(cuffPath)
            ctx.strokePath()

            // Fluffy white pom-pom
            let pomR = max(3.6, r * 0.30)
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.99, 0.99, 1.0, 1.0])!)
            ctx.fillEllipse(in: CGRect(x: -pomR, y: domeH * 0.72 - pomR * 0.4, width: pomR * 2, height: pomR * 2))
            ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [0.70, 0.78, 0.88, 0.5])!)
            ctx.setLineWidth(0.8)
            ctx.strokeEllipse(in: CGRect(x: -pomR, y: domeH * 0.72 - pomR * 0.4, width: pomR * 2, height: pomR * 2))

        case .topHat:
            ctx.rotate(by: -0.07)
            let brimW = r * 2.15
            let brimH = max(3.4, r * 0.24)
            let crownW = r * 1.38
            let crownH = r * 1.18

            // Brim
            let brimRect = CGRect(x: -brimW * 0.5, y: -brimH * 0.3, width: brimW, height: brimH)
            let brimPath = CGPath(roundedRect: brimRect, cornerWidth: brimH * 0.5, cornerHeight: brimH * 0.5, transform: nil)
            ctx.addPath(brimPath)
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.16, 0.18, 0.23, 1.0])!)
            ctx.fillPath()

            // Crown
            let crownRect = CGRect(x: -crownW * 0.5, y: brimH * 0.2, width: crownW, height: crownH)
            let crownPath = CGPath(roundedRect: crownRect, cornerWidth: 3.0, cornerHeight: 3.0, transform: nil)
            ctx.addPath(crownPath)
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.20, 0.23, 0.29, 1.0])!)
            ctx.fillPath()

            // Ribbon band
            let bandH = max(3.0, crownH * 0.23)
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.85, 0.22, 0.26, 1.0])!)
            ctx.fill(CGRect(x: -crownW * 0.5, y: brimH * 0.35, width: crownW, height: bandH))

            // Subtle glossy sheen
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [1.0, 1.0, 1.0, 0.14])!)
            ctx.fill(CGRect(x: -crownW * 0.36, y: brimH * 0.35 + bandH, width: crownW * 0.18, height: crownH - bandH - 2))

        case .earmuffs:
            // Top headband arc
            let bandR = r * 1.04
            ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [pr, pg, pb, 1.0])!)
            ctx.setLineWidth(max(2.6, r * 0.18))
            ctx.setLineCap(.round)
            ctx.addArc(center: CGPoint(x: 0, y: -r * 0.74), radius: bandR, startAngle: 0.08, endAngle: .pi - 0.08, clockwise: false)
            ctx.strokePath()

            // Fluffy ear puffs
            let puffR = max(4.2, r * 0.38)
            for side in [-1.0, 1.0] as [CGFloat] {
                let px = side * r * 1.02
                let py = -r * 0.70
                ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [pr, pg, pb, 1.0])!)
                ctx.fillEllipse(in: CGRect(x: px - puffR, y: py - puffR, width: puffR * 2, height: puffR * 2))
                ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [sr, sg, sb, 0.55])!)
                ctx.fillEllipse(in: CGRect(x: px - puffR * 0.55, y: py - puffR * 0.45, width: puffR * 1.1, height: puffR * 1.1))
            }

        case .santaHat:
            let w = r * 1.75
            let h = r * 1.35
            let capPath = CGMutablePath()
            capPath.move(to: CGPoint(x: -w * 0.48, y: 0))
            capPath.addQuadCurve(to: CGPoint(x: w * 0.52, y: h * 0.72), control: CGPoint(x: -w * 0.05, y: h * 1.28))
            capPath.addQuadCurve(to: CGPoint(x: w * 0.48, y: 0), control: CGPoint(x: w * 0.42, y: h * 0.35))
            capPath.closeSubpath()
            ctx.addPath(capPath)
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.86, 0.18, 0.22, 1.0])!)
            ctx.fillPath()

            // Fluffy white fur trim
            let trimH = max(4.4, r * 0.36)
            let trimRect = CGRect(x: -w * 0.56, y: -trimH * 0.35, width: w * 1.12, height: trimH)
            let trimPath = CGPath(roundedRect: trimRect, cornerWidth: trimH * 0.5, cornerHeight: trimH * 0.5, transform: nil)
            ctx.addPath(trimPath)
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [1.0, 1.0, 1.0, 1.0])!)
            ctx.fillPath()

            // Bobble tip
            let bobR = max(3.6, r * 0.28)
            ctx.fillEllipse(in: CGRect(x: w * 0.52 - bobR, y: h * 0.72 - bobR, width: bobR * 2, height: bobR * 2))
        }

        ctx.restoreGState()
    }

    // MARK: - Snap Preview, Burst Particles, Accessories & Sparkles

    private func drawSnapPreview(_ preview: SnapPreview, in ctx: CGContext) {
        let pulse = 1.0 + sin(animPhase * 2.8) * 0.07
        let r = preview.radius * pulse
        let rect = CGRect(x: preview.center.x - r, y: preview.center.y - r, width: r * 2, height: r * 2)

        ctx.saveGState()
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.55, 0.85, 1.0, 0.16])!)
        ctx.fillEllipse(in: rect)

        ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [0.35, 0.74, 1.0, 0.90])!)
        ctx.setLineWidth(2.0)
        ctx.setLineDash(phase: animPhase * 6, lengths: [5, 4])
        ctx.strokeEllipse(in: rect)
        ctx.restoreGState()
    }

    private func drawBurstParticles(in ctx: CGContext) {
        guard !world.burstParticles.isEmpty else { return }
        ctx.saveGState()
        for p in world.burstParticles {
            let a = p.alpha
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.97, 0.99, 1.0, a * 0.92])!)
            let r = p.radius * (0.55 + 0.45 * a)
            ctx.fillEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2))
        }
        ctx.restoreGState()
    }

    private func drawSparkles(in ctx: CGContext) {
        guard !world.sparkles.isEmpty else { return }
        ctx.saveGState()
        for s in world.sparkles {
            let alpha = max(0, min(1, s.life / s.maxLife))
            let sz = s.size * (0.4 + 0.6 * sin(alpha * .pi))
            ctx.saveGState()
            ctx.translateBy(x: s.x, y: s.y)
            ctx.rotate(by: s.rotation)
            if s.hueWarm {
                ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [1.0, 0.92, 0.56, alpha])!)
            } else {
                ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.80, 0.95, 1.0, alpha])!)
            }
            // 4-point star sparkle
            let path = CGMutablePath()
            path.move(to: CGPoint(x: 0, y: sz))
            path.addQuadCurve(to: CGPoint(x: sz, y: 0), control: CGPoint(x: sz * 0.16, y: sz * 0.16))
            path.addQuadCurve(to: CGPoint(x: 0, y: -sz), control: CGPoint(x: sz * 0.16, y: -sz * 0.16))
            path.addQuadCurve(to: CGPoint(x: -sz, y: 0), control: CGPoint(x: -sz * 0.16, y: -sz * 0.16))
            path.addQuadCurve(to: CGPoint(x: 0, y: sz), control: CGPoint(x: -sz * 0.16, y: sz * 0.16))
            path.closeSubpath()
            ctx.addPath(path)
            ctx.fillPath()
            ctx.restoreGState()
        }
        ctx.restoreGState()
    }

    private func drawFallingAccessories(in ctx: CGContext) {
        guard !world.fallingAccessories.isEmpty else { return }
        for acc in world.fallingAccessories {
            let alpha = max(0, min(1, acc.life / acc.maxLife))
            ctx.saveGState()
            ctx.setAlpha(alpha)
            ctx.translateBy(x: acc.x, y: acc.y)
            ctx.rotate(by: acc.angle)
            switch acc.kind {
            case .hat(let style):
                drawHat(
                    style: style,
                    headCenter: CGPoint(x: 0, y: -12 * acc.scale),
                    headRadius: 15 * acc.scale,
                    palette: .crimson,
                    in: ctx
                )
            case .carrot:
                drawCarrot(
                    origin: CGPoint(x: -5 * acc.scale, y: 0),
                    length: 14 * acc.scale,
                    baseHalfWidth: 2.6 * acc.scale,
                    pointingRight: true,
                    in: ctx
                )
            }
            ctx.restoreGState()
        }
    }

    // MARK: - Cute Illustrated Mini Snowplow

    private func drawSnowplowPlacementPreview(at point: CGPoint, facingRight: Bool, in ctx: CGContext) {
        let preview = Snowplow(x: point.x, y: point.y, facingRight: facingRight)
        preview.beaconPhase = animPhase * 2.4
        preview.fadeAlpha = 0.86

        // Subtle vertical drop guide arrow under cursor
        ctx.saveGState()
        let guideLen: CGFloat = 34 + sin(animPhase * 2.5) * 4
        ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [1.0, 0.72, 0.25, 0.78])!)
        ctx.setLineWidth(2.0)
        ctx.setLineDash(phase: -animPhase * 8, lengths: [4, 4])
        ctx.beginPath()
        ctx.move(to: CGPoint(x: point.x, y: point.y - 4))
        ctx.addLine(to: CGPoint(x: point.x, y: point.y - guideLen))
        ctx.strokePath()
        ctx.setLineDash(phase: 0, lengths: [])
        ctx.beginPath()
        ctx.move(to: CGPoint(x: point.x - 5, y: point.y - guideLen + 5))
        ctx.addLine(to: CGPoint(x: point.x, y: point.y - guideLen))
        ctx.addLine(to: CGPoint(x: point.x + 5, y: point.y - guideLen + 5))
        ctx.strokePath()
        ctx.restoreGState()

        drawSnowplow(preview, highlighted: true, in: ctx)
    }

    private func drawSnowplow(_ plow: Snowplow, highlighted: Bool, in ctx: CGContext) {
        let dir: CGFloat = plow.facingRight ? 1.0 : -1.0
        let sy = plow.squashY
        let sx = 1.0 / sqrt(max(0.65, sy))
        let rumbleY = (plow.isGrounded && !plow.isGrabbed)
            ? sin(plow.engineRumblePhase) * (0.45 + plow.bladeLoad * 0.65)
            : 0

        ctx.saveGState()
        ctx.setAlpha(max(0, min(1, plow.fadeAlpha)))

        // Ground contact shadow
        if plow.isGrounded {
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.12, 0.22, 0.38, 0.24])!)
            ctx.fillEllipse(in: CGRect(x: plow.x - 27, y: plow.y - 2.5, width: 54, height: 6))
        }

        ctx.translateBy(x: plow.x, y: plow.y + rumbleY)
        ctx.scaleBy(x: dir * sx, y: sy)

        // Interactive hover / grab glowing ring
        if highlighted {
            let haloRect = CGRect(x: -29, y: -3, width: 64, height: 36)
            let haloPath = CGPath(roundedRect: haloRect, cornerWidth: 11, cornerHeight: 11, transform: nil)
            ctx.saveGState()
            ctx.addPath(haloPath)
            ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [1.0, 0.76, 0.28, 0.90])!)
            ctx.setLineWidth(2.2)
            ctx.strokePath()
            ctx.restoreGState()
        }

        // 1. Warm golden headlight beam projecting onto snow ahead!
        let beamPath = CGMutablePath()
        beamPath.move(to: CGPoint(x: 18, y: 12))
        beamPath.addLine(to: CGPoint(x: 56, y: 20))
        beamPath.addLine(to: CGPoint(x: 56, y: 1))
        beamPath.addLine(to: CGPoint(x: 18, y: 8))
        beamPath.closeSubpath()
        ctx.saveGState()
        ctx.addPath(beamPath)
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [1.0, 0.92, 0.56, 0.22])!)
        ctx.fillPath()
        ctx.restoreGState()

        // 2. Chassis undercarriage
        let chassis = CGPath(roundedRect: CGRect(x: -21, y: 4.5, width: 41, height: 5.5), cornerWidth: 2.5, cornerHeight: 2.5, transform: nil)
        ctx.addPath(chassis)
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.22, 0.25, 0.31, 1.0])!)
        ctx.fillPath()

        // 3. Rear mini snow/salt hopper bed
        let bedPath = CGPath(roundedRect: CGRect(x: -21.5, y: 9.0, width: 22.0, height: 9.5), cornerWidth: 2.5, cornerHeight: 2.5, transform: nil)
        ctx.addPath(bedPath)
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.85, 0.32, 0.16, 1.0])!)
        ctx.fillPath()
        // Tiny frosted snow mound inside the hopper
        let hopperSnow = CGMutablePath()
        hopperSnow.move(to: CGPoint(x: -20, y: 18.2))
        hopperSnow.addQuadCurve(to: CGPoint(x: -1, y: 18.2), control: CGPoint(x: -10.5, y: 24.0))
        hopperSnow.closeSubpath()
        ctx.addPath(hopperSnow)
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.97, 0.99, 1.0, 0.96])!)
        ctx.fillPath()
        // Bed accent stripe
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.98, 0.78, 0.24, 0.95])!)
        ctx.fill(CGRect(x: -21, y: 11.2, width: 21, height: 2.2))

        // 4. Cozy rounded cab (winter orange-vermilion)
        let cabRect = CGRect(x: -1.5, y: 8.5, width: 20.5, height: 17.0)
        let cabPath = CGPath(roundedRect: cabRect, cornerWidth: 4.5, cornerHeight: 4.5, transform: nil)
        ctx.addPath(cabPath)
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.94, 0.42, 0.18, 1.0])!)
        ctx.fillPath()
        ctx.addPath(cabPath)
        ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [0.65, 0.22, 0.08, 0.55])!)
        ctx.setLineWidth(1.0)
        ctx.strokePath()

        // Cab windshield glass (cozy ice-sky blue + specular sheen)
        let winRect = CGRect(x: 4.5, y: 14.8, width: 12.2, height: 8.2)
        let winPath = CGPath(roundedRect: winRect, cornerWidth: 2.5, cornerHeight: 2.5, transform: nil)
        ctx.addPath(winPath)
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.74, 0.90, 1.0, 0.96])!)
        ctx.fillPath()
        ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [1.0, 1.0, 1.0, 0.75])!)
        ctx.setLineWidth(1.5)
        ctx.beginPath()
        ctx.move(to: CGPoint(x: 7.0, y: 21.5))
        ctx.addLine(to: CGPoint(x: 11.2, y: 16.2))
        ctx.strokePath()

        // Warm glowing front headlight
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [1.0, 0.95, 0.65, 1.0])!)
        ctx.fillEllipse(in: CGRect(x: 16.5, y: 9.2, width: 4.0, height: 4.0))

        // 5. Blinking amber warning beacon on top of cab!
        let beaconPulse = 0.5 + 0.5 * sin(plow.beaconPhase)
        let beaconCenter = CGPoint(x: 7.5, y: 27.6)
        // Soft pulsing glow halo
        let glowR = 5.5 + beaconPulse * 5.0
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [1.0, 0.76, 0.16, 0.18 + beaconPulse * 0.34])!)
        ctx.fillEllipse(in: CGRect(x: beaconCenter.x - glowR, y: beaconCenter.y - glowR, width: glowR * 2, height: glowR * 2))
        // Beacon dome
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [1.0, 0.68 + beaconPulse * 0.25, 0.12, 1.0])!)
        ctx.fillEllipse(in: CGRect(x: beaconCenter.x - 2.6, y: 25.2, width: 5.2, height: 4.6))

        // 6. Hydraulic push arm + curved steel front snowplow blade!
        ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [0.30, 0.35, 0.42, 1.0])!)
        ctx.setLineWidth(2.6)
        ctx.setLineCap(.round)
        ctx.beginPath()
        ctx.move(to: CGPoint(x: 18.0, y: 7.2))
        ctx.addLine(to: CGPoint(x: 24.5, y: 7.6))
        ctx.strokePath()

        // Curved steel blade scooping snow
        let bladeTilt = plow.bladeLoad * 0.08
        ctx.saveGState()
        ctx.translateBy(x: 24.5, y: 2.0)
        ctx.rotate(by: -bladeTilt)

        let bladePath = CGMutablePath()
        bladePath.move(to: CGPoint(x: 0.0, y: 0.0))
        bladePath.addQuadCurve(to: CGPoint(x: 7.8, y: 15.0), control: CGPoint(x: 2.2, y: 8.5))
        bladePath.addLine(to: CGPoint(x: 4.0, y: 15.8))
        bladePath.addQuadCurve(to: CGPoint(x: -2.6, y: 1.4), control: CGPoint(x: -0.8, y: 8.8))
        bladePath.closeSubpath()

        ctx.addPath(bladePath)
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.82, 0.88, 0.94, 1.0])!)
        ctx.fillPath()
        ctx.addPath(bladePath)
        ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [0.32, 0.40, 0.50, 0.85])!)
        ctx.setLineWidth(1.0)
        ctx.strokePath()

        // Safety yellow accent along upper blade edge
        ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [1.0, 0.80, 0.14, 1.0])!)
        ctx.setLineWidth(2.2)
        ctx.beginPath()
        ctx.move(to: CGPoint(x: 2.4, y: 11.2))
        ctx.addLine(to: CGPoint(x: 6.4, y: 14.8))
        ctx.strokePath()
        ctx.restoreGState()

        // 7. Spinning rubber wheels with hubcaps
        let wheelCenters: [CGPoint] = [CGPoint(x: -13.0, y: 5.5), CGPoint(x: 11.0, y: 5.5)]
        for wc in wheelCenters {
            let wr: CGFloat = 5.6
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.16, 0.19, 0.24, 1.0])!)
            ctx.fillEllipse(in: CGRect(x: wc.x - wr, y: wc.y - wr, width: wr * 2, height: wr * 2))

            let hr: CGFloat = 2.8
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.85, 0.89, 0.94, 1.0])!)
            ctx.fillEllipse(in: CGRect(x: wc.x - hr, y: wc.y - hr, width: hr * 2, height: hr * 2))

            // Rotating wheel spoke mark so rolling visibly turns the tires!
            let a = plow.wheelAngle * dir
            ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [0.35, 0.40, 0.48, 0.9])!)
            ctx.setLineWidth(1.1)
            ctx.beginPath()
            ctx.move(to: CGPoint(x: wc.x + cos(a) * hr, y: wc.y + sin(a) * hr))
            ctx.addLine(to: CGPoint(x: wc.x - cos(a) * hr, y: wc.y - sin(a) * hr))
            ctx.strokePath()
        }

        ctx.restoreGState()
    }

    private func drawModeBanner(text rawText: String, in ctx: CGContext) {
        let text = rawText as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        let textSize = text.size(withAttributes: attrs)
        let padX: CGFloat = 16
        let padY: CGFloat = 7
        let pillW = textSize.width + padX * 2
        let pillH = textSize.height + padY * 2
        let pillX = (bounds.width - pillW) * 0.5
        let pillY = bounds.height - 74

        let rect = CGRect(x: pillX, y: pillY, width: pillW, height: pillH)
        let path = CGPath(roundedRect: rect, cornerWidth: pillH * 0.5, cornerHeight: pillH * 0.5, transform: nil)

        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -3),
            blur: 10,
            color: CGColor(colorSpace: colorSpace, components: [0, 0, 0, 0.25])!
        )
        ctx.addPath(path)
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.10, 0.18, 0.30, 0.80])!)
        ctx.fillPath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(path)
        ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [0.65, 0.85, 1.0, 0.55])!)
        ctx.setLineWidth(1.0)
        ctx.strokePath()
        ctx.restoreGState()

        NSGraphicsContext.saveGraphicsState()
        text.draw(
            at: CGPoint(x: pillX + padX, y: pillY + padY),
            withAttributes: attrs
        )
        NSGraphicsContext.restoreGraphicsState()
    }
}
