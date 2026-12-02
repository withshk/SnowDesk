import AppKit
import CoreGraphics

enum SurfaceID: Hashable, Sendable {
    case screenBottom
    case dock
    case widget(CGWindowID)
    case stageManager(CGWindowID)
    case window(CGWindowID)
    case windowBottom(CGWindowID)
}

struct ScreenMetrics: Sendable {
    let frame: CGRect
    let visibleFrame: CGRect
    let primaryHeight: CGFloat
}

/// Convex glass quad in screen-local Y-up coordinates (CCW winding: bl -> br -> tr -> tl).
/// Supports both axis-aligned windows/widgets and exact 3D-perspective Stage Manager trapezoids!
struct GlassQuad: Sendable {
    let tl: CGPoint
    let tr: CGPoint
    let br: CGPoint
    let bl: CGPoint

    init(tl: CGPoint, tr: CGPoint, br: CGPoint, bl: CGPoint) {
        self.tl = tl
        self.tr = tr
        self.br = br
        self.bl = bl
    }

    init(rect: CGRect) {
        self.tl = CGPoint(x: rect.minX, y: rect.maxY)
        self.tr = CGPoint(x: rect.maxX, y: rect.maxY)
        self.br = CGPoint(x: rect.maxX, y: rect.minY)
        self.bl = CGPoint(x: rect.minX, y: rect.minY)
    }

    var width: CGFloat { max(0, max(tr.x, br.x) - min(tl.x, bl.x)) }
    var height: CGFloat { max(0, max(tl.y, tr.y) - min(bl.y, br.y)) }
    var approxArea: CGFloat {
        let leftH = max(0, tl.y - bl.y)
        let rightH = max(0, tr.y - br.y)
        return (leftH + rightH) * 0.5 * width
    }

    var boundingRect: CGRect {
        let minX = min(min(tl.x, bl.x), min(tr.x, br.x))
        let maxX = max(max(tl.x, bl.x), max(tr.x, br.x))
        let minY = min(min(bl.y, br.y), min(tl.y, tr.y))
        let maxY = max(max(tl.y, tr.y), max(bl.y, br.y))
        return CGRect(x: minX, y: minY, width: max(0, maxX - minX), height: max(0, maxY - minY))
    }

    func offsetBy(dx: CGFloat, dy: CGFloat) -> GlassQuad {
        GlassQuad(
            tl: CGPoint(x: tl.x + dx, y: tl.y + dy),
            tr: CGPoint(x: tr.x + dx, y: tr.y + dy),
            br: CGPoint(x: br.x + dx, y: br.y + dy),
            bl: CGPoint(x: bl.x + dx, y: bl.y + dy)
        )
    }

    /// Bilinear interpolation inside the quad: u in 0...1 (left->right), v in 0...1 (bottom->top)
    func point(u: CGFloat, v: CGFloat) -> CGPoint {
        let bx = bl.x + (br.x - bl.x) * u
        let by = bl.y + (br.y - bl.y) * u
        let tx = tl.x + (tr.x - tl.x) * u
        let ty = tl.y + (tr.y - tl.y) * u
        return CGPoint(x: bx + (tx - bx) * v, y: by + (ty - by) * v)
    }

    /// Exact Euclidean inward point-in-convex-quad test (supports arbitrary 3D perspective trapezoids!)
    func contains(_ pt: CGPoint, inset: CGFloat = 0) -> Bool {
        let edges: [(CGPoint, CGPoint)] = [(bl, br), (br, tr), (tr, tl), (tl, bl)]
        for (a, b) in edges {
            let ex = b.x - a.x
            let ey = b.y - a.y
            let len = hypot(ex, ey)
            guard len > 0.5 else { return false }
            let signedDist = (ex * (pt.y - a.y) - ey * (pt.x - a.x)) / len
            if signedDist < inset { return false }
        }
        return true
    }
}

