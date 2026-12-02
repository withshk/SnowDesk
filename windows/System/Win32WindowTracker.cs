using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Windows;
using System.Windows.Forms;

namespace SnowDesk.SystemNative;

public readonly record struct SurfaceID(SurfaceKind Kind, long Handle)
{
    public static SurfaceID ScreenBottom => new(SurfaceKind.ScreenBottom, 0);
    public static SurfaceID Taskbar => new(SurfaceKind.Taskbar, 0);
    public static SurfaceID Window(IntPtr hwnd) => new(SurfaceKind.Window, hwnd.ToInt64());
    public static SurfaceID WindowBottom(IntPtr hwnd) => new(SurfaceKind.WindowBottom, hwnd.ToInt64());
}

public enum SurfaceKind
{
    ScreenBottom,
    Taskbar,
    Window,
    WindowBottom
}

public sealed class TrackedLedge
{
    public SurfaceID Id { get; }
    public double XMin { get; }
    public double XMax { get; }
    /// <summary>Top surface Y in Y-up screen-local DIPs (0 = bottom of screen).</summary>
    public double Y { get; }
    public Rect Rect { get; }
    public List<(double Start, double End)> VisibleSpans { get; }
    public bool IsWindow { get; }
    public bool IsWindowBottom { get; }
    public double TopClearance { get; }
    public List<Rect> VisibleGlassRects { get; }

    public TrackedLedge(
        SurfaceID id,
        double xMin,
        double xMax,
        double y,
        Rect rect,
        List<(double Start, double End)> visibleSpans,
        bool isWindow,
        double topClearance,
        List<Rect>? visibleGlassRects = null,
        bool isWindowBottom = false)
    {
        Id = id;
        XMin = xMin;
        XMax = xMax;
        Y = y;
        Rect = rect;
        VisibleSpans = visibleSpans;
        IsWindow = isWindow;
        IsWindowBottom = isWindowBottom;
        TopClearance = topClearance;
        VisibleGlassRects = visibleGlassRects ?? new List<Rect>();
    }
}

public sealed class ScreenWindowSnapshot
{
    public List<TrackedLedge> Ledges { get; }
    public bool HasFullScreenApp { get; }
    public double BottomTaskbarHeight { get; }

    public ScreenWindowSnapshot(List<TrackedLedge> ledges, bool hasFullScreenApp, double bottomTaskbarHeight)
    {
        Ledges = ledges;
        HasFullScreenApp = hasFullScreenApp;
        BottomTaskbarHeight = bottomTaskbarHeight;
    }
}

/// <summary>
/// Tracks visible Win32 application windows and the Windows Taskbar per monitor
/// in Y-up screen-local DIPs matching the macOS simulation coordinate space.
/// </summary>
public sealed class Win32WindowTracker
{
    private readonly uint _ownPid = (uint)Process.GetCurrentProcess().Id;

    private static readonly HashSet<string> IgnoredClassNames = new(StringComparer.OrdinalIgnoreCase)
    {
        "Progman",
        "WorkerW",
        "Shell_TrayWnd",
        "Shell_SecondaryTrayWnd",
        "NotifyIconOverflowWindow",
        "TopLevelWindowForOverflowXamlIsland",
        "Windows.UI.Core.CoreWindow",
        "ForegroundStaging",
        "ApplicationManager_DesktopShellWindow",
        "MultitaskingViewFrame",
        "TaskListThumbnailWnd",
        "EdgeUiInputTopWndClass",
        "DV2ControlHost"
    };

    private sealed record RawWindow(IntPtr Hwnd, Rect LocalRect);

