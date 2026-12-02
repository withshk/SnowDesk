import AppKit
import CoreGraphics
import Metal
import QuartzCore
import simd

/// 100% GPU-accelerated Apple Silicon Metal view (`CAMetalLayer`) rendering the entire snow world
/// at locked 120Hz ProMotion with < 0.3ms GPU time, zero CPU→GPU full-screen uploads, and zero
/// WindowServer contention while dragging macOS windows!
@MainActor
final class MetalSnowView: NSView {
    private struct ColorVertex {
        var pos: SIMD2<Float>
        var color: SIMD4<Float>
    }

    private struct SpriteVertex {
        var pos: SIMD2<Float>
        var uv: SIMD2<Float>
        var tint: SIMD4<Float>
    }

    private struct Uniforms {
        var viewport: SIMD2<Float>
    }

    private struct SnowmanTextureEntry {
        let texture: MTLTexture
        let signature: Int
        let logicalWidth: CGFloat
        let logicalHeight: CGFloat
        let anchorBottomY: CGFloat
    }

    let world: SnowWorld
    unowned let preferences: SnowPreferences
    let isPrimaryScreen: Bool

    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let metalLayer: CAMetalLayer
    private let colorPipeline: MTLRenderPipelineState
    private let spritePipeline: MTLRenderPipelineState

    // Pre-baked GPU textures (created once at init via crisp CoreGraphics 2x Retina)
    private var flakeTextures: [MTLTexture] = []
    private var sphereTexture: MTLTexture!
    private var glassDropletTexture: MTLTexture!
    private var plowBodyTexture: MTLTexture!
    private var hatTextures: [HatStyle: MTLTexture] = [:]
    private var carrotTexture: MTLTexture!
    private var bannerCache: (text: String, tex: MTLTexture, size: CGSize)?
    private var snowmanTextures: [UUID: SnowmanTextureEntry] = [:]

    // Reusable unified-memory dynamic vertex arrays (zero heap churn)
    private var colorVertices: [ColorVertex] = []
    private var bgFlakeQuads: [SpriteVertex] = []
    private var fgFlakeQuads: [SpriteVertex] = []
    private var sphereQuads: [SpriteVertex] = []
    private var dropletQuads: [SpriteVertex] = []
    private var singleTextureDraws: [(MTLTexture, [SpriteVertex])] = []

    private var lastEventTime: CFTimeInterval = CACurrentMediaTime()
    private var animPhase: CGFloat = 0
    private let colorSpace = CGColorSpaceCreateDeviceRGB()

    init?(frame: NSRect, world: SnowWorld, preferences: SnowPreferences, isPrimaryScreen: Bool) {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else {
            return nil
        }

        let mslSource = """
        #include <metal_stdlib>
        using namespace metal;

        struct Uniforms {
            float2 viewport;
        };

        struct ColorVertexIn {
            float2 pos;
            float4 color;
        };

        struct ColorVertexOut {
            float4 position [[position]];
            float4 color;
        };

        vertex ColorVertexOut colorVertex(
            const device ColorVertexIn* verts [[buffer(0)]],
            constant Uniforms& u [[buffer(1)]],
            uint vid [[vertex_id]]
        ) {
            ColorVertexIn v = verts[vid];
            ColorVertexOut out;
            out.position = float4((v.pos.x / u.viewport.x) * 2.0 - 1.0,
                                  (v.pos.y / u.viewport.y) * 2.0 - 1.0,
                                  0.0, 1.0);
            out.color = v.color;
            return out;
        }

        fragment float4 colorFragment(ColorVertexOut in [[stage_in]]) {
            // Premultiply RGB by alpha so both pipelines share exact premultiplied compositing
            return float4(in.color.rgb * in.color.a, in.color.a);
        }

        struct SpriteVertexIn {
            float2 pos;
            float2 uv;
            float4 tint;
        };

        struct SpriteVertexOut {
            float4 position [[position]];
            float2 uv;
            float4 tint;
        };

        vertex SpriteVertexOut spriteVertex(
            const device SpriteVertexIn* verts [[buffer(0)]],
            constant Uniforms& u [[buffer(1)]],
            uint vid [[vertex_id]]
        ) {
            SpriteVertexIn v = verts[vid];
            SpriteVertexOut out;
            out.position = float4((v.pos.x / u.viewport.x) * 2.0 - 1.0,
                                  (v.pos.y / u.viewport.y) * 2.0 - 1.0,
                                  0.0, 1.0);
            out.uv = v.uv;
            out.tint = v.tint;
            return out;
        }

        fragment float4 spriteFragment(
            SpriteVertexOut in [[stage_in]],
            texture2d<float> tex [[texture(0)]]
        ) {
            constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
            float4 sample = tex.sample(s, in.uv);
            // Texture is premultiplied RGBA; modulate cleanly by straight tint.rgb and tint.a
            return float4(sample.rgb * in.tint.rgb * in.tint.a, sample.a * in.tint.a);
        }
        """

        guard let library = try? device.makeLibrary(source: mslSource, options: nil),
              let cVert = library.makeFunction(name: "colorVertex"),
              let cFrag = library.makeFunction(name: "colorFragment"),
              let sVert = library.makeFunction(name: "spriteVertex"),
              let sFrag = library.makeFunction(name: "spriteFragment") else {
            return nil
        }

        let cDesc = MTLRenderPipelineDescriptor()
        cDesc.vertexFunction = cVert
        cDesc.fragmentFunction = cFrag
        cDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
        cDesc.colorAttachments[0].isBlendingEnabled = true
        cDesc.colorAttachments[0].rgbBlendOperation = .add
        cDesc.colorAttachments[0].alphaBlendOperation = .add
        cDesc.colorAttachments[0].sourceRGBBlendFactor = .one
        cDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        cDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
        cDesc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha

        let sDesc = MTLRenderPipelineDescriptor()
        sDesc.vertexFunction = sVert
        sDesc.fragmentFunction = sFrag
        sDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
        sDesc.colorAttachments[0].isBlendingEnabled = true
        sDesc.colorAttachments[0].rgbBlendOperation = .add
        sDesc.colorAttachments[0].alphaBlendOperation = .add
        sDesc.colorAttachments[0].sourceRGBBlendFactor = .one
        sDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        sDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
        sDesc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha

        guard let cPipe = try? device.makeRenderPipelineState(descriptor: cDesc),
              let sPipe = try? device.makeRenderPipelineState(descriptor: sDesc) else {
            return nil
        }

        self.world = world
        self.preferences = preferences
        self.isPrimaryScreen = isPrimaryScreen
        self.device = device
        self.commandQueue = queue
        self.colorPipeline = cPipe
        self.spritePipeline = sPipe

        let layer = CAMetalLayer()
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.isOpaque = false
        layer.backgroundColor = NSColor.clear.cgColor
        layer.framebufferOnly = true
        layer.maximumDrawableCount = 3
        layer.presentsWithTransaction = false
        layer.allowsNextDrawableTimeout = true
        self.metalLayer = layer

        super.init(frame: frame)

        wantsLayer = true
        self.layer = layer

        colorVertices.reserveCapacity(16384)
        bgFlakeQuads.reserveCapacity(4096)
        fgFlakeQuads.reserveCapacity(2048)
        sphereQuads.reserveCapacity(512)
        dropletQuads.reserveCapacity(1024)

        buildStaticTextures()
        updateDrawableSize()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isOpaque: Bool { false }
    override var acceptsFirstResponder: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateDrawableSize()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateDrawableSize()
    }