struct TrackedLedge: Sendable {
    let id: SurfaceID
    /// Horizontal span in screen-local coordinates (Y up from screen bottom-left)
    let xMin: CGFloat
    let xMax: CGFloat
    /// Top surface Y at left edge (xMin) in screen-local coordinates
    let yLeft: CGFloat
    /// Top surface Y at right edge (xMax) in screen-local coordinates (equals yLeft for flat ledges)
    let yRight: CGFloat
    /// Average top surface Y (convenience)
    var y: CGFloat { (yLeft + yRight) * 0.5 }
    /// Full window/widget rect in screen-local coordinates
    let rect: CGRect
    /// Unoccluded horizontal intervals along the top edge [minX, maxX]
    let visibleSpans: [(CGFloat, CGFloat)]
    /// True for movable app windows (supports drag/shake snow spilloff)
    let isWindow: Bool
    /// True for the optional bottom inner sill of normal app windows
    let isWindowBottom: Bool
    /// True for desktop widgets
    let isWidget: Bool
    /// True for tilted Stage Manager thumbnails
    let isStageManager: Bool
    /// Maximum vertical clearance above the ledge
    let topClearance: CGFloat
    /// Unoccluded convex glass quads (axis-aligned for windows/widgets, exact 3D trapezoid for Stage Manager cards)
    let visibleGlassQuads: [GlassQuad]

    init(
        id: SurfaceID,
        xMin: CGFloat,
        xMax: CGFloat,
        yLeft: CGFloat,
        yRight: CGFloat,
        rect: CGRect,
        visibleSpans: [(CGFloat, CGFloat)],
        isWindow: Bool,
        isWindowBottom: Bool = false,
        isWidget: Bool,
        isStageManager: Bool,
        topClearance: CGFloat,
        visibleGlassQuads: [GlassQuad]
    ) {
        self.id = id
        self.xMin = xMin
        self.xMax = xMax
        self.yLeft = yLeft
        self.yRight = yRight
        self.rect = rect
        self.visibleSpans = visibleSpans
        self.isWindow = isWindow
        self.isWindowBottom = isWindowBottom
        self.isWidget = isWidget
        self.isStageManager = isStageManager
        self.topClearance = topClearance
        self.visibleGlassQuads = visibleGlassQuads
    }
}

struct ScreenWindowSnapshot: Sendable {
    let ledges: [TrackedLedge]
    let hasFullScreenApp: Bool
    let dockRect: CGRect?
}

/// Thread-safe window, Dock, and Desktop Widget tracker using CGWindowListCopyWindowInfo.
/// Designed to run on a dedicated background DispatchQueue so WindowServer queries NEVER stutter
/// the 60fps main render loop during app/window switches or Stage Manager transitions.
final class WindowTracker: @unchecked Sendable {
    private let ownPID = ProcessInfo.processInfo.processIdentifier
    private let desktopIconLevel = Int(CGWindowLevelForKey(.desktopIconWindow))

    private let ignoredOwners: Set<String> = [
        "Window Server",
        "WindowManager",
        "Dock",
        "Control Center",
        "제어 센터",
        "SystemUIServer",
        "Notification Center",
        "알림 센터",
        "Wallpaper",
        "배경화면",
        "Spotlight",
        "AutoFill",
        "TextInputMenuAgent",
        "CoreServicesUIAgent",
        "UniversalControl",
        "ScreenCapture",
        "screencaptureui",
        "화면 캡처",
        "SnowDesk"
    ]

    private let ignoredWidgetOwners: Set<String> = [
        "Window Server",
        "WindowManager",
        "Finder",
        "Dock",
        "Wallpaper",
        "배경화면",
        "SnowDesk"
    ]

    func captureSnapshot(
        metrics: ScreenMetrics,
        includeWindows: Bool,
        includeWidgets: Bool = true,
        includeWindowBottoms: Bool = true
    ) -> ScreenWindowSnapshot {
        let screenFrame = metrics.frame
        let localWidth = screenFrame.width
        let localHeight = screenFrame.height
        let menuBarBottomY = metrics.visibleFrame.maxY - screenFrame.minY
        let primaryHeight = metrics.primaryHeight

        guard let infoList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return makeFallbackSnapshot(metrics: metrics)
        }