    public ScreenWindowSnapshot CaptureSnapshot(
        Screen screen,
        double dpiScaleX,
        double dpiScaleY,
        bool includeWindows,
        bool includeWindowBottoms = true)
    {
        var bounds = screen.Bounds;
        var working = screen.WorkingArea;
        double safeScaleX = Math.Max(0.5, dpiScaleX);
        double safeScaleY = Math.Max(0.5, dpiScaleY);

        double localW = bounds.Width / safeScaleX;
        double localH = bounds.Height / safeScaleY;

        // Taskbar at bottom of this monitor?
        double bottomTaskbarDip = Math.Max(0, (bounds.Bottom - working.Bottom) / safeScaleY);
        double topWorkDip = Math.Max(0, (working.Top - bounds.Top) / safeScaleY);

        var normalWindows = new List<RawWindow>();
        bool hasFullScreen = false;

        NativeMethods.EnumWindows((hwnd, _) =>
        {
            if (!NativeMethods.IsWindowVisible(hwnd) || NativeMethods.IsIconic(hwnd))
                return true;

            NativeMethods.GetWindowThreadProcessId(hwnd, out uint pid);
            if (pid == _ownPid)
                return true;

            long exStyle = NativeMethods.GetWindowLongPtr(hwnd, NativeMethods.GWL_EXSTYLE).ToInt64();
            if ((exStyle & NativeMethods.WS_EX_TOOLWINDOW) != 0)
                return true;

            if (NativeMethods.IsWindowCloaked(hwnd))
                return true;

            string cls = NativeMethods.GetWindowClassName(hwnd);
            if (IgnoredClassNames.Contains(cls))
                return true;

            if (!NativeMethods.TryGetExtendedFrameBounds(hwnd, out var r))
                return true;

            if (r.Width < 110 || r.Height < 55)
                return true;

            // Check intersection with this monitor (physical screen coordinates)
            if (r.Right <= bounds.Left || r.Left >= bounds.Right ||
                r.Bottom <= bounds.Top || r.Top >= bounds.Bottom)
                return true;

            // Convert physical screen pixels (Y-down) -> Y-up screen-local DIPs (0 = bottom of monitor)
            double lx = (r.Left - bounds.Left) / safeScaleX;
            double lw = r.Width / safeScaleX;
            double lh = r.Height / safeScaleY;
            double topYUp = localH - (r.Top - bounds.Top) / safeScaleY;
            double bottomYUp = localH - (r.Bottom - bounds.Top) / safeScaleY;

            // Full-screen app detection (covers >= 99% of full monitor bounds)
            if (r.Left <= bounds.Left + 2 &&
                r.Top <= bounds.Top + 2 &&
                r.Right >= bounds.Right - 2 &&
                r.Bottom >= bounds.Bottom - 2)
            {
                hasFullScreen = true;
                return true;
            }

            normalWindows.Add(new RawWindow(hwnd, new Rect(lx, bottomYUp, lw, Math.Max(1, topYUp - bottomYUp))));
            return true;
        }, IntPtr.Zero);

        var ledges = new List<TrackedLedge>();

        // 1. Taskbar top surface (if taskbar sits at bottom) OR screen bottom floor
        if (bottomTaskbarDip >= 20 && bottomTaskbarDip < localH * 0.28)
        {
            ledges.Add(new TrackedLedge(
                id: SurfaceID.Taskbar,
                xMin: 0,
                xMax: localW,
                y: bottomTaskbarDip - 1,
                rect: new Rect(0, 0, localW, bottomTaskbarDip),
                visibleSpans: new List<(double, double)> { (0, localW) },
                isWindow: false,
                topClearance: Math.Max(0, localH - bottomTaskbarDip)
            ));
        }
        else
        {
            ledges.Add(new TrackedLedge(
                id: SurfaceID.ScreenBottom,
                xMin: 0,
                xMax: localW,
                y: 0,
                rect: new Rect(0, -40, localW, 40),
                visibleSpans: new List<(double, double)> { (0, localW) },
                isWindow: false,
                topClearance: localH
            ));
        }

        // 2. Normal application windows with front-to-back occlusion
        if (includeWindows)
        {
            var occluders = new List<Rect>();
            int maxTracked = 18;
            int added = 0;
            double ceilingY = localH - topWorkDip;

            foreach (var win in normalWindows)
            {
                if (added >= maxTracked) break;

                Rect r = win.LocalRect;
                double topY = r.Top + r.Height; // Y-up top edge! (Rect.Y is bottomYUp)
                double cornerInset = 8.0;
                double xMin = Math.Max(0, r.X + cornerInset);
                double xMax = Math.Min(localW, r.X + r.Width - cornerInset);

                if (xMax - xMin >= 70 && topY >= 24 && topY <= localH + 4)
                {
                    var spans = new List<(double, double)> { (xMin, xMax) };
                    foreach (var front in occluders)
                    {
                        double frontMinY = front.Y;
                        double frontMaxY = front.Y + front.Height;
                        if (frontMinY <= topY + 12 && frontMaxY >= topY - 4)
                        {
                            spans = SubtractInterval(spans, front.X - 2, front.X + front.Width + 2);
                            if (spans.Count == 0) break;
                        }
                    }

                    double visibleW = 0;
                    foreach (var s in spans) visibleW += (s.Item2 - s.Item1);

                    if (visibleW >= 32)
                    {
                        double rawClearance = ceilingY - topY;
                        double effectiveY = rawClearance < 6 ? Math.Min(topY - 3, ceilingY - 8) : topY + 0.5;
                        double effectiveClearance = Math.Max(14, rawClearance);

                        // Compute exact unoccluded glass rects (in Y-up screen-local DIPs) for rain droplets & glass reflections
                        var screenClip = new Rect(0, bottomTaskbarDip, localW, Math.Max(1, ceilingY - bottomTaskbarDip));
                        var winGlass = Rect.Intersect(
                            new Rect(r.X + 2, r.Y + 2, Math.Max(0, r.Width - 4), Math.Max(0, r.Height - 4)),
                            screenClip
                        );
                        var glassRects = (!winGlass.IsEmpty && winGlass.Width >= 24 && winGlass.Height >= 24)
                            ? SubtractRects(new List<Rect> { winGlass }, occluders)
                            : new List<Rect>();

                        ledges.Add(new TrackedLedge(
                            id: SurfaceID.Window(win.Hwnd),
                            xMin: xMin,
                            xMax: xMax,
                            y: effectiveY,
                            rect: r,
                            visibleSpans: spans,
                            isWindow: true,
                            topClearance: effectiveClearance,
                            visibleGlassRects: glassRects
                        ));
                        added++;
                    }
                }

                // Optional bottom-edge snow sill for normal windows
                double botY = r.Y;
                double minBotY = Math.Max(14.0, bottomTaskbarDip + 6.0);
                if (includeWindowBottoms && xMax - xMin >= 70 && r.Height >= 80 && botY >= minBotY && botY <= ceilingY - 36)
                {
                    var botSpans = new List<(double, double)> { (xMin, xMax) };
                    foreach (var front in occluders)
                    {
                        double frontMinY = front.Y;
                        double frontMaxY = front.Y + front.Height;
                        if (frontMinY <= botY + 12 && frontMaxY >= botY - 4)
                        {
                            botSpans = SubtractInterval(botSpans, front.X - 2, front.X + front.Width + 2);
                            if (botSpans.Count == 0) break;
                        }
                    }
                    double visibleBotW = 0;
                    foreach (var s in botSpans) visibleBotW += (s.Item2 - s.Item1);
                    if (visibleBotW >= 32)
                    {
                        double effectiveBotY = botY + 1.5;
                        double botClearance = Math.Min(Math.Max(12, r.Height * 0.22), 34);
                        ledges.Add(new TrackedLedge(
                            id: SurfaceID.WindowBottom(win.Hwnd),
                            xMin: xMin,
                            xMax: xMax,
                            y: effectiveBotY,
                            rect: r,
                            visibleSpans: botSpans,
                            isWindow: false,
                            topClearance: botClearance,
                            visibleGlassRects: null,
                            isWindowBottom: true
                        ));
                    }
                }

                occluders.Add(r);
            }
        }

        return new ScreenWindowSnapshot(ledges, hasFullScreen, bottomTaskbarDip);
    }

