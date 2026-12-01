import AppKit
import CoreGraphics

enum SurfaceID: Hashable {
    case screenBottom
    case dock
    case window(CGWindowID)
}

struct TrackedLedge {
    let id: SurfaceID
    /// Horizontal span in screen-local coordinates (Y up from screen bottom-left)
    let xMin: CGFloat
    let xMax: CGFloat
    /// Top surface Y in screen-local coordinates
    let y: CGFloat
    /// Full window rect in screen-local coordinates (for collision/occlusion)
    let rect: CGRect
    /// Unoccluded horizontal intervals along the top edge [minX, maxX]
    let visibleSpans: [(CGFloat, CGFloat)]
    /// Whether this surface is a normal app window (vs dock/floor)
    let isWindow: Bool
    /// Maximum vertical clearance above the ledge (e.g., below menu bar)
    let topClearance: CGFloat
}

struct ScreenWindowSnapshot {
    let ledges: [TrackedLedge]
    let hasFullScreenApp: Bool
    let dockRect: CGRect?
}

/// Tracks visible macOS windows and Dock geometry per NSScreen using CGWindowListCopyWindowInfo
/// (requires zero Accessibility or Screen Recording permissions).
@MainActor
final class WindowTracker {
    private let ownPID = ProcessInfo.processInfo.processIdentifier

    private let ignoredOwners: Set<String> = [
        "Window Server",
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

    func captureSnapshot(for screen: NSScreen, includeWindows: Bool) -> ScreenWindowSnapshot {
        let screenFrame = screen.frame
        let localWidth = screenFrame.width
        let localHeight = screenFrame.height
        let menuBarBottomY = screen.visibleFrame.maxY - screenFrame.minY

        let primaryHeight = NSScreen.screens
            .first(where: { abs($0.frame.origin.x) < 0.5 && abs($0.frame.origin.y) < 0.5 })?
            .frame.height ?? NSScreen.main?.frame.height ?? localHeight

        guard let infoList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return makeFallbackSnapshot(
                localWidth: localWidth,
                localHeight: localHeight,
                menuBarBottomY: menuBarBottomY,
                screen: screen
            )
        }

        struct RawWindow {
            let id: CGWindowID
            let localRect: CGRect
            let owner: String
            let layer: Int
        }

        var normalWindows: [RawWindow] = []
        var dockLocalRect: CGRect?
        var hasFullScreen = false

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

            // Convert Quartz global (top-left of primary, Y down) -> AppKit global (bottom-left of primary, Y up)
            let appKitRect = CGRect(
                x: qRect.origin.x,
                y: primaryHeight - (qRect.origin.y + qRect.height),
                width: qRect.width,
                height: qRect.height
            )

            // Check intersection with this screen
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

            // Detect Dock pill at bottom of screen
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

            if layer != 0 { continue }
            if ignoredOwners.contains(owner) { continue }

            // Ignore Finder desktop background window
            if owner == "Finder" && localRect.width >= localWidth - 2 && localRect.height >= localHeight - 2 {
                continue
            }

            // Detect full-screen application covering full screen including menu bar area
            if localRect.width >= localWidth - 2 &&
                localRect.height >= localHeight - 2 &&
                localRect.minX <= 2 &&
                localRect.minY <= 2 {
                hasFullScreen = true
                continue
            }

            // Filter tiny helper windows / popovers
            if localRect.width < 110 || localRect.height < 55 { continue }

            normalWindows.append(RawWindow(id: windowID, localRect: localRect, owner: owner, layer: layer))
        }

        // Fallback dock detection from visibleFrame bottom inset if CGWindow didn't expose Dock pill
        if dockLocalRect == nil {
            let bottomInset = screen.visibleFrame.minY - screenFrame.minY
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

        // 1. Screen bottom surface (occluded by Dock horizontal span if Dock is visible at bottom)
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
            y: 0,
            rect: CGRect(x: 0, y: -40, width: localWidth, height: 40),
            visibleSpans: bottomSpans,
            isWindow: false,
            topClearance: localHeight
        ))

        // 2. Dock top surface
        if let dock = dockLocalRect {
            let dMinX = max(0, dock.minX + 8)
            let dMaxX = min(localWidth, dock.maxX - 8)
            if dMaxX - dMinX > 40 {
                ledges.append(TrackedLedge(
                    id: .dock,
                    xMin: dMinX,
                    xMax: dMaxX,
                    y: dock.maxY - 2,
                    rect: dock,
                    visibleSpans: [(dMinX, dMaxX)],
                    isWindow: false,
                    topClearance: max(0, menuBarBottomY - dock.maxY)
                ))
            }
        }

        // 3. Normal application windows (front-to-back occlusion)
        if includeWindows {
            var occluders: [CGRect] = []
            // Cap tracked windows to keep physics super crisp even with 40 windows open
            let maxTrackedWindows = 18
            var addedCount = 0

            for win in normalWindows {
                if addedCount >= maxTrackedWindows { break }

                let r = win.localRect
                let topY = r.maxY
                // Clamp ledge x to screen bounds with slight corner inset for rounded macOS window corners
                let cornerInset: CGFloat = 10
                let xMin = max(0, r.minX + cornerInset)
                let xMax = min(localWidth, r.maxX - cornerInset)

                if xMax - xMin >= 70 && topY >= 24 && topY <= localHeight - 16 {
                    // Subtract any front windows whose vertical bounds cover this top ledge
                    var spans: [(CGFloat, CGFloat)] = [(xMin, xMax)]
                    for front in occluders {
                        if front.minY <= topY + 12 && front.maxY >= topY - 4 {
                            spans = subtractInterval(from: spans, remove: (front.minX - 2, front.maxX + 2))
                            if spans.isEmpty { break }
                        }
                    }

                    // Only keep if at least some meaningful portion of the top edge is visible
                    let visibleWidth = spans.reduce(CGFloat(0)) { $0 + ($1.1 - $1.0) }
                    if visibleWidth >= 32 {
                        let rawClearance = menuBarBottomY - topY
                        // Even when a window is snapped right beneath the menu bar (rawClearance ~ 0),
                        // allow a cozy snow trim along its top edge (overlay level 21 stays behind menu bar level 24).
                        let effectiveY = rawClearance < 6 ? (topY - 5) : (topY - 1)
                        let effectiveClearance = max(14, rawClearance)
                        ledges.append(TrackedLedge(
                            id: .window(win.id),
                            xMin: xMin,
                            xMax: xMax,
                            y: effectiveY,
                            rect: r,
                            visibleSpans: spans,
                            isWindow: true,
                            topClearance: effectiveClearance
                        ))
                        addedCount += 1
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

    private func makeFallbackSnapshot(
        localWidth: CGFloat,
        localHeight: CGFloat,
        menuBarBottomY: CGFloat,
        screen: NSScreen
    ) -> ScreenWindowSnapshot {
        let ledge = TrackedLedge(
            id: .screenBottom,
            xMin: 0,
            xMax: localWidth,
            y: 0,
            rect: CGRect(x: 0, y: -40, width: localWidth, height: 40),
            visibleSpans: [(0, localWidth)],
            isWindow: false,
            topClearance: max(0, menuBarBottomY)
        )
        return ScreenWindowSnapshot(ledges: [ledge], hasFullScreenApp: false, dockRect: nil)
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
                if cut.0 > a {
                    result.append((a, cut.0))
                }
                if cut.1 < b {
                    result.append((cut.1, b))
                }
            }
        }
        return result
    }
}