        struct RawWindow {
            let id: CGWindowID
            let localRect: CGRect
            let owner: String
            let layer: Int
        }

        // Pass 1: Collect Stage Manager proxy rects (owned by WindowManager at layer 0)
        // so we can both exclude duplicate app-window rects AND emit accurately tilted Stage Manager ledges!
        var stageManagerAllRects: [CGRect] = []
        var stageManagerThumbProxies: [(id: CGWindowID, rect: CGRect)] = []
        for entry in infoList {
            guard let layer = entry[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            guard let owner = entry[kCGWindowOwnerName as String] as? String, owner == "WindowManager" else { continue }
            guard let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                  let qRect = CGRect(dictionaryRepresentation: boundsDict),
                  qRect.width >= 30 && qRect.height >= 30 else { continue }

            let appKitRect = CGRect(
                x: qRect.origin.x,
                y: primaryHeight - (qRect.origin.y + qRect.height),
                width: qRect.width,
                height: qRect.height
            )
            if appKitRect.intersects(screenFrame) {
                let localRect = CGRect(
                    x: appKitRect.origin.x - screenFrame.minX,
                    y: appKitRect.origin.y - screenFrame.minY,
                    width: appKitRect.width,
                    height: appKitRect.height
                )
                stageManagerAllRects.append(localRect)

                // Actual thumbnail cards sit inside the screen edge (unlike the 66x82 floating app-icon badges at x = -7)
                // Support narrow cards too (e.g. System Settings at ~79pt wide) while excluding app-icon badges.
                let isIconBadge = (localRect.minX < 2 || localRect.maxX > localWidth - 2) ||
                    (localRect.width <= 70 && localRect.height <= 86)
                if !isIconBadge &&
                    localRect.width >= 64 && localRect.height >= 64 &&
                    localRect.width <= localWidth * 0.30 && localRect.height <= localHeight * 0.40 {
                    let wid = (entry[kCGWindowNumber as String] as? CGWindowID) ?? 0
                    // Deduplicate stacked cards belonging to the same Stage Manager group (keep frontmost)
                    let isStackedBehindExisting = stageManagerThumbProxies.contains { existing in
                        abs(existing.rect.midY - localRect.midY) < 42 &&
                        abs(existing.rect.midX - localRect.midX) < 60
                    }
                    if !isStackedBehindExisting {
                        stageManagerThumbProxies.append((id: wid, rect: localRect))
                    }
                }
            }
        }

        var normalWindows: [RawWindow] = []
        var desktopWidgets: [RawWindow] = []
        var dockLocalRect: CGRect?
        var hasFullScreen = false

        // Pass 2: Classify Dock, Desktop Widgets, and Active Application Windows (front-to-back)
        for entry in infoList {
            guard let pid = entry[kCGWindowOwnerPID as String] as? pid_t, pid != ownPID else {
                continue
            }
            let alpha = (entry[kCGWindowAlpha as String] as? Double) ?? 1.0
            if alpha <= 0.05 { continue }

            guard let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                  let qRect = CGRect(dictionaryRepresentation: boundsDict) else {
                continue
            }
            if qRect.width < 10 || qRect.height < 10 { continue }

            let appKitRect = CGRect(
                x: qRect.origin.x,
                y: primaryHeight - (qRect.origin.y + qRect.height),
                width: qRect.width,
                height: qRect.height
            )
            if !appKitRect.intersects(screenFrame) { continue }

            let localRect = CGRect(
                x: appKitRect.origin.x - screenFrame.minX,
                y: appKitRect.origin.y - screenFrame.minY,
                width: appKitRect.width,
                height: appKitRect.height
            )

            let owner = (entry[kCGWindowOwnerName as String] as? String) ?? ""
            let layer = (entry[kCGWindowLayer as String] as? Int) ?? 0
            let windowID = (entry[kCGWindowNumber as String] as? CGWindowID) ?? 0

            // Dock bar pill detection
            if owner == "Dock" && layer == 20 {
                if localRect.width >= 80 &&
                    localRect.width <= localWidth - 4 &&
                    localRect.height >= 24 &&
                    localRect.height <= localHeight * 0.28 &&
                    localRect.minY <= 18 &&
                    localRect.maxY >= 24 {
                    if let existing = dockLocalRect {
                        if localRect.width > existing.width {
                            dockLocalRect = localRect
                        }
                    } else {
                        dockLocalRect = localRect
                    }
                }
                continue
            }

            // Desktop Widget detection (macOS Sonoma+ widgets sit just above desktopIconLevel, e.g. -2147483601)
            if includeWidgets &&
                layer >= desktopIconLevel + 1 &&
                layer <= desktopIconLevel + 4 &&
                !ignoredWidgetOwners.contains(owner) {
                if localRect.width >= 100 &&
                    localRect.height >= 100 &&
                    localRect.width <= localWidth * 0.72 &&
                    localRect.height <= localHeight * 0.72 {
                    desktopWidgets.append(RawWindow(id: windowID, localRect: localRect, owner: owner, layer: layer))
                }
                continue
            }

            // Normal application windows only
            if layer != 0 { continue }
            if ignoredOwners.contains(owner) { continue }

            // Exclude Finder desktop background window
            if owner == "Finder" && localRect.width >= localWidth - 2 && localRect.height >= localHeight - 2 {
                continue
            }

            // Exclude duplicate app-window rects for Stage Manager thumbnails (we emit tilted ledges for them separately)
            let isStageManagerThumb = stageManagerAllRects.contains { sm in
                abs(sm.minX - localRect.minX) <= 10 &&
                abs(sm.minY - localRect.minY) <= 10 &&
                abs(sm.width - localRect.width) <= 10 &&
                abs(sm.height - localRect.height) <= 10
            }
            if isStageManagerThumb { continue }

            // Full-screen app detection (covers full screen including menu bar)
            if localRect.width >= localWidth - 2 &&
                localRect.height >= localHeight - 2 &&
                localRect.minX <= 2 &&
                localRect.minY <= 2 {
                hasFullScreen = true
                continue
            }

            if localRect.width < 110 || localRect.height < 55 { continue }

            normalWindows.append(RawWindow(id: windowID, localRect: localRect, owner: owner, layer: layer))
        }

        // Fallback dock detection via visibleFrame inset
        if dockLocalRect == nil {
            let bottomInset = metrics.visibleFrame.minY - screenFrame.minY
            if bottomInset >= 28 && bottomInset < localHeight * 0.25 {
                let insetMargin = min(localWidth * 0.14, 180)
                dockLocalRect = CGRect(
                    x: insetMargin,
                    y: 4,
                    width: max(120, localWidth - insetMargin * 2),
                    height: bottomInset - 4
                )
            }
        }

        var ledges: [TrackedLedge] = []

        let screenClip = CGRect(x: 0, y: 0, width: localWidth, height: menuBarBottomY)

        // 1. Screen bottom floor
        var bottomSpans: [(CGFloat, CGFloat)] = [(0, localWidth)]
        if let dock = dockLocalRect {
            bottomSpans = subtractInterval(
                from: bottomSpans,
                remove: (max(0, dock.minX + 6), min(localWidth, dock.maxX - 6))
            )
        }
        ledges.append(TrackedLedge(
            id: .screenBottom,
            xMin: 0,
            xMax: localWidth,
            yLeft: 0,
            yRight: 0,
            rect: CGRect(x: 0, y: -40, width: localWidth, height: 40),
            visibleSpans: bottomSpans,
            isWindow: false,
            isWidget: false,
            isStageManager: false,
            topClearance: localHeight,
            visibleGlassQuads: []
        ))

        // 2. Dock top surface
        if let dock = dockLocalRect {
            let dMinX = max(0, dock.minX + 8)
            let dMaxX = min(localWidth, dock.maxX - 8)
            if dMaxX - dMinX > 40 {
                let dockY = dock.maxY - 2
                ledges.append(TrackedLedge(
                    id: .dock,
                    xMin: dMinX,
                    xMax: dMaxX,
                    yLeft: dockY,
                    yRight: dockY,
                    rect: dock,
                    visibleSpans: [(dMinX, dMaxX)],
                    isWindow: false,
                    isWidget: false,
                    isStageManager: false,
                    topClearance: max(0, menuBarBottomY - dock.maxY),
                    visibleGlassQuads: []
                ))
            }
        }

        // 3. Desktop Widgets:
        // macOS desktop widgets have ~8pt transparent outer padding (leaving a ~16pt visual gap between stacked widgets!),
        // so we do NOT subtract sibling widgets above them — snow settles naturally on BOTH upper and lower widgets!
        if includeWidgets && !desktopWidgets.isEmpty {
            let windowOccluders: [CGRect] = includeWindows ? normalWindows.map(\.localRect) : []

            for widget in desktopWidgets {
                let r = widget.localRect
                // Visible rounded glass card sits ~8pt inside the window frame on macOS Sonoma+
                let visualTopY = r.maxY - 8.5
                let cornerInset: CGFloat = 20
                let xMin = max(0, r.minX + cornerInset)
                let xMax = min(localWidth, r.maxX - cornerInset)
                guard xMax - xMin >= 44 && visualTopY >= 24 && visualTopY <= menuBarBottomY - 6 else { continue }

                var spans: [(CGFloat, CGFloat)] = [(xMin, xMax)]

                // Only normal app windows (layer 0) occlude desktop widgets
                for front in windowOccluders {
                    if front.minY <= visualTopY + 12 && front.maxY >= visualTopY - 4 {
                        spans = subtractInterval(from: spans, remove: (front.minX - 2, front.maxX + 2))
                        if spans.isEmpty { break }
                    }
                }

                let visibleW = spans.reduce(CGFloat(0)) { $0 + ($1.1 - $1.0) }
                if visibleW >= 32 {
                    let widgetGlassBase = r.insetBy(dx: 10.0, dy: 10.0).intersection(screenClip)
                    let glassQuads: [GlassQuad] = widgetGlassBase.isNull
                        ? []
                        : subtractRects(from: [widgetGlassBase], occluders: windowOccluders).map { GlassQuad(rect: $0) }
                    ledges.append(TrackedLedge(
                        id: .widget(widget.id),
                        xMin: xMin,
                        xMax: xMax,
                        yLeft: visualTopY,
                        yRight: visualTopY,
                        rect: r,
                        visibleSpans: spans,
                        isWindow: false,
                        isWidget: true,
                        isStageManager: false,
                        topClearance: max(10, menuBarBottomY - visualTopY),
                        visibleGlassQuads: glassQuads
                    ))
                }
            }
        }

        // 3.5 Tilted macOS Stage Manager thumbnails (true width-aware 1-point 3D vanishing-point projection!)
        // Every Stage Manager card shares the same 3D yaw angle and camera horizon (screen vertical center),
        // so all card top/bottom edges converge toward a single universal vanishing point (xVP, horizonY).
        // Because wider cards recede deeper in Z than narrow cards, computing perspective from (xVP, horizonY)
        // and each card's exact [r.minX, r.maxX] automatically matches narrow, medium, and wide cards alike!
        if includeWindows && !stageManagerThumbProxies.isEmpty {
            let horizonY = localHeight * 0.50
            // Vertical-FOV-proportional vanishing point distance from outer strip edge (calibrated to macOS WindowManager)
            let vpDistance = localHeight * 1.144
            let windowOccluders = normalWindows.map(\.localRect)
            let topMargin: CGFloat = 0.7
            let botMargin: CGFloat = 1.5

            for proxy in stageManagerThumbProxies {
                let r = proxy.rect
                let cornerInset: CGFloat = min(7.0, r.width * 0.08)
                let xMin = max(0, r.minX + cornerInset)
                let xMax = min(localWidth, r.maxX - cornerInset)
                guard xMax - xMin >= 42 && r.maxY >= 24 && r.maxY <= menuBarBottomY - 4 else { continue }

                let isOnLeftSide = r.midX < localWidth * 0.5
                let xVP = isOnLeftSide ? vpDistance : (localWidth - vpDistance)
                let nearX = isOnLeftSide ? r.minX : r.maxX
                let farX = isOnLeftSide ? r.maxX : r.minX

                // Horizontal distances from card's near/far edges to the universal vanishing point
                let dNear = max(120.0, abs(xVP - nearX))
                let dFar = max(60.0, abs(xVP - farX))

                // Exact 1-point perspective projection along the ray toward (xVP, horizonY) for TOP edge
                let nearTop: CGFloat
                let farTop: CGFloat
                if r.maxY >= horizonY {
                    // Above horizon: outer (near) corner is highest, inner (far) corner foreshortens downward toward horizonY
                    nearTop = r.maxY - topMargin
                    farTop = horizonY + (nearTop - horizonY) * (dFar / dNear)
                } else {
                    // Below horizon: inner (far) corner is highest, outer (near) corner extends downward away from horizonY
                    farTop = r.maxY - topMargin
                    nearTop = horizonY + (farTop - horizonY) * (dNear / dFar)
                }

                // Exact 1-point perspective projection along the ray toward (xVP, horizonY) for BOTTOM edge
                let nearBot: CGFloat
                let farBot: CGFloat
                if r.minY <= horizonY {
                    // Below horizon: outer (near) bottom corner is lowest, inner (far) bottom corner rises toward horizonY
                    nearBot = r.minY + botMargin
                    farBot = horizonY + (nearBot - horizonY) * (dFar / dNear)
                } else {
                    // Above horizon: inner (far) bottom corner is lowest, outer (near) bottom corner rises away from horizonY
                    farBot = r.minY + botMargin
                    nearBot = horizonY + (farBot - horizonY) * (dNear / dFar)
                }

                // Full un-inset trapezoid corner heights at [r.minX, r.maxX]
                let fullTopLeft = isOnLeftSide ? nearTop : farTop
                let fullTopRight = isOnLeftSide ? farTop : nearTop
                let fullBotLeft = isOnLeftSide ? nearBot : farBot
                let fullBotRight = isOnLeftSide ? farBot : nearBot

                // Interpolate ledge endpoints at the exact corner-inset positions [xMin, xMax] so the slope & height stay exact!
                let fullSpan = max(1.0, r.width)
                let uMin = max(0.0, min(1.0, (xMin - r.minX) / fullSpan))
                let uMax = max(0.0, min(1.0, (xMax - r.minX) / fullSpan))
                let yLeft = fullTopLeft + (fullTopRight - fullTopLeft) * uMin
                let yRight = fullTopLeft + (fullTopRight - fullTopLeft) * uMax
                let maxTopY = max(fullTopLeft, fullTopRight)

                var spans: [(CGFloat, CGFloat)] = [(xMin, xMax)]
                for front in windowOccluders {
                    if front.minY <= maxTopY + 12 && front.maxY >= min(fullBotLeft, fullBotRight) - 4 {
                        spans = subtractInterval(from: spans, remove: (front.minX - 2, front.maxX + 2))
                        if spans.isEmpty { break }
                    }
                }

                let visibleW = spans.reduce(CGFloat(0)) { $0 + ($1.1 - $1.0) }
                if visibleW >= 28 {
                    var smQuads: [GlassQuad] = []
                    for (sx0, sx1) in spans {
                        let gx0 = max(r.minX + 3.0, sx0)
                        let gx1 = min(r.maxX - 3.0, sx1)
                        guard gx1 - gx0 >= 24 else { continue }
                        let u0 = max(0.0, min(1.0, (gx0 - r.minX) / fullSpan))
                        let u1 = max(0.0, min(1.0, (gx1 - r.minX) / fullSpan))
                        let t0 = min(menuBarBottomY, fullTopLeft + (fullTopRight - fullTopLeft) * u0)
                        let t1 = min(menuBarBottomY, fullTopLeft + (fullTopRight - fullTopLeft) * u1)
                        let b0 = max(0, fullBotLeft + (fullBotRight - fullBotLeft) * u0)
                        let b1 = max(0, fullBotLeft + (fullBotRight - fullBotLeft) * u1)
                        if (t0 - b0) >= 24 && (t1 - b1) >= 24 {
                            smQuads.append(GlassQuad(
                                tl: CGPoint(x: gx0, y: t0),
                                tr: CGPoint(x: gx1, y: t1),
                                br: CGPoint(x: gx1, y: b1),
                                bl: CGPoint(x: gx0, y: b0)
                            ))
                        }
                    }

                    ledges.append(TrackedLedge(
                        id: .stageManager(proxy.id),
                        xMin: xMin,
                        xMax: xMax,
                        yLeft: yLeft,
                        yRight: yRight,
                        rect: r,
                        visibleSpans: spans,
                        isWindow: false,
                        isWidget: false,
                        isStageManager: true,
                        topClearance: max(12, menuBarBottomY - maxTopY),
                        visibleGlassQuads: smQuads
                    ))
                }
            }
        }

        // 4. Normal active application windows (front-to-back occlusion)
        if includeWindows {
            var occluders: [CGRect] = []
            let maxTrackedWindows = 18
            var addedCount = 0

            for win in normalWindows {
                if addedCount >= maxTrackedWindows { break }

                let r = win.localRect
                let topY = r.maxY
                let cornerInset: CGFloat = 10
                let xMin = max(0, r.minX + cornerInset)
                let xMax = min(localWidth, r.maxX - cornerInset)

                if xMax - xMin >= 70 && topY >= 24 && topY <= localHeight - 16 {
                    var spans: [(CGFloat, CGFloat)] = [(xMin, xMax)]
                    for front in occluders {
                        if front.minY <= topY + 12 && front.maxY >= topY - 4 {
                            spans = subtractInterval(from: spans, remove: (front.minX - 2, front.maxX + 2))
                            if spans.isEmpty { break }
                        }
                    }

                    let visibleWidth = spans.reduce(CGFloat(0)) { $0 + ($1.1 - $1.0) }
                    if visibleWidth >= 32 {
                        let rawClearance = menuBarBottomY - topY
                        let effectiveY = rawClearance < 6 ? (topY - 3) : (topY + 0.5)
                        let effectiveClearance = max(14, rawClearance)
                        let winGlassBase = r.insetBy(dx: 2.0, dy: 2.0).intersection(screenClip)
                        let glassQuads: [GlassQuad] = winGlassBase.isNull
                            ? []
                            : subtractRects(from: [winGlassBase], occluders: occluders).map { GlassQuad(rect: $0) }
                        ledges.append(TrackedLedge(
                            id: .window(win.id),
                            xMin: xMin,
                            xMax: xMax,
                            yLeft: effectiveY,
                            yRight: effectiveY,
                            rect: r,
                            visibleSpans: spans,
                            isWindow: true,
                            isWidget: false,
                            isStageManager: false,
                            topClearance: effectiveClearance,
                            visibleGlassQuads: glassQuads
                        ))
                        addedCount += 1
                    }
                }

                // Optional bottom-edge snow sill for normal windows (snow accumulates along bottom bezel & spills off both ends!)
                let botY = r.minY
                if includeWindowBottoms && xMax - xMin >= 70 && r.height >= 80 && botY >= 14 && botY <= menuBarBottomY - 36 {
                    var botSpans: [(CGFloat, CGFloat)] = [(xMin, xMax)]
                    for front in occluders {
                        if front.minY <= botY + 12 && front.maxY >= botY - 4 {
                            botSpans = subtractInterval(from: botSpans, remove: (front.minX - 2, front.maxX + 2))
                            if botSpans.isEmpty { break }
                        }
                    }
                    let visibleBotWidth = botSpans.reduce(CGFloat(0)) { $0 + ($1.1 - $1.0) }
                    if visibleBotWidth >= 32 {
                        let effectiveBotY = botY + 1.5
                        let botClearance = min(max(12, r.height * 0.22), 34)
                        ledges.append(TrackedLedge(
                            id: .windowBottom(win.id),
                            xMin: xMin,
                            xMax: xMax,
                            yLeft: effectiveBotY,
                            yRight: effectiveBotY,
                            rect: r,
                            visibleSpans: botSpans,
                            isWindow: false,
                            isWindowBottom: true,
                            isWidget: false,
                            isStageManager: false,
                            topClearance: botClearance,
                            visibleGlassQuads: []
                        ))
                    }
                }

                occluders.append(r)
            }
        }

        return ScreenWindowSnapshot(
            ledges: ledges,
            hasFullScreenApp: hasFullScreen,
            dockRect: dockLocalRect
        )
    }