    private static List<Rect> SubtractRects(List<Rect> initial, List<Rect> occluders)
    {
        var rects = initial;
        foreach (var cut in occluders)
        {
            if (rects.Count == 0) break;
            var next = new List<Rect>(rects.Count + 2);
            foreach (var r in rects)
            {
                var inter = Rect.Intersect(r, cut);
                if (inter.IsEmpty || inter.Width <= 1 || inter.Height <= 1)
                {
                    next.Add(r);
                    continue;
                }
                double rMaxY = r.Y + r.Height;
                double iMaxY = inter.Y + inter.Height;
                double rMaxX = r.X + r.Width;
                double iMaxX = inter.X + inter.Width;

                if (rMaxY > iMaxY + 20)
                    next.Add(new Rect(r.X, iMaxY, r.Width, rMaxY - iMaxY));
                if (inter.Y > r.Y + 20)
                    next.Add(new Rect(r.X, r.Y, r.Width, inter.Y - r.Y));
                if (inter.X > r.X + 20)
                    next.Add(new Rect(r.X, inter.Y, inter.X - r.X, inter.Height));
                if (rMaxX > iMaxX + 20)
                    next.Add(new Rect(iMaxX, inter.Y, rMaxX - iMaxX, inter.Height));
            }
            if (next.Count > 12)
            {
                next.Sort((a, b) => (b.Width * b.Height).CompareTo(a.Width * a.Height));
                rects = next.GetRange(0, 12);
            }
            else
            {
                rects = next;
            }
        }
        rects.RemoveAll(r => r.Width < 24 || r.Height < 24);
        return rects;
    }

    private static List<(double, double)> SubtractInterval(List<(double, double)> spans, double cutA, double cutB)
    {
        if (cutB <= cutA) return spans;
        var result = new List<(double, double)>(spans.Count + 1);
        foreach (var (a, b) in spans)
        {
            if (cutB <= a || cutA >= b)
            {
                result.Add((a, b));
            }
            else
            {
                if (cutA > a) result.Add((a, cutA));
                if (cutB < b) result.Add((cutB, b));
            }
        }
        return result;
    }
}