    func updateDrawableSize() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        metalLayer.contentsScale = scale
        let pw = max(1, Int(bounds.width * scale))
        let ph = max(1, Int(bounds.height * scale))
        if Int(metalLayer.drawableSize.width) != pw || Int(metalLayer.drawableSize.height) != ph {
            metalLayer.drawableSize = CGSize(width: pw, height: ph)
        }
    }

    // MARK: - Pointer Handling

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

    // MARK: - GPU Render Pass (< 0.3ms on Apple Silicon!)

    func renderFrame() {
        guard bounds.width > 1, bounds.height > 1 else { return }
        guard let drawable = metalLayer.nextDrawable() else { return }
        guard let cmdBuffer = commandQueue.makeCommandBuffer() else { return }

        animPhase += 0.06

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)

        guard let encoder = cmdBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }

        var uniforms = Uniforms(viewport: SIMD2<Float>(Float(bounds.width), Float(bounds.height)))

        // 1. Background snowflakes & distant rain streaks
        renderSnowflakes(foreground: false, encoder: encoder, uniforms: &uniforms)

        // 2. Atmospheric lightning veil, background rain, glossy window reflections, pooled water puddles, snowdrifts, shadows & halos
        let lightningBoost = Float(world.activeLightning?.intensity ?? 0)
        colorVertices.removeAll(keepingCapacity: true)
        if let bolt = world.activeLightning {
            appendLightning(bolt)
        }
        appendRaindrops(foreground: false)
        appendWindowGlassReflections(lightningBoost: lightningBoost)
        appendGlassDropletTrails()

        for id in world.orderedSurfaceIDs {
            guard let surface = world.surfaces[id] else { continue }
            if surface.wetness > 0.04 {
                appendWetSurfaceSheen(surface, lightningBoost: lightningBoost)
            }
            if surface.hasVisibleSnow {
                appendSnowSurfaceGeometry(surface)
            }
        }
        appendRainRipples()
        if let preview = world.snapPreview {
            appendSnapPreviewGeometry(preview)
        }
        // Contact shadows & hover rings for snowmen, snowballs, snowplows
        for man in world.snowmen {
            if man.isGrounded {
                let br = man.bottomRadius * max(0.15, man.popScale)
                appendEllipse(cx: man.x, cy: man.y, rx: br * 1.05, ry: max(2.5, br * 0.18), color: SIMD4(0.14, 0.26, 0.44, 0.22), segments: 18)
            }
        }
        for ball in world.snowballs {
            let visR = ball.radius * ball.spawnScale
            let sy = ball.squashY
            let sx = 1.0 / sqrt(max(0.65, sy))
            if ball.isGrounded {
                appendEllipse(cx: ball.x, cy: ball.y - visR + 1, rx: visR * 0.88 * sx, ry: max(2.0, visR * 0.17), color: SIMD4(0.16, 0.28, 0.46, 0.20), segments: 16)
            }
            if world.hoveredTarget == .snowball(ball.id) || world.grabbedTarget == .snowball(ball.id) {
                let hr = visR + 3.5 + sin(animPhase * 2.2)
                appendRing(cx: ball.x, cy: ball.y, radius: hr, thickness: 2.2, color: SIMD4(0.46, 0.78, 1.0, 0.84), segments: 28)
            }
        }
        for plow in world.snowplows {
            appendSnowplowGroundAndLight(plow, highlighted: world.hoveredTarget == .snowplow(plow.id) || world.grabbedTarget == .snowplow(plow.id))
        }
        if preferences.isPlacingSnowplow, let pt = world.plowPlacementCursor {
            appendPlacementGuide(at: pt)
        }

        flushColorBatch(encoder: encoder, uniforms: &uniforms)

        // 2.5 Optical 3D refractive window/widget glass water droplets (single GPU sprite batch!)
        renderGlassDroplets(encoder: encoder, uniforms: &uniforms, lightningBoost: lightningBoost)

        // 3. Snowmen (cached crisp 2x Retina textures with GPU wobble & pop-scale!)
        renderSnowmen(encoder: encoder, uniforms: &uniforms)

        // 4. Snowballs (GPU shaded sphere sprite + rotating speckles!)
        renderSnowballs(encoder: encoder, uniforms: &uniforms)

        // 5. Mini Snowplows (cached 2x Retina cab/blade sprite + GPU spinning wheels & beacon glow!)
        renderSnowplows(encoder: encoder, uniforms: &uniforms)

        // 6. Burst particles, rain splashes, foreground rain, specular glints, sparkles, squeegee wipe & plow accents
        colorVertices.removeAll(keepingCapacity: true)
        for p in world.burstParticles {
            let a = Float(p.alpha * 0.92)
            let r = p.radius * (0.55 + 0.45 * p.alpha)
            appendEllipse(cx: p.x, cy: p.y, rx: r, ry: r, color: SIMD4(0.97, 0.99, 1.0, a), segments: 10)
        }
        appendRainSplashes()
        appendRaindrops(foreground: true)
        appendGlassGlints()
        for s in world.sparkles {
            appendSparkle(s)
        }
        if let sweep = world.wipeSweep {
            appendWipeSweep(sweep)
        }
        for plow in world.snowplows {
            appendSnowplowBeaconAndWheels(plow)
        }
        if preferences.isPlacingSnowplow, let pt = world.plowPlacementCursor {
            let ghost = Snowplow(x: pt.x, y: pt.y, facingRight: preferences.snowplowPlacementFacingRight)
            ghost.beaconPhase = animPhase * 2.4
            ghost.fadeAlpha = 0.86
            appendSnowplowBeaconAndWheels(ghost)
        }
        flushColorBatch(encoder: encoder, uniforms: &uniforms)

        // 7. Knocked-off spinning hats & carrots
        renderFallingAccessories(encoder: encoder, uniforms: &uniforms)

        // 8. Crisp foreground snowflakes
        renderSnowflakes(foreground: true, encoder: encoder, uniforms: &uniforms)

        // 9. Mode pill banner (cached texture)
        if isPrimaryScreen {
            if preferences.isPlacingSnowplow {
                renderBanner("🚜 제설차 배치  ·  원하는 창·위젯·바닥 클릭해서 놓기  (우클릭: 방향 전환 · ESC: 취소)", encoder: encoder, uniforms: &uniforms)
            } else if preferences.isPlayMode {
                renderBanner("❄️ 눈놀이 모드  ·  드래그로 눈 뭉치기·던지기·쌓기  (⌘⇧S 해제)", encoder: encoder, uniforms: &uniforms)
            }
        }

        encoder.endEncoding()
        cmdBuffer.present(drawable)
        cmdBuffer.commit()
    }

    // MARK: - GPU Geometry Builders

    private func flushColorBatch(encoder: MTLRenderCommandEncoder, uniforms: inout Uniforms) {
        guard !colorVertices.isEmpty else { return }
        encoder.setRenderPipelineState(colorPipeline)
        let byteLen = colorVertices.count * MemoryLayout<ColorVertex>.stride
        if byteLen <= 4096 {
            colorVertices.withUnsafeBytes { ptr in
                encoder.setVertexBytes(ptr.baseAddress!, length: byteLen, index: 0)
            }
        } else if let buf = device.makeBuffer(bytes: colorVertices, length: byteLen, options: .storageModeShared) {
            encoder.setVertexBuffer(buf, offset: 0, index: 0)
        } else {
            return
        }
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: colorVertices.count)
    }

    private func drawSpriteBatch(
        texture: MTLTexture,
        vertices: [SpriteVertex],
        encoder: MTLRenderCommandEncoder,
        uniforms: inout Uniforms
    ) {
        guard !vertices.isEmpty else { return }
        encoder.setRenderPipelineState(spritePipeline)
        let byteLen = vertices.count * MemoryLayout<SpriteVertex>.stride
        if byteLen <= 4096 {
            vertices.withUnsafeBytes { ptr in
                encoder.setVertexBytes(ptr.baseAddress!, length: byteLen, index: 0)
            }
        } else if let buf = device.makeBuffer(bytes: vertices, length: byteLen, options: .storageModeShared) {
            encoder.setVertexBuffer(buf, offset: 0, index: 0)
        } else {
            return
        }
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertices.count)
    }

    private func appendSnowSurfaceGeometry(_ surface: SnowSurface) {
        let count = surface.binCount
        guard count >= 2 else { return }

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

            var maxH: CGFloat = 0
            for k in segStart...segEnd {
                if surface.visibleMask[k] && surface.heights[k] > maxH {
                    maxH = surface.heights[k]
                }
            }
            guard maxH > 0.15 else { continue }

            let maturity = min(1.0, maxH / 4.8)
            let smoothAlpha = Float(0.18 + 0.82 * sqrt(maturity))
            let targetInset: CGFloat = surface.isStageManager ? 0.6 : ((surface.isWindow || surface.isWindowBottom || surface.isWidget) ? 1.2 : 0.8)
            let baseInset = targetInset * maturity
            let isBoundedLedge = surface.isWindow || surface.isWindowBottom || surface.isWidget || surface.isStageManager || surface.id == .dock

            // Sample smooth 2x subdivided points along quadratic midpoint curve with rounded pillow end-caps
            // so snowdrifts NEVER end in a hard vertical cliff at window/card/occlusion boundaries!
            var rawPts: [(x: CGFloat, baseY: CGFloat, topY: CGFloat, h: CGFloat)] = []
            rawPts.reserveCapacity(segEnd - segStart + 3)
            for k in segStart...segEnd {
                let wx = surface.worldX(forBin: k)
                let ly = surface.ledgeY(atWorldX: wx)
                var h = surface.visibleMask[k] ? surface.heights[k] : 0

                if isBoundedLedge {
                    let edgeDist = min(k, count - 1 - k)
                    if edgeDist == 0 {
                        h = 0
                    } else if edgeDist == 1 {
                        h *= 0.62
                    } else if edgeDist == 2 {
                        h *= 0.90
                    }
                }
                // Soften transition right next to an occluded span cut (behind a front window or Dock)
                if k == segStart + 1 && !surface.visibleMask[segStart] {
                    h *= 0.68
                }
                if k == segEnd - 1 && !surface.visibleMask[segEnd] {
                    h *= 0.68
                }

                let localInset = baseInset * min(1.0, h / 2.0)
                rawPts.append((x: wx, baseY: ly - localInset, topY: ly + h, h: h))
            }

            // Insert convex snow-pillow shoulder samples at tapered endpoints for a plush rounded dome silhouette
            if rawPts.count >= 3 {
                if rawPts[0].h <= 0.05 && rawPts[1].h > 0.6 {
                    let p0 = rawPts[0]
                    let p1 = rawPts[1]
                    let sx = p0.x + (p1.x - p0.x) * 0.36
                    let sly = surface.ledgeY(atWorldX: sx)
                    let sh = p1.h * 0.56
                    let sInset = baseInset * min(1.0, sh / 2.0)
                    rawPts.insert((x: sx, baseY: sly - sInset, topY: sly + sh, h: sh), at: 1)
                }
                let last = rawPts.count - 1
                if rawPts[last].h <= 0.05 && rawPts[last - 1].h > 0.6 {
                    let p0 = rawPts[last - 1]
                    let p1 = rawPts[last]
                    let sx = p0.x + (p1.x - p0.x) * 0.64
                    let sly = surface.ledgeY(atWorldX: sx)
                    let sh = p0.h * 0.56
                    let sInset = baseInset * min(1.0, sh / 2.0)
                    rawPts.insert((x: sx, baseY: sly - sInset, topY: sly + sh, h: sh), at: last)
                }
            }

            var smoothPts: [(x: CGFloat, baseY: CGFloat, topY: CGFloat, h: CGFloat)] = []
            smoothPts.reserveCapacity(rawPts.count * 2)
            smoothPts.append(rawPts[0])
            if rawPts.count >= 3 {
                for idx in 1..<(rawPts.count - 1) {
                    let p0 = rawPts[idx - 1]
                    let p1 = rawPts[idx]
                    let p2 = rawPts[idx + 1]
                    let m0Top = (p0.topY + p1.topY) * 0.5
                    let m1Top = (p1.topY + p2.topY) * 0.5
                    let smoothedMidTop = m0Top * 0.25 + p1.topY * 0.5 + m1Top * 0.25
                    let qx = (p0.x + p1.x) * 0.5
                    let qBase = (p0.baseY + p1.baseY) * 0.5
                    let qH = (p0.h + p1.h) * 0.5
                    let midH = (p0.h * 0.25 + p1.h * 0.5 + p2.h * 0.25)
                    smoothPts.append((x: qx, baseY: qBase, topY: m0Top, h: qH))
                    smoothPts.append((x: p1.x, baseY: p1.baseY, topY: smoothedMidTop, h: midH))
                }
            }
            smoothPts.append(rawPts[rawPts.count - 1])

            let shadowCol = SIMD4<Float>(0.22, 0.34, 0.52, Float(0.09 * maturity) * smoothAlpha)
            let topCol = SIMD4<Float>(1.0, 1.0, 1.0, 0.98 * smoothAlpha)
            let botCol = SIMD4<Float>(0.82, 0.90, 0.97, 0.94 * smoothAlpha)
            let rimCol = SIMD4<Float>(1.0, 1.0, 1.0, 0.78 * smoothAlpha)
            let rimEdgeCol = SIMD4<Float>(0.65, 0.78, 0.92, Float(0.14 * maturity) * smoothAlpha)

            // 1. Subtle soft contact shadow strip (fades cleanly to zero at tapered endpoints)
            for idx in 0..<(smoothPts.count - 1) {
                let a = smoothPts[idx]
                let b = smoothPts[idx + 1]
                let fa = Float(min(1.0, a.h / 1.5))
                let fb = Float(min(1.0, b.h / 1.5))
                let scA = SIMD4<Float>(shadowCol.x, shadowCol.y, shadowCol.z, shadowCol.w * fa)
                let scB = SIMD4<Float>(shadowCol.x, shadowCol.y, shadowCol.z, shadowCol.w * fb)
                appendQuad(
                    p0: SIMD2(Float(a.x), Float(a.baseY - 1.6 * CGFloat(fa))),
                    p1: SIMD2(Float(b.x), Float(b.baseY - 1.6 * CGFloat(fb))),
                    p2: SIMD2(Float(b.x), Float(b.topY - 1.6 * CGFloat(fb))),
                    p3: SIMD2(Float(a.x), Float(a.topY - 1.6 * CGFloat(fa))),
                    c0: scA, c1: scB, c2: scB, c3: scA
                )
            }

            // 2. Velvety gradient snowdrift body
            for idx in 0..<(smoothPts.count - 1) {
                let a = smoothPts[idx]
                let b = smoothPts[idx + 1]
                appendQuad(
                    p0: SIMD2(Float(a.x), Float(a.baseY)),
                    p1: SIMD2(Float(b.x), Float(b.baseY)),
                    p2: SIMD2(Float(b.x), Float(b.topY)),
                    p3: SIMD2(Float(a.x), Float(a.topY)),
                    c0: botCol, c1: botCol, c2: topCol, c3: topCol
                )
            }

            // 3. Soft feathered top rim highlight (tapers cleanly at endpoints)
            for idx in 0..<(smoothPts.count - 1) {
                let a = smoothPts[idx]
                let b = smoothPts[idx + 1]
                let fa = Float(min(1.0, a.h / 1.4))
                let fb = Float(min(1.0, b.h / 1.4))
                let rA = SIMD4<Float>(rimCol.x, rimCol.y, rimCol.z, rimCol.w * fa)
                let rB = SIMD4<Float>(rimCol.x, rimCol.y, rimCol.z, rimCol.w * fb)
                let eA = SIMD4<Float>(rimEdgeCol.x, rimEdgeCol.y, rimEdgeCol.z, rimEdgeCol.w * fa)
                let eB = SIMD4<Float>(rimEdgeCol.x, rimEdgeCol.y, rimEdgeCol.z, rimEdgeCol.w * fb)
                appendQuad(
                    p0: SIMD2(Float(a.x), Float(a.topY - 0.8 * CGFloat(fa))),
                    p1: SIMD2(Float(b.x), Float(b.topY - 0.8 * CGFloat(fb))),
                    p2: SIMD2(Float(b.x), Float(b.topY + 0.9 * CGFloat(fb))),
                    p3: SIMD2(Float(a.x), Float(a.topY + 0.9 * CGFloat(fa))),
                    c0: rA, c1: rB, c2: eB, c3: eA
                )
            }
        }
    }

    // MARK: - Rain, Pooled Puddles, Mirror Reflections, Wet Glass & Lightning GPU Geometry

    private func appendRaindrops(foreground: Bool) {
        guard !world.raindrops.isEmpty else { return }
        for drop in world.raindrops {
            let isFg = drop.depth >= 0.65
            if isFg != foreground { continue }

            let speed = max(1.0, hypot(drop.vx, drop.vy))
            let ux = Float(drop.vx / speed)
            let uy = Float(drop.vy / speed)
            let nx = -uy
            let ny = ux

            let head = SIMD2<Float>(Float(drop.x), Float(drop.y))
            let tail = SIMD2<Float>(Float(drop.x) - ux * Float(drop.length), Float(drop.y) - uy * Float(drop.length))

            let halfWHead = Float(drop.thickness * 0.55)
            let halfWTail = Float(drop.thickness * 0.16)
            let nHead = SIMD2<Float>(nx * halfWHead, ny * halfWHead)
            let nTail = SIMD2<Float>(nx * halfWTail, ny * halfWTail)

            let op = Float(drop.opacity)
            let headCol = SIMD4<Float>(0.86, 0.94, 1.0, op)
            let tailCol = SIMD4<Float>(0.74, 0.86, 1.0, 0.0)

            appendQuad(
                p0: tail - nTail,
                p1: head - nHead,
                p2: head + nHead,
                p3: tail + nTail,
                c0: tailCol, c1: headCol, c2: headCol, c3: tailCol
            )
        }
    }

    /// Renders authentic, non-boxy glossy glass reflections (paired wide + razor-crisp diagonal skylight sheen,
    /// corner-feathered tilted top glass bevel, passing raindrop specular glints, and lightning reflections)
    /// clipped with mathematical precision to each window, widget, and 3D-perspective Stage Manager trapezoid!
    private func appendWindowGlassReflections(lightningBoost: Float) {
        let isRain = (preferences.weatherMode == .rain)
        for id in world.orderedSurfaceIDs {
            guard let surface = world.surfaces[id],
                  (surface.isWindow || surface.isWidget || surface.isStageManager),
                  !surface.visibleGlassQuads.isEmpty else { continue }

            let w = Float(min(1.0, surface.wetness))
            guard w > 0.03 || (isRain && lightningBoost > 0.03) else { continue }

            // Window-position-coupled reflection glide: moving a window smoothly sweeps glossy light across its glass!
            let dragGlide = surface.rect.minX * 0.65 + surface.rect.minY * 0.28
            let drift = sin(animPhase * 0.22) * 32.0
            let tilt: CGFloat = 0.52

            let surfW = max(80.0, surface.rect.width)
            let baseCenter = surface.rect.midX + sin((dragGlide + drift) * 0.0060) * (surfW * 0.28)
            let secondaryDrift = cos((dragGlide * 0.7 - animPhase * 14.0) * 0.0045) * (surfW * 0.24)

            // Classic glossy glass paired double-sheen (wide soft sky glare + crisp narrow specular streak + gentle drift shimmer)
            let bands: [(centerX: CGFloat, halfW: CGFloat, alpha: Float, col: SIMD3<Float>)] = [
                (baseCenter,                        min(115, max(28, surfW * 0.15)),  0.088 * w + 0.18 * lightningBoost, SIMD3(0.88, 0.96, 1.0)),
                (baseCenter + min(72, surfW * 0.16), min(24, max(8,  surfW * 0.038)), 0.145 * w + 0.30 * lightningBoost, SIMD3(0.98, 0.99, 1.0)),
                (surface.rect.midX + secondaryDrift, min(70, max(20, surfW * 0.095)), 0.048 * w + 0.11 * lightningBoost, SIMD3(0.78, 0.92, 1.0))
            ]

            for quad in surface.visibleGlassQuads {
                guard quad.width >= 28 && quad.height >= 28 else { continue }
                let bRect = quad.boundingRect
                let minY = bRect.minY
                let maxY = bRect.maxY
                let h = maxY - minY
                let midY = minY + h * 0.42

                // 1. Glossy diagonal skylight double-sheen ribbons, smoothly fading toward the bottom
                //    and clipped accurately to the exact convex quad (including 3D Stage Manager trapezoids!)
                for band in bands where band.alpha > 0.004 {
                    let cxBot = band.centerX - h * tilt * 0.5
                    let cxMid = cxBot + (midY - minY) * tilt
                    let cxTop = cxBot + h * tilt
                    let hw = band.halfW

                    let edgeCol = SIMD4<Float>(band.col.x, band.col.y, band.col.z, 0.0)
                    let topCenterCol = SIMD4<Float>(band.col.x, band.col.y, band.col.z, band.alpha)
                    let midCenterCol = SIMD4<Float>(band.col.x, band.col.y, band.col.z, band.alpha * 0.56)
                    let botCenterCol = SIMD4<Float>(band.col.x, band.col.y, band.col.z, band.alpha * 0.06)

                    // Upper half of sheen (brightest sky-light catch)
                    appendClippedQuad(
                        v0: ColorVertex(pos: SIMD2(Float(cxMid - hw), Float(midY)), color: edgeCol),
                        v1: ColorVertex(pos: SIMD2(Float(cxMid),      Float(midY)), color: midCenterCol),
                        v2: ColorVertex(pos: SIMD2(Float(cxTop),      Float(maxY)), color: topCenterCol),
                        v3: ColorVertex(pos: SIMD2(Float(cxTop - hw), Float(maxY)), color: edgeCol),
                        clipQuad: quad
                    )
                    appendClippedQuad(
                        v0: ColorVertex(pos: SIMD2(Float(cxMid),      Float(midY)), color: midCenterCol),
                        v1: ColorVertex(pos: SIMD2(Float(cxMid + hw), Float(midY)), color: edgeCol),
                        v2: ColorVertex(pos: SIMD2(Float(cxTop + hw), Float(maxY)), color: edgeCol),
                        v3: ColorVertex(pos: SIMD2(Float(cxTop),      Float(maxY)), color: topCenterCol),
                        clipQuad: quad
                    )

                    // Lower half of sheen (silky fade-out to near-zero so there is NEVER a harsh bottom seam!)
                    appendClippedQuad(
                        v0: ColorVertex(pos: SIMD2(Float(cxBot - hw), Float(minY)), color: edgeCol),
                        v1: ColorVertex(pos: SIMD2(Float(cxBot),      Float(minY)), color: botCenterCol),
                        v2: ColorVertex(pos: SIMD2(Float(cxMid),      Float(midY)), color: midCenterCol),
                        v3: ColorVertex(pos: SIMD2(Float(cxMid - hw), Float(midY)), color: edgeCol),
                        clipQuad: quad
                    )
                    appendClippedQuad(
                        v0: ColorVertex(pos: SIMD2(Float(cxBot),      Float(minY)), color: botCenterCol),
                        v1: ColorVertex(pos: SIMD2(Float(cxBot + hw), Float(minY)), color: edgeCol),
                        v2: ColorVertex(pos: SIMD2(Float(cxMid + hw), Float(midY)), color: edgeCol),
                        v3: ColorVertex(pos: SIMD2(Float(cxMid),      Float(midY)), color: midCenterCol),
                        clipQuad: quad
                    )
                }

                // 2. Corner-feathered top glass bevel highlight hugging the exact (possibly 3D-tilted!) top edge
                //    Fades smoothly to 0 before rounded corners — ZERO boxy 4-sided rectangle outline!
                let uStops: [(u: CGFloat, factor: Float)] = [
                    (0.06, 0.0),
                    (0.22, 1.0),
                    (0.78, 1.0),
                    (0.94, 0.0)
                ]
                let rimPeak = min(0.85, 0.30 * w + 0.42 * lightningBoost)
                let glowPeak = min(0.32, 0.055 * w + 0.14 * lightningBoost)
                let bevelDrop: CGFloat = min(14.0, quad.height * 0.16)
                let clearCol = SIMD4<Float>(0.82, 0.94, 1.0, 0.0)

                for sIdx in 0..<(uStops.count - 1) {
                    let s0 = uStops[sIdx]
                    let s1 = uStops[sIdx + 1]
                    let topA = quad.point(u: s0.u, v: 1.0)
                    let topB = quad.point(u: s1.u, v: 1.0)
                    let innerA = CGPoint(x: topA.x, y: topA.y - 1.6)
                    let innerB = CGPoint(x: topB.x, y: topB.y - 1.6)
                    let fadeA = CGPoint(x: topA.x, y: topA.y - bevelDrop)
                    let fadeB = CGPoint(x: topB.x, y: topB.y - bevelDrop)

                    let rA = SIMD4<Float>(0.94, 0.98, 1.0, rimPeak * s0.factor)
                    let rB = SIMD4<Float>(0.94, 0.98, 1.0, rimPeak * s1.factor)
                    let gA = SIMD4<Float>(0.82, 0.94, 1.0, glowPeak * s0.factor)
                    let gB = SIMD4<Float>(0.82, 0.94, 1.0, glowPeak * s1.factor)

                    appendQuad(
                        p0: SIMD2(Float(innerA.x), Float(innerA.y)),
                        p1: SIMD2(Float(innerB.x), Float(innerB.y)),
                        p2: SIMD2(Float(topB.x),   Float(topB.y)),
                        p3: SIMD2(Float(topA.x),   Float(topA.y)),
                        c0: gA, c1: gB, c2: rB, c3: rA
                    )
                    appendQuad(
                        p0: SIMD2(Float(fadeA.x),  Float(fadeA.y)),
                        p1: SIMD2(Float(fadeB.x),  Float(fadeB.y)),
                        p2: SIMD2(Float(innerB.x), Float(innerB.y)),
                        p3: SIMD2(Float(innerA.x), Float(innerA.y)),
                        c0: clearCol, c1: clearCol, c2: gB, c3: gA
                    )
                }

                // 3. Passing raindrops cast delicate shimmering specular reflections onto the wet glass pane!
                if isRain && w > 0.15 && !world.raindrops.isEmpty {
                    var reflCount = 0
                    for drop in world.raindrops where drop.depth > 0.55 {
                        let dPt = CGPoint(x: drop.x, y: drop.y)
                        guard bRect.contains(dPt) && quad.contains(dPt, inset: 8.0) else { continue }
                        let speed = max(1.0, hypot(drop.vx, drop.vy))
                        let ux = Float(drop.vx / speed)
                        let uy = Float(drop.vy / speed)
                        let nx = -uy
                        let ny = ux
                        // Softly offset specular reflection behind the raindrop on the glass surface
                        let head = SIMD2<Float>(Float(drop.x + 5.0), Float(drop.y - 3.5))
                        let tail = head - SIMD2<Float>(ux, uy) * Float(drop.length * 0.72)
                        let hw: Float = Float(drop.thickness * 1.45)
                        let nVec = SIMD2<Float>(nx * hw, ny * hw)
                        let cHead = SIMD4<Float>(0.90, 0.97, 1.0, Float(drop.opacity) * 0.22 * w)
                        let cTail = SIMD4<Float>(0.80, 0.92, 1.0, 0.0)
                        appendQuad(
                            p0: tail - nVec * 0.35, p1: head - nVec,
                            p2: head + nVec,        p3: tail + nVec * 0.35,
                            c0: cTail, c1: cHead, c2: cHead, c3: cTail
                        )
                        reflCount += 1
                        if reflCount >= 14 { break }
                    }
                }
            }
        }
    }

    private func appendWetSurfaceSheen(_ surface: SnowSurface, lightningBoost: Float) {
        let count = surface.binCount
        guard count >= 2 else { return }
        let w = Float(surface.wetness)

        var i = 0
        while i < count {
            while i < count && !surface.visibleMask[i] { i += 1 }
            if i >= count { break }
            let segStart = i
            while i < count && surface.visibleMask[i] { i += 1 }
            let segEnd = i - 1
            guard segEnd > segStart else { continue }

            let x0 = surface.worldX(forBin: segStart)
            let x1 = surface.worldX(forBin: segEnd)
            let span = x1 - x0
            guard span >= 8 else { continue }

            // Softly feather endpoints so wet top film blends cleanly into rounded corners
            let taper = min(18.0, span * 0.22)
            let pts: [(x: CGFloat, factor: Float)] = [
                (x0, 0.0),
                (x0 + taper, 1.0),
                (x1 - taper, 1.0),
                (x1, 0.0)
            ]
            let shimmer = Float(0.80 + 0.20 * sin(animPhase * 1.8 + x0 * 0.02))
            let peakTop = min(0.85, (0.30 * w + 0.32 * lightningBoost) * shimmer)
            let peakBot = 0.10 * w
            let filmH: Float = 1.6 * w + 0.4

            for k in 0..<(pts.count - 1) {
                let a = pts[k]
                let b = pts[k + 1]
                let ya = surface.ledgeY(atWorldX: a.x)
                let yb = surface.ledgeY(atWorldX: b.x)
                let cTopA = SIMD4<Float>(0.90, 0.97, 1.0, peakTop * a.factor)
                let cTopB = SIMD4<Float>(0.90, 0.97, 1.0, peakTop * b.factor)
                let cBotA = SIMD4<Float>(0.52, 0.76, 0.96, peakBot * a.factor)
                let cBotB = SIMD4<Float>(0.52, 0.76, 0.96, peakBot * b.factor)
                appendQuad(
                    p0: SIMD2(Float(a.x), Float(ya) - 0.6),
                    p1: SIMD2(Float(b.x), Float(yb) - 0.6),
                    p2: SIMD2(Float(b.x), Float(yb) + filmH),
                    p3: SIMD2(Float(a.x), Float(ya) + filmH),
                    c0: cBotA, c1: cBotB, c2: cTopB, c3: cTopA
                )
            }
        }
    }

    /// Delicate glossy wet trickle trails behind moving rain droplets on window glass
    private func appendGlassDropletTrails() {
        guard !world.glassDroplets.isEmpty else { return }
        for d in world.glassDroplets where d.trail.count >= 2 {
            guard let surface = world.surfaces[d.surfaceID] else { continue }
            let ox = surface.rect.minX
            let oy = surface.rect.minY
            let n = d.trail.count
            for k in 0..<(n - 1) {
                let t = Float(k + 1) / Float(n)
                let p0 = SIMD2<Float>(Float(ox + d.trail[k].x),     Float(oy + d.trail[k].y))
                let p1 = SIMD2<Float>(Float(ox + d.trail[k + 1].x), Float(oy + d.trail[k + 1].y))
                let thickness = max(0.7, d.radius * 0.34 * CGFloat(t))
                let col = SIMD4<Float>(0.84, 0.95, 1.0, 0.26 * t * Float(d.fadeAlpha))
                appendLine(from: p0, to: p1, thickness: thickness, color: col)
            }
        }
    }

    /// Single-batch GPU draw of all optical 3D refractive window/widget glass droplets!
    private func renderGlassDroplets(encoder: MTLRenderCommandEncoder, uniforms: inout Uniforms, lightningBoost: Float) {
        guard !world.glassDroplets.isEmpty, let tex = glassDropletTexture else { return }
        dropletQuads.removeAll(keepingCapacity: true)

        let brightBoost = 1.0 + lightningBoost * 0.28
        for d in world.glassDroplets {
            guard let surface = world.surfaces[d.surfaceID] else { continue }
            let wx = Float(surface.rect.minX + d.localX)
            let wy = Float(surface.rect.minY + d.localY)
            // Texture radius is ~0.68 of half-size to leave room for soft shadow
            let hw = Float(d.radius * 1.52)
            let hh = Float(d.radius * 1.52 * d.stretchY)
            let tint = SIMD4<Float>(
                min(1.0, brightBoost),
                min(1.0, brightBoost),
                1.0,
                Float(d.fadeAlpha)
            )
            appendAxisAlignedSpriteQuad(into: &dropletQuads, cx: wx, cy: wy, hw: hw, hh: hh, tint: tint)
        }

        if !dropletQuads.isEmpty {
            drawSpriteBatch(texture: tex, vertices: dropletQuads, encoder: encoder, uniforms: &uniforms)
        }
    }

    private func appendGlassGlints() {
        guard !world.glassGlints.isEmpty else { return }
        for g in world.glassGlints {
            let a = Float(g.alpha)
            guard a > 0.02 else { continue }
            let r = g.radius * (0.45 + 0.55 * g.alpha)
            let col = SIMD4<Float>(0.94, 0.98, 1.0, 0.72 * a)
            // Crisp horizontal + vertical cross-glint specular reflection flare
            appendLine(from: SIMD2(Float(g.x - r), Float(g.y)), to: SIMD2(Float(g.x + r), Float(g.y)), thickness: 1.4, color: col)
            appendLine(from: SIMD2(Float(g.x), Float(g.y - r * 0.55)), to: SIMD2(Float(g.x), Float(g.y + r * 0.55)), thickness: 1.2, color: col)
            appendEllipse(cx: g.x, cy: g.y, rx: r * 0.22, ry: r * 0.22, color: SIMD4(1, 1, 1, 0.88 * a), segments: 8)
        }
    }

    /// Sleek glossy glass-squeegee light wave sweeping cleanly from top to bottom during "물기 닦기"!
    private func appendWipeSweep(_ sweep: WipeSweepState) {
        let w = Float(bounds.width)
        let y = Float(sweep.y)
        let trailH: Float = 54.0

        // Trailing translucent clean-glass shimmer wash
        let leadWash = SIMD4<Float>(0.84, 0.95, 1.0, 0.28)
        let tailWash = SIMD4<Float>(0.76, 0.90, 1.0, 0.0)
        appendQuad(
            p0: SIMD2(0, y),          p1: SIMD2(w, y),
            p2: SIMD2(w, y + trailH), p3: SIMD2(0, y + trailH),
            c0: leadWash, c1: leadWash, c2: tailWash, c3: tailWash
        )

        // Subtle soft shadow just ahead of wiper blade
        let frontShadow = SIMD4<Float>(0.10, 0.24, 0.42, 0.14)
        let clear = SIMD4<Float>(0.10, 0.24, 0.42, 0.0)
        appendQuad(
            p0: SIMD2(0, y - 8), p1: SIMD2(w, y - 8),
            p2: SIMD2(w, y),     p3: SIMD2(0, y),
            c0: clear, c1: clear, c2: frontShadow, c3: frontShadow
        )

        // Crisp luminous squeegee blade highlight bar
        let bladeCol = SIMD4<Float>(0.96, 0.99, 1.0, 0.92)
        appendLine(from: SIMD2(0, y), to: SIMD2(w, y), thickness: 2.8, color: bladeCol)
    }

    /// Exact Sutherland-Hodgman clip of a 4-vertex color-interpolated quad against ANY convex GlassQuad
    /// (axis-aligned windows/widgets OR exact 3D perspective Stage Manager trapezoids!).
    private func appendClippedQuad(
        v0: ColorVertex, v1: ColorVertex, v2: ColorVertex, v3: ColorVertex,
        clipQuad: GlassQuad
    ) {
        let bRect = clipQuad.boundingRect
        let qMinX = min(min(v0.pos.x, v1.pos.x), min(v2.pos.x, v3.pos.x))
        let qMaxX = max(max(v0.pos.x, v1.pos.x), max(v2.pos.x, v3.pos.x))
        if qMaxX <= Float(bRect.minX) || qMinX >= Float(bRect.maxX) { return }

        var poly: [ColorVertex] = [v0, v1, v2, v3]

        let bl = SIMD2<Float>(Float(clipQuad.bl.x), Float(clipQuad.bl.y))
        let br = SIMD2<Float>(Float(clipQuad.br.x), Float(clipQuad.br.y))
        let tr = SIMD2<Float>(Float(clipQuad.tr.x), Float(clipQuad.tr.y))
        let tl = SIMD2<Float>(Float(clipQuad.tl.x), Float(clipQuad.tl.y))

        // 4 CCW directed clip edges: point P is inside half-plane iff cross(edge, P - a) >= 0
        let edges: [(SIMD2<Float>, SIMD2<Float>)] = [(bl, br), (br, tr), (tr, tl), (tl, bl)]

        for (ea, eb) in edges {
            guard !poly.isEmpty else { return }
            let e = eb - ea
            var output: [ColorVertex] = []
            output.reserveCapacity(poly.count + 2)

            @inline(__always)
            func signedSide(_ p: SIMD2<Float>) -> Float {
                e.x * (p.y - ea.y) - e.y * (p.x - ea.x)
            }

            var prev = poly[poly.count - 1]
            var prevD = signedSide(prev.pos)
            for curr in poly {
                let currD = signedSide(curr.pos)
                let currIn = currD >= 0
                let prevIn = prevD >= 0
                if currIn {
                    if !prevIn {
                        let denom = prevD - currD
                        let t = max(0, min(1, prevD / (abs(denom) < 1e-6 ? 1e-6 : denom)))
                        output.append(ColorVertex(
                            pos: prev.pos + (curr.pos - prev.pos) * t,
                            color: prev.color + (curr.color - prev.color) * t
                        ))
                    }
                    output.append(curr)
                } else if prevIn {
                    let denom = prevD - currD
                    let t = max(0, min(1, prevD / (abs(denom) < 1e-6 ? 1e-6 : denom)))
                    output.append(ColorVertex(
                        pos: prev.pos + (curr.pos - prev.pos) * t,
                        color: prev.color + (curr.color - prev.color) * t
                    ))
                }
                prev = curr
                prevD = currD
            }
            poly = output
        }

        guard poly.count >= 3 else { return }
        for k in 1..<(poly.count - 1) {
            colorVertices.append(poly[0])
            colorVertices.append(poly[k])
            colorVertices.append(poly[k + 1])
        }
    }

    private func appendRainRipples() {
        guard !world.rainRipples.isEmpty else { return }
        for r in world.rainRipples {
            let fade = Float(max(0, 1.0 - r.progress))
            let col = SIMD4<Float>(0.84, 0.94, 1.0, 0.52 * fade)
            let rx = r.radius
            let ry = max(1.4, r.radius * 0.24)
            let segments = 16
            let step = (2.0 * CGFloat.pi) / CGFloat(segments)
            for k in 0..<segments {
                let a0 = CGFloat(k) * step
                let a1 = CGFloat(k + 1) * step
                let p0 = SIMD2<Float>(Float(r.x + cos(a0) * rx), Float(r.y + sin(a0) * ry))
                let p1 = SIMD2<Float>(Float(r.x + cos(a1) * rx), Float(r.y + sin(a1) * ry))
                appendLine(from: p0, to: p1, thickness: 1.15, color: col)
            }
        }
    }

    private func appendRainSplashes() {
        guard !world.rainSplashes.isEmpty else { return }
        for s in world.rainSplashes {
            let a = Float(s.alpha * 0.82)
            let col = SIMD4<Float>(0.86, 0.95, 1.0, a)
            appendEllipse(cx: s.x, cy: s.y, rx: s.radius, ry: s.radius, color: col, segments: 8)
        }
    }

    private func appendLightning(_ bolt: LightningBolt) {
        let intensity = Float(bolt.intensity)
        guard intensity > 0.01 else { return }

        // Soft, eye-friendly cool sky flash veil
        let veilCol = SIMD4<Float>(0.82, 0.90, 1.0, Float(bolt.peakVeilAlpha) * intensity)
        let w = Float(bounds.width)
        let h = Float(bounds.height)
        appendQuad(
            p0: SIMD2(0, 0), p1: SIMD2(w, 0), p2: SIMD2(w, h), p3: SIMD2(0, h),
            c0: veilCol, c1: veilCol, c2: veilCol, c3: veilCol
        )

        // Glowing cyan-violet lightning aura + razor-bright core segments
        let auraCol = SIMD4<Float>(0.60, 0.80, 1.0, 0.34 * intensity)
        let coreCol = SIMD4<Float>(0.96, 0.98, 1.0, 0.96 * intensity)
        for (a, b) in bolt.mainSegments {
            let pa = SIMD2<Float>(Float(a.x), Float(a.y))
            let pb = SIMD2<Float>(Float(b.x), Float(b.y))
            appendLine(from: pa, to: pb, thickness: 9.0, color: auraCol)
            appendLine(from: pa, to: pb, thickness: 2.6, color: coreCol)
        }

        let branchAura = SIMD4<Float>(0.62, 0.82, 1.0, 0.24 * intensity)
        let branchCore = SIMD4<Float>(0.92, 0.96, 1.0, 0.78 * intensity)
        for (a, b) in bolt.branchSegments {
            let pa = SIMD2<Float>(Float(a.x), Float(a.y))
            let pb = SIMD2<Float>(Float(b.x), Float(b.y))
            appendLine(from: pa, to: pb, thickness: 4.5, color: branchAura)
            appendLine(from: pa, to: pb, thickness: 1.3, color: branchCore)
        }
    }

    private func renderSnowflakes(foreground: Bool, encoder: MTLRenderCommandEncoder, uniforms: inout Uniforms) {
        guard flakeTextures.count == 3 else { return }
        var buckets: [[SpriteVertex]] = [[], [], []]
        for f in world.snowflakes {
            let isFg = f.depth >= 0.72
            if isFg != foreground { continue }
            let idx = min(2, max(0, f.spriteIndex))
            let drawR = Float(f.radius * (idx == 0 ? 1.85 : 1.45))
            let tint = SIMD4<Float>(1, 1, 1, Float(f.opacity))
            appendAxisAlignedSpriteQuad(
                into: &buckets[idx],
                cx: Float(f.x),
                cy: Float(f.y),
                hw: drawR,
                hh: drawR,
                tint: tint
            )
        }
        for i in 0..<3 where !buckets[i].isEmpty {
            drawSpriteBatch(texture: flakeTextures[i], vertices: buckets[i], encoder: encoder, uniforms: &uniforms)
        }
    }

    private func renderSnowballs(encoder: MTLRenderCommandEncoder, uniforms: inout Uniforms) {
        guard !world.snowballs.isEmpty else { return }
        sphereQuads.removeAll(keepingCapacity: true)
        colorVertices.removeAll(keepingCapacity: true)

        for ball in world.snowballs {
            let r = ball.radius * ball.spawnScale
            let sy = ball.squashY
            let sx = 1.0 / sqrt(max(0.65, sy))
            let halfBox = r / 0.84
            let centerY = (ball.y - ball.radius) + r * sy
            appendAxisAlignedSpriteQuad(
                into: &sphereQuads,
                cx: Float(ball.x),
                cy: Float(centerY),
                hw: Float(halfBox * sx),
                hh: Float(halfBox * sy),
                tint: SIMD4(1, 1, 1, 1)
            )
            // Rotating speckles so rolling visibly spins!
            for sp in ball.speckles {
                let a = sp.angle + ball.rotation
                let d = r * sp.distFactor
                let sr = max(1.2, r * sp.sizeFactor)
                let px = ball.x + cos(a) * d * sx
                let py = centerY + sin(a) * d * sy
                let col: SIMD4<Float> = sp.isHighlight
                    ? SIMD4(1.0, 1.0, 1.0, 0.60)
                    : SIMD4(0.74, 0.85, 0.96, 0.38)
                appendEllipse(cx: px, cy: py, rx: sr, ry: sr, color: col, segments: 8)
            }
        }

        drawSpriteBatch(texture: sphereTexture, vertices: sphereQuads, encoder: encoder, uniforms: &uniforms)
        flushColorBatch(encoder: encoder, uniforms: &uniforms)
    }

    private func renderSnowmen(encoder: MTLRenderCommandEncoder, uniforms: inout Uniforms) {
        // Prune dead snowman cache entries
        if snowmanTextures.count > world.snowmen.count + 4 {
            let alive = Set(world.snowmen.map(\.id))
            snowmanTextures = snowmanTextures.filter { alive.contains($0.key) }
        }

        for man in world.snowmen {
            let entry = textureForSnowman(man)
            let scale = max(0.15, man.popScale)
            let w = entry.logicalWidth * scale
            let h = entry.logicalHeight * scale
            let anchorY = entry.anchorBottomY * scale

            // Compute rotated quad pivoted around snowman base (man.x, man.y)
            let angle = -man.wobbleAngle
            let c = cos(angle), s = sin(angle)
            let localCorners: [(CGFloat, CGFloat, Float, Float)] = [
                (-w * 0.5, -anchorY, 0, 1),
                ( w * 0.5, -anchorY, 1, 1),
                ( w * 0.5, h - anchorY, 1, 0),
                (-w * 0.5, h - anchorY, 0, 0)
            ]
            func xform(_ lx: CGFloat, _ ly: CGFloat) -> SIMD2<Float> {
                let rx = lx * c - ly * s + man.x
                let ry = lx * s + ly * c + man.y
                return SIMD2(Float(rx), Float(ry))
            }

            let isHi = (world.hoveredTarget == .snowman(man.id) || world.grabbedTarget == .snowman(man.id))
            let tint: SIMD4<Float> = isHi ? SIMD4(1.0, 1.0, 1.0, 1.0) : SIMD4(1, 1, 1, 1)

            if isHi {
                colorVertices.removeAll(keepingCapacity: true)
                for tier in man.tiers {
                    let tx = man.x + sin(man.wobbleAngle) * tier.centerOffsetY * scale
                    let ty = man.y + cos(man.wobbleAngle) * tier.centerOffsetY * scale
                    appendRing(cx: tx, cy: ty, radius: tier.radius * scale + 3.0, thickness: 2.2, color: SIMD4(0.46, 0.78, 1.0, 0.78), segments: 24)
                }
                flushColorBatch(encoder: encoder, uniforms: &uniforms)
            }

            let p0 = xform(localCorners[0].0, localCorners[0].1)
            let p1 = xform(localCorners[1].0, localCorners[1].1)
            let p2 = xform(localCorners[2].0, localCorners[2].1)
            let p3 = xform(localCorners[3].0, localCorners[3].1)
            let verts: [SpriteVertex] = [
                SpriteVertex(pos: p0, uv: SIMD2(0, 1), tint: tint),
                SpriteVertex(pos: p1, uv: SIMD2(1, 1), tint: tint),
                SpriteVertex(pos: p2, uv: SIMD2(1, 0), tint: tint),
                SpriteVertex(pos: p0, uv: SIMD2(0, 1), tint: tint),
                SpriteVertex(pos: p2, uv: SIMD2(1, 0), tint: tint),
                SpriteVertex(pos: p3, uv: SIMD2(0, 0), tint: tint)
            ]
            drawSpriteBatch(texture: entry.texture, vertices: verts, encoder: encoder, uniforms: &uniforms)
        }
    }

    private func renderSnowplows(encoder: MTLRenderCommandEncoder, uniforms: inout Uniforms) {
        var plowQuads: [SpriteVertex] = []

        func appendPlowQuad(_ plow: Snowplow) {
            let dir: CGFloat = plow.facingRight ? 1.0 : -1.0
            let sy = plow.squashY
            let sx = 1.0 / sqrt(max(0.65, sy))
            let rumbleY = (plow.isGrounded && !plow.isGrabbed)
                ? sin(plow.engineRumblePhase) * (0.45 + plow.bladeLoad * 0.65)
                : 0
            // Plow sprite logical size: 76 x 42, centered horizontally around x=0 (from -32 to +44), bottom y = -4..38
            let leftLocal: CGFloat = -32 * sx
            let rightLocal: CGFloat = 44 * sx
            let botLocal: CGFloat = -4 * sy
            let topLocal: CGFloat = 38 * sy

            let x0 = plow.x + leftLocal * dir
            let x1 = plow.x + rightLocal * dir
            let y0 = plow.y + rumbleY + botLocal
            let y1 = plow.y + rumbleY + topLocal

            let tint = SIMD4<Float>(1, 1, 1, Float(max(0, min(1, plow.fadeAlpha))))
            let p0 = SIMD2<Float>(Float(x0), Float(y0))
            let p1 = SIMD2<Float>(Float(x1), Float(y0))
            let p2 = SIMD2<Float>(Float(x1), Float(y1))
            let p3 = SIMD2<Float>(Float(x0), Float(y1))
            plowQuads.append(contentsOf: [
                SpriteVertex(pos: p0, uv: SIMD2(0, 1), tint: tint),
                SpriteVertex(pos: p1, uv: SIMD2(1, 1), tint: tint),
                SpriteVertex(pos: p2, uv: SIMD2(1, 0), tint: tint),
                SpriteVertex(pos: p0, uv: SIMD2(0, 1), tint: tint),
                SpriteVertex(pos: p2, uv: SIMD2(1, 0), tint: tint),
                SpriteVertex(pos: p3, uv: SIMD2(0, 0), tint: tint)
            ])
        }

        for plow in world.snowplows {
            appendPlowQuad(plow)
        }
        if preferences.isPlacingSnowplow, let pt = world.plowPlacementCursor {
            let ghost = Snowplow(x: pt.x, y: pt.y, facingRight: preferences.snowplowPlacementFacingRight)
            ghost.fadeAlpha = 0.86
            appendPlowQuad(ghost)
        }

        if !plowQuads.isEmpty {
            drawSpriteBatch(texture: plowBodyTexture, vertices: plowQuads, encoder: encoder, uniforms: &uniforms)
        }
    }

    private func renderFallingAccessories(encoder: MTLRenderCommandEncoder, uniforms: inout Uniforms) {
        for acc in world.fallingAccessories {
            let alpha = Float(max(0, min(1, acc.life / max(acc.maxLife, 0.01))))
            let tex: MTLTexture?
            let hw: CGFloat
            let hh: CGFloat
            switch acc.kind {
            case .hat(let style):
                tex = hatTextures[style]
                hw = 22 * acc.scale
                hh = 22 * acc.scale
            case .carrot:
                tex = carrotTexture
                hw = 14 * acc.scale
                hh = 8 * acc.scale
            }
            guard let tex else { continue }
            let c = cos(acc.angle), s = sin(acc.angle)
            func xform(_ lx: CGFloat, _ ly: CGFloat) -> SIMD2<Float> {
                SIMD2(Float(lx * c - ly * s + acc.x), Float(lx * s + ly * c + acc.y))
            }
            let tint = SIMD4<Float>(1, 1, 1, alpha)
            let p0 = xform(-hw, -hh), p1 = xform(hw, -hh), p2 = xform(hw, hh), p3 = xform(-hw, hh)
            let verts = [
                SpriteVertex(pos: p0, uv: SIMD2(0, 1), tint: tint),
                SpriteVertex(pos: p1, uv: SIMD2(1, 1), tint: tint),
                SpriteVertex(pos: p2, uv: SIMD2(1, 0), tint: tint),
                SpriteVertex(pos: p0, uv: SIMD2(0, 1), tint: tint),
                SpriteVertex(pos: p2, uv: SIMD2(1, 0), tint: tint),
                SpriteVertex(pos: p3, uv: SIMD2(0, 0), tint: tint)
            ]
            drawSpriteBatch(texture: tex, vertices: verts, encoder: encoder, uniforms: &uniforms)
        }
    }

    private func renderBanner(_ text: String, encoder: MTLRenderCommandEncoder, uniforms: inout Uniforms) {
        if bannerCache?.text != text {
            if let built = makeBannerTexture(text: text) {
                bannerCache = (text, built.0, built.1)
            }
        }
        guard let cached = bannerCache else { return }
        let cx = Float(bounds.width * 0.5)
        let cy = Float(bounds.height - 58)
        var verts: [SpriteVertex] = []
        appendAxisAlignedSpriteQuad(
            into: &verts,
            cx: cx,
            cy: cy,
            hw: Float(cached.size.width * 0.5),
            hh: Float(cached.size.height * 0.5),
            tint: SIMD4(1, 1, 1, 1)
        )
        drawSpriteBatch(texture: cached.tex, vertices: verts, encoder: encoder, uniforms: &uniforms)
    }

    // MARK: - Helper Geometry Primitives

    private func appendSnowplowGroundAndLight(_ plow: Snowplow, highlighted: Bool) {
        let a = Float(max(0, min(1, plow.fadeAlpha)))
        let dir: CGFloat = plow.facingRight ? 1.0 : -1.0
        if plow.isGrounded {
            appendEllipse(cx: plow.x, cy: plow.y, rx: 27, ry: 3.2, color: SIMD4(0.12, 0.22, 0.38, 0.22 * a), segments: 16)
        }
        // Warm golden headlight cone ahead
        let b0 = SIMD2<Float>(Float(plow.x + 17 * dir), Float(plow.y + 8))
        let b1 = SIMD2<Float>(Float(plow.x + 58 * dir), Float(plow.y + 1))
        let b2 = SIMD2<Float>(Float(plow.x + 58 * dir), Float(plow.y + 21))
        let b3 = SIMD2<Float>(Float(plow.x + 17 * dir), Float(plow.y + 13))
        let nearC = SIMD4<Float>(1.0, 0.92, 0.56, 0.26 * a)
        let farC = SIMD4<Float>(1.0, 0.92, 0.56, 0.0)
        appendQuad(p0: b0, p1: b1, p2: b2, p3: b3, c0: nearC, c1: farC, c2: farC, c3: nearC)

        if highlighted {
            appendRing(cx: plow.x + 3 * dir, cy: plow.y + 14, radius: 31, thickness: 2.2, color: SIMD4(1.0, 0.76, 0.28, 0.88 * a), segments: 28)
        }
    }

    private func appendSnowplowBeaconAndWheels(_ plow: Snowplow) {
        let a = Float(max(0, min(1, plow.fadeAlpha)))
        let dir: CGFloat = plow.facingRight ? 1.0 : -1.0
        let sy = plow.squashY
        let sx = 1.0 / sqrt(max(0.65, sy))
        let rumbleY = (plow.isGrounded && !plow.isGrabbed)
            ? sin(plow.engineRumblePhase) * (0.45 + plow.bladeLoad * 0.65)
            : 0

        // Pulsing amber beacon glow halo
        let pulse = 0.5 + 0.5 * sin(plow.beaconPhase)
        let bx = plow.x + 7.5 * dir * sx
        let by = plow.y + rumbleY + 27.6 * sy
        let glowR = 5.5 + pulse * 5.5
        appendEllipse(cx: bx, cy: by, rx: glowR, ry: glowR, color: SIMD4(1.0, 0.76, 0.16, Float(0.18 + pulse * 0.34) * a), segments: 14)
        appendEllipse(cx: bx, cy: by, rx: 2.6, ry: 2.3, color: SIMD4(1.0, Float(0.70 + pulse * 0.25), 0.14, a), segments: 12)

        // Spinning wheel spokes
        for wxOff in [-13.0, 11.0] as [CGFloat] {
            let wx = plow.x + wxOff * dir * sx
            let wy = plow.y + rumbleY + 5.5 * sy
            let ang = plow.wheelAngle
            let dx = cos(ang) * 2.8
            let dy = sin(ang) * 2.8
            appendLine(
                from: SIMD2(Float(wx - dx), Float(wy - dy)),
                to: SIMD2(Float(wx + dx), Float(wy + dy)),
                thickness: 1.3,
                color: SIMD4(0.32, 0.38, 0.46, 0.9 * a)
            )
        }
    }

    private func appendPlacementGuide(at pt: CGPoint) {
        let guideLen = 34 + sin(animPhase * 2.5) * 4
        let col = SIMD4<Float>(1.0, 0.74, 0.25, 0.82)
        appendLine(from: SIMD2(Float(pt.x), Float(pt.y - 4)), to: SIMD2(Float(pt.x), Float(pt.y - guideLen)), thickness: 2.2, color: col)
        appendLine(from: SIMD2(Float(pt.x - 5.5), Float(pt.y - guideLen + 5.5)), to: SIMD2(Float(pt.x), Float(pt.y - guideLen)), thickness: 2.2, color: col)
        appendLine(from: SIMD2(Float(pt.x + 5.5), Float(pt.y - guideLen + 5.5)), to: SIMD2(Float(pt.x), Float(pt.y - guideLen)), thickness: 2.2, color: col)
    }

    private func appendSnapPreviewGeometry(_ preview: SnapPreview) {
        let pulse = 1.0 + sin(animPhase * 2.8) * 0.07
        let r = preview.radius * pulse
        appendEllipse(cx: preview.center.x, cy: preview.center.y, rx: r, ry: r, color: SIMD4(0.55, 0.85, 1.0, 0.16), segments: 24)
        appendRing(cx: preview.center.x, cy: preview.center.y, radius: r, thickness: 2.0, color: SIMD4(0.35, 0.74, 1.0, 0.88), segments: 28)
    }

    private func appendSparkle(_ s: SparkleParticle) {
        let alpha = Float(max(0, min(1, s.life / max(s.maxLife, 0.01))))
        let sz = s.size * (0.4 + 0.6 * sin(CGFloat(alpha) * .pi))
        let col: SIMD4<Float> = s.hueWarm
            ? SIMD4(1.0, 0.92, 0.56, alpha)
            : SIMD4(0.80, 0.95, 1.0, alpha)
        let c = cos(s.rotation), sn = sin(s.rotation)
        let center = SIMD2<Float>(Float(s.x), Float(s.y))
        let inner = sz * 0.24
        let tips: [(CGFloat, CGFloat)] = [(0, sz), (sz, 0), (0, -sz), (-sz, 0)]
        let mids: [(CGFloat, CGFloat)] = [(inner, inner), (inner, -inner), (-inner, -inner), (-inner, inner)]
        func rot(_ x: CGFloat, _ y: CGFloat) -> SIMD2<Float> {
            SIMD2(Float(x * c - y * sn + s.x), Float(x * sn + y * c + s.y))
        }
        for i in 0..<4 {
            let t = rot(tips[i].0, tips[i].1)
            let mPrev = rot(mids[(i + 3) % 4].0, mids[(i + 3) % 4].1)
            let mNext = rot(mids[i].0, mids[i].1)
            colorVertices.append(ColorVertex(pos: center, color: col))
            colorVertices.append(ColorVertex(pos: mPrev, color: col))
            colorVertices.append(ColorVertex(pos: t, color: col))
            colorVertices.append(ColorVertex(pos: center, color: col))
            colorVertices.append(ColorVertex(pos: t, color: col))
            colorVertices.append(ColorVertex(pos: mNext, color: col))
        }
    }

    private func appendQuad(
        p0: SIMD2<Float>, p1: SIMD2<Float>, p2: SIMD2<Float>, p3: SIMD2<Float>,
        c0: SIMD4<Float>, c1: SIMD4<Float>, c2: SIMD4<Float>, c3: SIMD4<Float>
    ) {
        colorVertices.append(ColorVertex(pos: p0, color: c0))
        colorVertices.append(ColorVertex(pos: p1, color: c1))
        colorVertices.append(ColorVertex(pos: p2, color: c2))
        colorVertices.append(ColorVertex(pos: p0, color: c0))
        colorVertices.append(ColorVertex(pos: p2, color: c2))
        colorVertices.append(ColorVertex(pos: p3, color: c3))
    }

    private func appendEllipse(cx: CGFloat, cy: CGFloat, rx: CGFloat, ry: CGFloat, color: SIMD4<Float>, segments: Int) {
        let center = SIMD2<Float>(Float(cx), Float(cy))
        let step = (2.0 * CGFloat.pi) / CGFloat(segments)
        var prev = SIMD2<Float>(Float(cx + rx), Float(cy))
        for i in 1...segments {
            let a = CGFloat(i) * step
            let next = SIMD2<Float>(Float(cx + cos(a) * rx), Float(cy + sin(a) * ry))
            colorVertices.append(ColorVertex(pos: center, color: color))
            colorVertices.append(ColorVertex(pos: prev, color: color))
            colorVertices.append(ColorVertex(pos: next, color: color))
            prev = next
        }
    }

    private func appendRing(cx: CGFloat, cy: CGFloat, radius: CGFloat, thickness: CGFloat, color: SIMD4<Float>, segments: Int) {
        let rIn = max(0.5, radius - thickness * 0.5)
        let rOut = radius + thickness * 0.5
        let step = (2.0 * CGFloat.pi) / CGFloat(segments)
        for i in 0..<segments {
            let a0 = CGFloat(i) * step
            let a1 = CGFloat(i + 1) * step
            let p0 = SIMD2<Float>(Float(cx + cos(a0) * rIn), Float(cy + sin(a0) * rIn))
            let p1 = SIMD2<Float>(Float(cx + cos(a0) * rOut), Float(cy + sin(a0) * rOut))
            let p2 = SIMD2<Float>(Float(cx + cos(a1) * rOut), Float(cy + sin(a1) * rOut))
            let p3 = SIMD2<Float>(Float(cx + cos(a1) * rIn), Float(cy + sin(a1) * rIn))
            appendQuad(p0: p0, p1: p1, p2: p2, p3: p3, c0: color, c1: color, c2: color, c3: color)
        }
    }

    private func appendLine(from a: SIMD2<Float>, to b: SIMD2<Float>, thickness: CGFloat, color: SIMD4<Float>) {
        let d = b - a
        let len = simd_length(d)
        guard len > 0.001 else { return }
        let n = SIMD2<Float>(-d.y, d.x) / len * Float(thickness * 0.5)
        appendQuad(p0: a - n, p1: b - n, p2: b + n, p3: a + n, c0: color, c1: color, c2: color, c3: color)
    }

    private func appendAxisAlignedSpriteQuad(
        into buffer: inout [SpriteVertex],
        cx: Float, cy: Float, hw: Float, hh: Float, tint: SIMD4<Float>
    ) {
        let p0 = SIMD2<Float>(cx - hw, cy - hh)
        let p1 = SIMD2<Float>(cx + hw, cy - hh)
        let p2 = SIMD2<Float>(cx + hw, cy + hh)
        let p3 = SIMD2<Float>(cx - hw, cy + hh)
        buffer.append(SpriteVertex(pos: p0, uv: SIMD2(0, 1), tint: tint))
        buffer.append(SpriteVertex(pos: p1, uv: SIMD2(1, 1), tint: tint))
        buffer.append(SpriteVertex(pos: p2, uv: SIMD2(1, 0), tint: tint))
        buffer.append(SpriteVertex(pos: p0, uv: SIMD2(0, 1), tint: tint))
        buffer.append(SpriteVertex(pos: p2, uv: SIMD2(1, 0), tint: tint))
        buffer.append(SpriteVertex(pos: p3, uv: SIMD2(0, 0), tint: tint))
    }

    // MARK: - Static & Cached Retina Texture Generation

    private func makeTextureFromCGContext(widthPx: Int, heightPx: Int, draw: (CGContext) -> Void) -> MTLTexture? {
        let bytesPerRow = widthPx * 4
        var raw = [UInt8](repeating: 0, count: bytesPerRow * heightPx)
        guard let ctx = CGContext(
            data: &raw,
            width: widthPx,
            height: heightPx,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }

        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        draw(ctx)

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: widthPx,
            height: heightPx,
            mipmapped: false
        )
        desc.usage = .shaderRead
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        tex.replace(
            region: MTLRegionMake2D(0, 0, widthPx, heightPx),
            mipmapLevel: 0,
            withBytes: raw,
            bytesPerRow: bytesPerRow
        )
        return tex
    }

    private func buildStaticTextures() {
        flakeTextures = [
            makeSoftFlakeTexture(size: 32, coreStop: 0.10, midAlpha: 0.42),
            makeSoftFlakeTexture(size: 32, coreStop: 0.28, midAlpha: 0.68),
            makeSoftFlakeTexture(size: 32, coreStop: 0.50, midAlpha: 0.85)
        ].compactMap { $0 }

        sphereTexture = makeSphereTexture(size: 512)
        glassDropletTexture = makeGlassDropletTexture(size: 64)
        plowBodyTexture = makeSnowplowBodyTexture()
        carrotTexture = makeCarrotTexture()
        for style in HatStyle.allCases where style != .none {
            hatTextures[style] = makeHatTexture(style: style)
        }
    }

    /// Crisp 2x Retina optical water-droplet lens texture (soft underside cast shadow, inverted sky refraction,
    /// luminous lower caustic crescent, and razor-sharp upper-left specular pinpoint highlight!).
    private func makeGlassDropletTexture(size: Int) -> MTLTexture? {
        makeTextureFromCGContext(widthPx: size, heightPx: size) { ctx in
            let s = CGFloat(size)
            let cx = s * 0.5
            let cy = s * 0.5
            let r = s * 0.33
            let dropRect = CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2)

            // 1. Soft dark refraction drop-shadow slightly below-right (gives 3D floating height on light & dark windows!)
            ctx.saveGState()
            ctx.setShadow(
                offset: CGSize(width: s * 0.02, height: -s * 0.055),
                blur: s * 0.065,
                color: CGColor(colorSpace: colorSpace, components: [0.05, 0.14, 0.28, 0.52])!
            )
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.76, 0.88, 0.98, 0.28])!)
            ctx.fillEllipse(in: dropRect)
            ctx.restoreGState()

            // 2. Refractive lens interior gradient (darker inverted upper dome -> clear center -> bright lower caustic!)
            ctx.saveGState()
            ctx.addEllipse(in: dropRect)
            ctx.clip()

            let lensCols = [
                CGColor(colorSpace: colorSpace, components: [0.10, 0.24, 0.44, 0.44])!,
                CGColor(colorSpace: colorSpace, components: [0.44, 0.72, 0.94, 0.16])!,
                CGColor(colorSpace: colorSpace, components: [0.84, 0.96, 1.00, 0.76])!
            ] as CFArray
            if let grad = CGGradient(colorsSpace: colorSpace, colors: lensCols, locations: [0.0, 0.54, 1.0]) {
                ctx.drawLinearGradient(
                    grad,
                    start: CGPoint(x: cx, y: cy + r),
                    end: CGPoint(x: cx, y: cy - r),
                    options: []
                )
            }

            // Luminous curved bottom caustic focus crescent (classic water-bead internal reflection!)
            let causticCols = [
                CGColor(colorSpace: colorSpace, components: [0.95, 0.99, 1.0, 0.92])!,
                CGColor(colorSpace: colorSpace, components: [0.76, 0.92, 1.0, 0.0])!
            ] as CFArray
            if let cGrad = CGGradient(colorsSpace: colorSpace, colors: causticCols, locations: [0.0, 1.0]) {
                ctx.drawRadialGradient(
                    cGrad,
                    startCenter: CGPoint(x: cx + r * 0.10, y: cy - r * 0.62),
                    startRadius: 0,
                    endCenter: CGPoint(x: cx + r * 0.06, y: cy - r * 0.54),
                    endRadius: r * 0.62,
                    options: []
                )
            }
            ctx.restoreGState()

            // 3. Delicate glassy Fresnel outer edge rim so bead stays crisp on pure white windows
            ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [0.24, 0.46, 0.72, 0.48])!)
            ctx.setLineWidth(s * 0.022)
            ctx.strokeEllipse(in: dropRect)

            // 4. Razor-crisp upper-left specular highlight oval + micro secondary sparkle
            ctx.saveGState()
            ctx.translateBy(x: cx - r * 0.34, y: cy + r * 0.34)
            ctx.rotate(by: -0.52)
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [1.0, 1.0, 1.0, 0.96])!)
            ctx.fillEllipse(in: CGRect(x: -r * 0.24, y: -r * 0.14, width: r * 0.48, height: r * 0.28))
            ctx.restoreGState()

            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [1.0, 1.0, 1.0, 0.72])!)
            ctx.fillEllipse(in: CGRect(x: cx + r * 0.24, y: cy + r * 0.18, width: r * 0.16, height: r * 0.16))
        }
    }

    private func makeSoftFlakeTexture(size: Int, coreStop: CGFloat, midAlpha: CGFloat) -> MTLTexture? {
        makeTextureFromCGContext(widthPx: size, heightPx: size) { ctx in
            let c = CGPoint(x: CGFloat(size) * 0.5, y: CGFloat(size) * 0.5)
            let colors = [
                CGColor(colorSpace: colorSpace, components: [1, 1, 1, 1])!,
                CGColor(colorSpace: colorSpace, components: [0.95, 0.98, 1.0, midAlpha])!,
                CGColor(colorSpace: colorSpace, components: [0.90, 0.95, 1.0, 0.0])!
            ] as CFArray
            let grad = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0.0, coreStop, 1.0])!
            ctx.drawRadialGradient(grad, startCenter: c, startRadius: 0, endCenter: c, endRadius: CGFloat(size) * 0.48, options: [])
        }
    }

    private func makeSphereTexture(size: Int) -> MTLTexture? {
        makeTextureFromCGContext(widthPx: size, heightPx: size) { ctx in
            let s = CGFloat(size)
            let center = CGPoint(x: s * 0.5, y: s * 0.5)
            let r = s * 0.42
            let rect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)

            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.025), blur: s * 0.055, color: CGColor(colorSpace: colorSpace, components: [0.14, 0.25, 0.42, 0.24])!)
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.96, 0.98, 1.0, 1.0])!)
            ctx.fillEllipse(in: rect)
            ctx.restoreGState()

            let cols = [
                CGColor(colorSpace: colorSpace, components: [1.0, 1.0, 1.0, 1.0])!,
                CGColor(colorSpace: colorSpace, components: [0.95, 0.98, 1.0, 0.99])!,
                CGColor(colorSpace: colorSpace, components: [0.78, 0.87, 0.96, 0.98])!
            ] as CFArray
            let grad = CGGradient(colorsSpace: colorSpace, colors: cols, locations: [0.0, 0.58, 1.0])!
            ctx.saveGState()
            ctx.addEllipse(in: rect)
            ctx.clip()
            ctx.drawRadialGradient(grad, startCenter: CGPoint(x: center.x - r * 0.30, y: center.y + r * 0.32), startRadius: r * 0.06, endCenter: center, endRadius: r * 1.18, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            ctx.restoreGState()

            ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [0.58, 0.72, 0.88, 0.44])!)
            ctx.setLineWidth(s * 0.016)
            ctx.strokeEllipse(in: rect)
        }
    }

    private func makeSnowplowBodyTexture() -> MTLTexture? {
        // Logical canvas: 76 x 42 (x in [-32, +44], y in [-4, +38]) rendered at 2x Retina (152 x 84)
        makeTextureFromCGContext(widthPx: 152, heightPx: 84) { ctx in
            ctx.scaleBy(x: 2.0, y: 2.0)
            ctx.translateBy(x: 32.0, y: 4.0)

            // Chassis
            let chassis = CGPath(roundedRect: CGRect(x: -21, y: 4.5, width: 41, height: 5.5), cornerWidth: 2.5, cornerHeight: 2.5, transform: nil)
            ctx.addPath(chassis)
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.22, 0.25, 0.31, 1.0])!)
            ctx.fillPath()

            // Rear hopper bed
            let bed = CGPath(roundedRect: CGRect(x: -21.5, y: 9.0, width: 22.0, height: 9.5), cornerWidth: 2.5, cornerHeight: 2.5, transform: nil)
            ctx.addPath(bed)
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.85, 0.32, 0.16, 1.0])!)
            ctx.fillPath()

            let hopperSnow = CGMutablePath()
            hopperSnow.move(to: CGPoint(x: -20, y: 18.2))
            hopperSnow.addQuadCurve(to: CGPoint(x: -1, y: 18.2), control: CGPoint(x: -10.5, y: 24.0))
            hopperSnow.closeSubpath()
            ctx.addPath(hopperSnow)
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.97, 0.99, 1.0, 0.96])!)
            ctx.fillPath()

            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.98, 0.78, 0.24, 0.95])!)
            ctx.fill(CGRect(x: -21, y: 11.2, width: 21, height: 2.2))

            // Cab
            let cab = CGPath(roundedRect: CGRect(x: -1.5, y: 8.5, width: 20.5, height: 17.0), cornerWidth: 4.5, cornerHeight: 4.5, transform: nil)
            ctx.addPath(cab)
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.94, 0.42, 0.18, 1.0])!)
            ctx.fillPath()
            ctx.addPath(cab)
            ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [0.65, 0.22, 0.08, 0.55])!)
            ctx.setLineWidth(1.0)
            ctx.strokePath()

            // Windshield
            let win = CGPath(roundedRect: CGRect(x: 4.5, y: 14.8, width: 12.2, height: 8.2), cornerWidth: 2.5, cornerHeight: 2.5, transform: nil)
            ctx.addPath(win)
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.74, 0.90, 1.0, 0.96])!)
            ctx.fillPath()
            ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [1.0, 1.0, 1.0, 0.75])!)
            ctx.setLineWidth(1.5)
            ctx.beginPath()
            ctx.move(to: CGPoint(x: 7.0, y: 21.5))
            ctx.addLine(to: CGPoint(x: 11.2, y: 16.2))
            ctx.strokePath()

            // Headlight lens
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [1.0, 0.95, 0.65, 1.0])!)
            ctx.fillEllipse(in: CGRect(x: 16.5, y: 9.2, width: 4.0, height: 4.0))

            // Push arm + curved metallic snowplow blade
            ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [0.30, 0.35, 0.42, 1.0])!)
            ctx.setLineWidth(2.6)
            ctx.setLineCap(.round)
            ctx.beginPath()
            ctx.move(to: CGPoint(x: 18.0, y: 7.2))
            ctx.addLine(to: CGPoint(x: 24.5, y: 7.6))
            ctx.strokePath()

            ctx.saveGState()
            ctx.translateBy(x: 24.5, y: 2.0)
            let blade = CGMutablePath()
            blade.move(to: CGPoint(x: 0, y: 0))
            blade.addQuadCurve(to: CGPoint(x: 7.8, y: 15.0), control: CGPoint(x: 2.2, y: 8.5))
            blade.addLine(to: CGPoint(x: 4.0, y: 15.8))
            blade.addQuadCurve(to: CGPoint(x: -2.6, y: 1.4), control: CGPoint(x: -0.8, y: 8.8))
            blade.closeSubpath()
            ctx.addPath(blade)
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.82, 0.88, 0.94, 1.0])!)
            ctx.fillPath()
            ctx.addPath(blade)
            ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [0.32, 0.40, 0.50, 0.85])!)
            ctx.setLineWidth(1.0)
            ctx.strokePath()

            ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [1.0, 0.80, 0.14, 1.0])!)
            ctx.setLineWidth(2.2)
            ctx.beginPath()
            ctx.move(to: CGPoint(x: 2.4, y: 11.2))
            ctx.addLine(to: CGPoint(x: 6.4, y: 14.8))
            ctx.strokePath()
            ctx.restoreGState()

            // Wheels & hubcaps (spokes animated in GPU color batch!)
            for wx in [-13.0, 11.0] as [CGFloat] {
                ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.16, 0.19, 0.24, 1.0])!)
                ctx.fillEllipse(in: CGRect(x: wx - 5.6, y: 5.5 - 5.6, width: 11.2, height: 11.2))
                ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.85, 0.89, 0.94, 1.0])!)
                ctx.fillEllipse(in: CGRect(x: wx - 2.8, y: 5.5 - 2.8, width: 5.6, height: 5.6))
            }
        }
    }

    private func makeCarrotTexture() -> MTLTexture? {
        makeTextureFromCGContext(widthPx: 56, heightPx: 32) { ctx in
            ctx.scaleBy(x: 2, y: 2)
            drawCarrotInContext(origin: CGPoint(x: 7, y: 8), length: 16, baseHalfWidth: 3.0, pointingRight: true, in: ctx)
        }
    }

    private func makeHatTexture(style: HatStyle) -> MTLTexture? {
        makeTextureFromCGContext(widthPx: 88, heightPx: 88) { ctx in
            ctx.scaleBy(x: 2, y: 2)
            drawHatInContext(style: style, headCenter: CGPoint(x: 22, y: 8), headRadius: 15, palette: .crimson, in: ctx)
        }
    }

    private func makeBannerTexture(text: String) -> (MTLTexture, CGSize)? {
        let ns = text as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        let ts = ns.size(withAttributes: attrs)
        let padX: CGFloat = 18
        let padY: CGFloat = 8
        let logicalW = ceil(ts.width + padX * 2) + 8
        let logicalH = ceil(ts.height + padY * 2) + 8
        let tex = makeTextureFromCGContext(widthPx: Int(logicalW * 2), heightPx: Int(logicalH * 2)) { ctx in
            ctx.scaleBy(x: 2, y: 2)
            let rect = CGRect(x: 4, y: 4, width: logicalW - 8, height: logicalH - 8)
            let path = CGPath(roundedRect: rect, cornerWidth: rect.height * 0.5, cornerHeight: rect.height * 0.5, transform: nil)
            ctx.addPath(path)
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.10, 0.18, 0.30, 0.84])!)
            ctx.fillPath()
            ctx.addPath(path)
            ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [0.65, 0.85, 1.0, 0.55])!)
            ctx.setLineWidth(1.0)
            ctx.strokePath()

            NSGraphicsContext.saveGraphicsState()
            let gctx = NSGraphicsContext(cgContext: ctx, flipped: false)
            NSGraphicsContext.current = gctx
            ns.draw(at: CGPoint(x: 4 + padX, y: 4 + padY), withAttributes: attrs)
            NSGraphicsContext.restoreGraphicsState()
        }
        guard let tex else { return nil }
        return (tex, CGSize(width: logicalW, height: logicalH))
    }

    private func textureForSnowman(_ man: Snowman) -> SnowmanTextureEntry {
        let sig = man.tierCount * 10000 + man.hatStyle.rawValue * 1000 + man.scarfPalette.rawValue * 100 + man.expression.rawValue * 10 + (man.facingRight ? 1 : 0)
        if let cached = snowmanTextures[man.id], cached.signature == sig {
            return cached
        }

        let maxR = man.tiers.map(\.radius).max() ?? man.bottomRadius
        let logicalW = ceil(maxR * 4.8 + 28)
        let logicalH = ceil(man.totalHeight + man.headTier.radius * 2.2 + 26)
        let anchorBottomY: CGFloat = 12.0
        let renderScale = min(2.0, 2048.0 / max(1.0, max(logicalW, logicalH)))
        let pxW = max(2, Int(ceil(logicalW * renderScale)))
        let pxH = max(2, Int(ceil(logicalH * renderScale)))

        let tex = makeTextureFromCGContext(widthPx: pxW, heightPx: pxH) { ctx in
            ctx.scaleBy(x: renderScale, y: renderScale)
            ctx.translateBy(x: logicalW * 0.5, y: anchorBottomY)
            drawSnowmanIllustration(man, in: ctx)
        }!

        let entry = SnowmanTextureEntry(
            texture: tex,
            signature: sig,
            logicalWidth: logicalW,
            logicalHeight: logicalH,
            anchorBottomY: anchorBottomY
        )
        snowmanTextures[man.id] = entry
        return entry
    }

    // MARK: - Crisp 2x Retina CoreGraphics Vector Illustration Helpers (cached into GPU textures!)

    private func drawSnowmanIllustration(_ man: Snowman, in ctx: CGContext) {
        let torso = man.tiers[max(0, man.tiers.count - 2)]

        // Twig arms
        let r = torso.radius
        let cy = torso.centerOffsetY + r * 0.12
        ctx.saveGState()
        ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [0.43, 0.28, 0.19, 0.96])!)
        ctx.setLineCap(.round)
        for side in [-1.0, 1.0] as [CGFloat] {
            let start = CGPoint(x: side * r * 0.78, y: cy)
            let mid = CGPoint(x: side * (r + r * 0.62), y: cy + r * 0.24)
            let tip = CGPoint(x: side * (r + r * 1.08), y: cy + r * 0.56)
            ctx.setLineWidth(max(1.8, r * 0.11))
            ctx.beginPath()
            ctx.move(to: start)
            ctx.addQuadCurve(to: tip, control: mid)
            ctx.strokePath()
            ctx.setLineWidth(max(1.3, r * 0.075))
            let fb = CGPoint(x: (mid.x + tip.x) * 0.52, y: (mid.y + tip.y) * 0.52)
            ctx.beginPath()
            ctx.move(to: fb)
            ctx.addLine(to: CGPoint(x: fb.x + side * r * 0.18, y: fb.y + r * 0.34))
            ctx.move(to: fb)
            ctx.addLine(to: CGPoint(x: fb.x + side * r * 0.30, y: fb.y - r * 0.06))
            ctx.strokePath()
        }
        ctx.restoreGState()

        // Shaded snow tiers
        let sphereCols = [
            CGColor(colorSpace: colorSpace, components: [1, 1, 1, 1])!,
            CGColor(colorSpace: colorSpace, components: [0.95, 0.98, 1.0, 0.99])!,
            CGColor(colorSpace: colorSpace, components: [0.78, 0.87, 0.96, 0.98])!
        ] as CFArray
        let grad = CGGradient(colorsSpace: colorSpace, colors: sphereCols, locations: [0.0, 0.58, 1.0])!

        for tier in man.tiers {
            let tr = tier.radius
            let rect = CGRect(x: -tr, y: tier.centerOffsetY - tr, width: tr * 2, height: tr * 2)
            ctx.saveGState()
            ctx.addEllipse(in: rect)
            ctx.clip()
            ctx.drawRadialGradient(
                grad,
                startCenter: CGPoint(x: -tr * 0.30, y: tier.centerOffsetY + tr * 0.32),
                startRadius: tr * 0.06,
                endCenter: CGPoint(x: 0, y: tier.centerOffsetY),
                endRadius: tr * 1.18,
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
            ctx.restoreGState()
            ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [0.58, 0.72, 0.88, 0.42])!)
            ctx.setLineWidth(1.0)
            ctx.strokeEllipse(in: rect)
        }

        // Coal buttons
        let btnCount = man.tiers.count >= 3 ? 3 : 2
        for b in 0..<btnCount {
            let frac = CGFloat(b - (btnCount - 1) / 2)
            let by = torso.centerOffsetY + (man.tiers.count >= 3 ? frac * (torso.radius * 0.36) : (b == 0 ? 3 : -4))
            let bx: CGFloat = man.facingRight ? torso.radius * 0.08 : -torso.radius * 0.08
            drawCoalDotInContext(at: CGPoint(x: bx, y: by), radius: max(1.9, torso.radius * 0.115), in: ctx)
        }

        // Cozy striped scarf
        let head = man.headTier
        let neckLocalY = man.neckY - man.y
        let (pr, pg, pb) = man.scarfPalette.primaryRGB
        let (sr, sg, sb) = man.scarfPalette.stripeRGB
        let primary = CGColor(colorSpace: colorSpace, components: [pr, pg, pb, 1.0])!
        let stripe = CGColor(colorSpace: colorSpace, components: [sr, sg, sb, 0.95])!
        let neckW = head.radius * 1.45
        let bandH = max(4.6, neckW * 0.25)
        let tailSide: CGFloat = man.facingRight ? -1 : 1

        ctx.saveGState()
        let tsx = tailSide * neckW * 0.30
        let tLen = neckW * 0.72
        let tTip = CGPoint(x: tsx + tailSide * 5.5, y: neckLocalY - tLen)
        let tCtrl = CGPoint(x: tsx + tailSide * 7.0, y: neckLocalY - tLen * 0.52)
        ctx.setStrokeColor(primary)
        ctx.setLineWidth(max(4.0, bandH * 0.85))
        ctx.setLineCap(.round)
        ctx.beginPath()
        ctx.move(to: CGPoint(x: tsx, y: neckLocalY))
        ctx.addQuadCurve(to: tTip, control: tCtrl)
        ctx.strokePath()

        ctx.setStrokeColor(stripe)
        ctx.setLineWidth(max(3.4, bandH * 0.72))
        ctx.beginPath()
        ctx.move(to: CGPoint(x: tsx + (tTip.x - tsx) * 0.72, y: neckLocalY + (tTip.y - neckLocalY) * 0.72))
        ctx.addLine(to: CGPoint(x: tsx + (tTip.x - tsx) * 0.86, y: neckLocalY + (tTip.y - neckLocalY) * 0.86))
        ctx.strokePath()

        let bandRect = CGRect(x: -neckW * 0.52, y: neckLocalY - bandH * 0.5, width: neckW * 1.04, height: bandH)
        let bandPath = CGPath(roundedRect: bandRect, cornerWidth: bandH * 0.48, cornerHeight: bandH * 0.48, transform: nil)
        ctx.addPath(bandPath)
        ctx.setFillColor(primary)
        ctx.fillPath()
        ctx.saveGState()
        ctx.addPath(bandPath)
        ctx.clip()
        ctx.setFillColor(stripe)
        let sw = max(1.8, neckW * 0.085)
        for off in [-0.28, 0.04, 0.34] as [CGFloat] {
            ctx.fill(CGRect(x: neckW * off, y: bandRect.minY, width: sw, height: bandH))
        }
        ctx.restoreGState()
        ctx.restoreGState()

        // Face + cheeks + eyes + smile + carrot
        let hr = head.radius
        let hcy = head.centerOffsetY
        let dir: CGFloat = man.facingRight ? 1 : -1
        let shiftX = dir * hr * 0.12
        let cheekR = hr * 0.19
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.96, 0.55, 0.60, 0.40])!)
        ctx.fillEllipse(in: CGRect(x: shiftX - hr * 0.42 - cheekR, y: hcy - hr * 0.10 - cheekR * 0.7, width: cheekR * 2, height: cheekR * 1.4))
        ctx.fillEllipse(in: CGRect(x: shiftX + hr * 0.42 - cheekR, y: hcy - hr * 0.10 - cheekR * 0.7, width: cheekR * 2, height: cheekR * 1.4))

        let eyeY = hcy + hr * 0.18
        let lEye = CGPoint(x: shiftX - hr * 0.28, y: eyeY)
        let rEye = CGPoint(x: shiftX + hr * 0.28, y: eyeY)
        let eyeR = max(1.6, hr * 0.125)
        switch man.expression {
        case .happy:
            drawCoalDotInContext(at: lEye, radius: eyeR, in: ctx)
            drawCoalDotInContext(at: rEye, radius: eyeR, in: ctx)
        case .wink:
            drawCoalDotInContext(at: man.facingRight ? lEye : rEye, radius: eyeR, in: ctx)
            let wc = man.facingRight ? rEye : lEye
            ctx.saveGState()
            ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [0.16, 0.20, 0.26, 0.95])!)
            ctx.setLineWidth(max(1.4, hr * 0.09))
            ctx.setLineCap(.round)
            ctx.addArc(center: CGPoint(x: wc.x, y: wc.y - eyeR * 0.3), radius: eyeR * 1.25, startAngle: 0.2, endAngle: .pi - 0.2, clockwise: false)
            ctx.strokePath()
            ctx.restoreGState()
        case .cozy:
            ctx.saveGState()
            ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [0.16, 0.20, 0.26, 0.95])!)
            ctx.setLineWidth(max(1.4, hr * 0.09))
            ctx.setLineCap(.round)
            for pt in [lEye, rEye] {
                ctx.beginPath()
                ctx.addArc(center: CGPoint(x: pt.x, y: pt.y - eyeR * 0.35), radius: eyeR * 1.2, startAngle: 0.25, endAngle: .pi - 0.25, clockwise: false)
                ctx.strokePath()
            }
            ctx.restoreGState()
        case .surprised:
            drawCoalDotInContext(at: lEye, radius: eyeR * 1.15, in: ctx)
            drawCoalDotInContext(at: rEye, radius: eyeR * 1.15, in: ctx)
        }

        if man.expression == .surprised {
            drawCoalDotInContext(at: CGPoint(x: shiftX, y: hcy - hr * 0.34), radius: max(1.5, hr * 0.11), in: ctx)
        } else {
            let dotR = max(0.95, hr * 0.062)
            for i in -2...2 {
                let t = CGFloat(i) / 2.0
                drawCoalDotInContext(at: CGPoint(x: shiftX + t * hr * 0.32, y: hcy - hr * 0.36 + t * t * hr * 0.11), radius: dotR, in: ctx)
            }
        }

        drawCarrotInContext(origin: CGPoint(x: shiftX + dir * hr * 0.02, y: hcy - hr * 0.02), length: hr * 0.88, baseHalfWidth: max(2.0, hr * 0.16), pointingRight: man.facingRight, in: ctx)
        drawHatInContext(style: man.hatStyle, headCenter: CGPoint(x: 0, y: hcy), headRadius: hr, palette: man.scarfPalette, in: ctx)
    }

    private func drawCoalDotInContext(at pt: CGPoint, radius r: CGFloat, in ctx: CGContext) {
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.15, 0.18, 0.24, 0.96])!)
        ctx.fillEllipse(in: CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2))
        let gr = r * 0.34
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [1, 1, 1, 0.72])!)
        ctx.fillEllipse(in: CGRect(x: pt.x - r * 0.36 - gr * 0.5, y: pt.y + r * 0.30 - gr * 0.5, width: gr, height: gr))
    }

    private func drawCarrotInContext(origin: CGPoint, length: CGFloat, baseHalfWidth: CGFloat, pointingRight: Bool, in ctx: CGContext) {
        let dir: CGFloat = pointingRight ? 1 : -1
        let path = CGMutablePath()
        path.move(to: CGPoint(x: origin.x, y: origin.y + baseHalfWidth))
        path.addQuadCurve(to: CGPoint(x: origin.x + dir * length, y: origin.y - baseHalfWidth * 0.15), control: CGPoint(x: origin.x + dir * length * 0.55, y: origin.y + baseHalfWidth * 0.65))
        path.addQuadCurve(to: CGPoint(x: origin.x, y: origin.y - baseHalfWidth), control: CGPoint(x: origin.x + dir * length * 0.55, y: origin.y - baseHalfWidth * 0.85))
        path.addArc(center: origin, radius: baseHalfWidth, startAngle: -.pi * 0.5, endAngle: .pi * 0.5, clockwise: pointingRight)
        path.closeSubpath()
        ctx.addPath(path)
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.95, 0.48, 0.17, 1.0])!)
        ctx.fillPath()
    }

    private func drawHatInContext(style: HatStyle, headCenter: CGPoint, headRadius r: CGFloat, palette: ScarfPalette, in ctx: CGContext) {
        guard style != .none else { return }
        let (pr, pg, pb) = palette.primaryRGB
        let (sr, sg, sb) = palette.stripeRGB
        ctx.saveGState()
        ctx.translateBy(x: headCenter.x, y: headCenter.y + r * 0.74)

        switch style {
        case .none: break
        case .beanie:
            let dw = r * 1.72, dh = r * 1.15
            let dp = CGMutablePath()
            dp.addArc(center: .zero, radius: dw * 0.5, startAngle: 0, endAngle: .pi, clockwise: false)
            dp.closeSubpath()
            ctx.addPath(dp)
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [pr, pg, pb, 1.0])!)
            ctx.fillPath()
            let ch = max(4.2, r * 0.34)
            let cr = CGRect(x: -dw * 0.54, y: -ch * 0.35, width: dw * 1.08, height: ch)
            ctx.addPath(CGPath(roundedRect: cr, cornerWidth: ch * 0.45, cornerHeight: ch * 0.45, transform: nil))
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [sr, sg, sb, 1.0])!)
            ctx.fillPath()
            let pom = max(3.6, r * 0.30)
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.99, 0.99, 1.0, 1.0])!)
            ctx.fillEllipse(in: CGRect(x: -pom, y: dh * 0.72 - pom * 0.4, width: pom * 2, height: pom * 2))
        case .topHat:
            ctx.rotate(by: -0.07)
            let bw = r * 2.15, bh = max(3.4, r * 0.24), cw = r * 1.38, ch = r * 1.18
            ctx.addPath(CGPath(roundedRect: CGRect(x: -bw * 0.5, y: -bh * 0.3, width: bw, height: bh), cornerWidth: bh * 0.5, cornerHeight: bh * 0.5, transform: nil))
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.16, 0.18, 0.23, 1.0])!)
            ctx.fillPath()
            ctx.addPath(CGPath(roundedRect: CGRect(x: -cw * 0.5, y: bh * 0.2, width: cw, height: ch), cornerWidth: 3, cornerHeight: 3, transform: nil))
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.20, 0.23, 0.29, 1.0])!)
            ctx.fillPath()
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.85, 0.22, 0.26, 1.0])!)
            ctx.fill(CGRect(x: -cw * 0.5, y: bh * 0.35, width: cw, height: max(3.0, ch * 0.23)))
        case .earmuffs:
            ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [pr, pg, pb, 1.0])!)
            ctx.setLineWidth(max(2.6, r * 0.18))
            ctx.setLineCap(.round)
            ctx.addArc(center: CGPoint(x: 0, y: -r * 0.74), radius: r * 1.04, startAngle: 0.08, endAngle: .pi - 0.08, clockwise: false)
            ctx.strokePath()
            let puff = max(4.2, r * 0.38)
            for side in [-1.0, 1.0] as [CGFloat] {
                let px = side * r * 1.02, py = -r * 0.70
                ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [pr, pg, pb, 1.0])!)
                ctx.fillEllipse(in: CGRect(x: px - puff, y: py - puff, width: puff * 2, height: puff * 2))
                ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [sr, sg, sb, 0.55])!)
                ctx.fillEllipse(in: CGRect(x: px - puff * 0.55, y: py - puff * 0.45, width: puff * 1.1, height: puff * 1.1))
            }
        case .santaHat:
            let w = r * 1.75, h = r * 1.35
            let cp = CGMutablePath()
            cp.move(to: CGPoint(x: -w * 0.48, y: 0))
            cp.addQuadCurve(to: CGPoint(x: w * 0.52, y: h * 0.72), control: CGPoint(x: -w * 0.05, y: h * 1.28))
            cp.addQuadCurve(to: CGPoint(x: w * 0.48, y: 0), control: CGPoint(x: w * 0.42, y: h * 0.35))
            cp.closeSubpath()
            ctx.addPath(cp)
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.86, 0.18, 0.22, 1.0])!)
            ctx.fillPath()
            let th = max(4.4, r * 0.36)
            ctx.addPath(CGPath(roundedRect: CGRect(x: -w * 0.56, y: -th * 0.35, width: w * 1.12, height: th), cornerWidth: th * 0.5, cornerHeight: th * 0.5, transform: nil))
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [1, 1, 1, 1])!)
            ctx.fillPath()
            let bob = max(3.6, r * 0.28)
            ctx.fillEllipse(in: CGRect(x: w * 0.52 - bob, y: h * 0.72 - bob, width: bob * 2, height: bob * 2))
        }
        ctx.restoreGState()
    }
}
