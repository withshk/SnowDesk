import AppKit
import CoreGraphics

// Generates a crisp 1024x1024 macOS app icon (winter sky squircle with a cute illustrated snowman & snowflakes)
let outPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.png"
let size = 1024
let cs = CGColorSpaceCreateDeviceRGB()

guard let ctx = CGContext(
    data: nil,
    width: size,
    height: size,
    bitsPerComponent: 8,
    bytesPerRow: 0,
    space: cs,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
) else {
    fatalError("Failed to create CGContext")
}

let s = CGFloat(size)
let pad = s * 0.08
let iconRect = CGRect(x: pad, y: pad, width: s - pad * 2, height: s - pad * 2)
let radius = iconRect.width * 0.225
let squircle = CGPath(roundedRect: iconRect, cornerWidth: radius, cornerHeight: radius, transform: nil)

// Outer shadow + winter sky gradient
ctx.saveGState()
ctx.addPath(squircle)
ctx.clip()

let bgColors = [
    CGColor(colorSpace: cs, components: [0.11, 0.22, 0.42, 1.0])!,
    CGColor(colorSpace: cs, components: [0.22, 0.45, 0.74, 1.0])!,
    CGColor(colorSpace: cs, components: [0.46, 0.72, 0.94, 1.0])!
] as CFArray
let bgGrad = CGGradient(colorsSpace: cs, colors: bgColors, locations: [0.0, 0.55, 1.0])!
ctx.drawLinearGradient(
    bgGrad,
    start: CGPoint(x: s * 0.5, y: iconRect.maxY),
    end: CGPoint(x: s * 0.5, y: iconRect.minY),
    options: []
)

// Gentle snowy hill at bottom
let hill = CGMutablePath()
hill.move(to: CGPoint(x: iconRect.minX, y: iconRect.minY))
hill.addLine(to: CGPoint(x: iconRect.minX, y: iconRect.minY + iconRect.height * 0.27))
hill.addQuadCurve(
    to: CGPoint(x: iconRect.maxX, y: iconRect.minY + iconRect.height * 0.25),
    control: CGPoint(x: s * 0.5, y: iconRect.minY + iconRect.height * 0.37)
)
hill.addLine(to: CGPoint(x: iconRect.maxX, y: iconRect.minY))
hill.closeSubpath()
ctx.addPath(hill)
ctx.setFillColor(CGColor(colorSpace: cs, components: [0.95, 0.98, 1.0, 1.0])!)
ctx.fillPath()

// Bokeh snowflakes
let flakes: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [
    (0.24, 0.78, 18, 0.85), (0.36, 0.84, 12, 0.65), (0.76, 0.80, 20, 0.9),
    (0.82, 0.64, 14, 0.7), (0.20, 0.56, 15, 0.75), (0.68, 0.70, 11, 0.6),
    (0.28, 0.44, 10, 0.55), (0.78, 0.46, 12, 0.65), (0.50, 0.88, 13, 0.7)
]
for (fx, fy, fr, fa) in flakes {
    ctx.setFillColor(CGColor(colorSpace: cs, components: [1.0, 1.0, 1.0, fa])!)
    ctx.fillEllipse(in: CGRect(x: s * fx - fr, y: s * fy - fr, width: fr * 2, height: fr * 2))
}

// Helper for snow spheres
let sphereColors = [
    CGColor(colorSpace: cs, components: [1.0, 1.0, 1.0, 1.0])!,
    CGColor(colorSpace: cs, components: [0.94, 0.97, 1.0, 1.0])!,
    CGColor(colorSpace: cs, components: [0.76, 0.86, 0.96, 1.0])!
] as CFArray
let sphereGrad = CGGradient(colorsSpace: cs, colors: sphereColors, locations: [0.0, 0.58, 1.0])!

func drawSphere(cx: CGFloat, cy: CGFloat, r: CGFloat) {
    let rect = CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: CGColor(colorSpace: cs, components: [0.10, 0.22, 0.40, 0.28])!)
    ctx.setFillColor(CGColor(colorSpace: cs, components: [1, 1, 1, 1])!)
    ctx.fillEllipse(in: rect)
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addEllipse(in: rect)
    ctx.clip()
    ctx.drawRadialGradient(
        sphereGrad,
        startCenter: CGPoint(x: cx - r * 0.28, y: cy + r * 0.30),
        startRadius: r * 0.08,
        endCenter: CGPoint(x: cx, y: cy),
        endRadius: r * 1.15,
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
    ctx.restoreGState()
}