    private func makeFallbackSnapshot(metrics: ScreenMetrics) -> ScreenWindowSnapshot {
        let localWidth = metrics.frame.width
        let menuBarBottomY = metrics.visibleFrame.maxY - metrics.frame.minY
        let ledge = TrackedLedge(
            id: .screenBottom,
            xMin: 0,
            xMax: localWidth,
            yLeft: 0,
            yRight: 0,
            rect: CGRect(x: 0, y: -40, width: localWidth, height: 40),
            visibleSpans: [(0, localWidth)],
            isWindow: false,
            isWidget: false,
            isStageManager: false,
            topClearance: max(0, menuBarBottomY),
            visibleGlassQuads: []
        )
        return ScreenWindowSnapshot(ledges: [ledge], hasFullScreenApp: false, dockRect: nil)
    }

    private func subtractRects(from initial: [CGRect], occluders: [CGRect]) -> [CGRect] {
        var rects = initial
        for cut in occluders {
            if rects.isEmpty { break }
            var next: [CGRect] = []
            next.reserveCapacity(rects.count + 2)
            for r in rects {
                let inter = r.intersection(cut)
                if inter.isNull || inter.width <= 1 || inter.height <= 1 {
                    next.append(r)
                    continue
                }
                // Top strip
                if r.maxY > inter.maxY + 20 {
                    next.append(CGRect(x: r.minX, y: inter.maxY, width: r.width, height: r.maxY - inter.maxY))
                }
                // Bottom strip
                if inter.minY > r.minY + 20 {
                    next.append(CGRect(x: r.minX, y: r.minY, width: r.width, height: inter.minY - r.minY))
                }
                // Left strip (between inter.minY and inter.maxY)
                if inter.minX > r.minX + 20 {
                    next.append(CGRect(x: r.minX, y: inter.minY, width: inter.minX - r.minX, height: inter.height))
                }
                // Right strip
                if r.maxX > inter.maxX + 20 {
                    next.append(CGRect(x: inter.maxX, y: inter.minY, width: r.maxX - inter.maxX, height: inter.height))
                }
            }
            // Cap fragment count defensively so deeply layered windows stay O(1)
            if next.count > 12 {
                next.sort { ($0.width * $0.height) > ($1.width * $1.height) }
                rects = Array(next.prefix(12))
            } else {
                rects = next
            }
        }
        return rects.filter { $0.width >= 24 && $0.height >= 24 }
    }

    private func subtractInterval(
        from spans: [(CGFloat, CGFloat)],
        remove cut: (CGFloat, CGFloat)
    ) -> [(CGFloat, CGFloat)] {
        guard cut.1 > cut.0 else { return spans }
        var result: [(CGFloat, CGFloat)] = []
        result.reserveCapacity(spans.count + 1)
        for (a, b) in spans {
            if cut.1 <= a || cut.0 >= b {
                result.append((a, b))
            } else {
                if cut.0 > a { result.append((a, cut.0)) }
                if cut.1 < b { result.append((cut.1, b)) }
            }
        }
        return result
    }
}