// Cozy 2-tier Snowman in center
drawSphere(cx: s * 0.5, cy: s * 0.38, r: s * 0.165)
drawSphere(cx: s * 0.5, cy: s * 0.59, r: s * 0.118)

// Crimson striped scarf
let scarfRect = CGRect(x: s * 0.39, y: s * 0.475, width: s * 0.22, height: s * 0.044)
let scarfPath = CGPath(roundedRect: scarfRect, cornerWidth: 22, cornerHeight: 22, transform: nil)
ctx.setFillColor(CGColor(colorSpace: cs, components: [0.85, 0.22, 0.26, 1.0])!)
ctx.addPath(scarfPath)
ctx.fillPath()

// Scarf dangling tail
ctx.setStrokeColor(CGColor(colorSpace: cs, components: [0.85, 0.22, 0.26, 1.0])!)
ctx.setLineWidth(38)
ctx.setLineCap(.round)
ctx.beginPath()
ctx.move(to: CGPoint(x: s * 0.43, y: s * 0.495))
ctx.addQuadCurve(to: CGPoint(x: s * 0.37, y: s * 0.36), control: CGPoint(x: s * 0.38, y: s * 0.43))
ctx.strokePath()

// Coal eyes & buttons
ctx.setFillColor(CGColor(colorSpace: cs, components: [0.15, 0.18, 0.24, 1.0])!)
for (ex, ey, er) in [(0.465, 0.615, 13.0), (0.545, 0.615, 13.0), (0.505, 0.415, 11.0), (0.505, 0.355, 11.0)] as [(CGFloat, CGFloat, CGFloat)] {
    ctx.fillEllipse(in: CGRect(x: s * ex - er, y: s * ey - er, width: er * 2, height: er * 2))
}

// Rosy cheeks
ctx.setFillColor(CGColor(colorSpace: cs, components: [0.96, 0.54, 0.60, 0.45])!)
ctx.fillEllipse(in: CGRect(x: s * 0.422, y: s * 0.568, width: 34, height: 22))
ctx.fillEllipse(in: CGRect(x: s * 0.556, y: s * 0.568, width: 34, height: 22))

// Carrot nose
let carrot = CGMutablePath()
carrot.move(to: CGPoint(x: s * 0.505, y: s * 0.605))
carrot.addLine(to: CGPoint(x: s * 0.615, y: s * 0.585))
carrot.addLine(to: CGPoint(x: s * 0.505, y: s * 0.565))
carrot.closeSubpath()
ctx.setFillColor(CGColor(colorSpace: cs, components: [0.95, 0.48, 0.16, 1.0])!)
ctx.addPath(carrot)
ctx.fillPath()

// Cozy knit beanie + pom-pom
let beanieDome = CGMutablePath()
beanieDome.addArc(center: CGPoint(x: s * 0.5, y: s * 0.675), radius: s * 0.105, startAngle: 0, endAngle: .pi, clockwise: false)
beanieDome.closeSubpath()
ctx.addPath(beanieDome)
ctx.setFillColor(CGColor(colorSpace: cs, components: [0.85, 0.22, 0.26, 1.0])!)
ctx.fillPath()

let cuffRect = CGRect(x: s * 0.388, y: s * 0.656, width: s * 0.224, height: s * 0.042)
ctx.addPath(CGPath(roundedRect: cuffRect, cornerWidth: 20, cornerHeight: 20, transform: nil))
ctx.setFillColor(CGColor(colorSpace: cs, components: [0.98, 0.95, 0.90, 1.0])!)
ctx.fillPath()

ctx.setFillColor(CGColor(colorSpace: cs, components: [1.0, 1.0, 1.0, 1.0])!)
ctx.fillEllipse(in: CGRect(x: s * 0.468, y: s * 0.765, width: s * 0.064, height: s * 0.064))

ctx.restoreGState()

// Subtle inner highlight border on squircle
ctx.saveGState()
ctx.addPath(squircle)
ctx.setStrokeColor(CGColor(colorSpace: cs, components: [1.0, 1.0, 1.0, 0.25])!)
ctx.setLineWidth(6)
ctx.strokePath()
ctx.restoreGState()

guard let cgImage = ctx.makeImage() else {
    fatalError("Failed to make CGImage")
}
let rep = NSBitmapImageRep(cgImage: cgImage)
guard let pngData = rep.representation(using: .png, properties: [:]) else {
    fatalError("Failed to encode PNG")
}
try pngData.write(to: URL(fileURLWithPath: outPath))
print("Generated icon PNG at \(outPath)")
