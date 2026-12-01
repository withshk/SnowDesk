using System;
using System.Collections.Generic;
using System.Globalization;
using System.Windows;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using SnowDesk.Models;
using SnowDesk.Physics;

namespace SnowDesk.Rendering;

/// <summary>
/// GPU-composited WPF soft 2D renderer matching the macOS KoiArt winter aesthetic:
/// pre-rendered bokeh snowflake sprites, plush curved snowdrifts, shaded rolling snowballs,
/// and cozy illustrated snowmen.
/// </summary>
public sealed class SnowCanvasElement : FrameworkElement
{
    public SnowWorld World { get; }
    private readonly SnowPreferences _preferences;
    private readonly bool _isPrimaryScreen;

    private readonly BitmapSource[] _flakeSprites = new BitmapSource[3];
    private readonly BitmapSource _sphereSprite;

    // Frozen brushes & pens for zero-allocation 60fps rendering
    private readonly Brush _shadowUnderBrush;
    private readonly Brush _groundShadowBrush;
    private readonly Pen _driftHighlightPen;
    private readonly Pen _driftRimPen;
    private readonly Brush _burstBrush;
    private readonly Brush _warmSparkleBrush;
    private readonly Brush _coolSparkleBrush;
    private readonly Brush _snapFillBrush;
    private readonly Brush _coalBrush;
    private readonly Brush _glintBrush;
    private readonly Brush _cheekBrush;
    private readonly Brush _carrotBrush;
    private readonly Pen _carrotHighlightPen;
    private readonly Brush _twigBrush;
    private readonly Brush _topHatBodyBrush;
    private readonly Brush _topHatBrimBrush;
    private readonly Brush _topHatRibbonBrush;
    private readonly Brush _santaRedBrush;
    private readonly Brush _pureWhiteBrush;
    private readonly Brush _bannerBgBrush;
    private readonly Pen _bannerBorderPen;

    private double _animPhase;
    private long _lastEventTicks = Environment.TickCount64;

    public SnowCanvasElement(SnowWorld world, SnowPreferences preferences, bool isPrimaryScreen)
    {
        World = world;
        _preferences = preferences;
        _isPrimaryScreen = isPrimaryScreen;

        IsHitTestVisible = true;
        Focusable = false;

        _flakeSprites[0] = CreateSoftFlakeBitmap(32, 0.12, 0.42);
        _flakeSprites[1] = CreateSoftFlakeBitmap(32, 0.30, 0.68);
        _flakeSprites[2] = CreateSoftFlakeBitmap(32, 0.52, 0.86);
        _sphereSprite = CreateSnowSphereBitmap(144);

        _shadowUnderBrush = FrozenBrush(Color.FromArgb(36, 46, 76, 122));
        _groundShadowBrush = FrozenBrush(Color.FromArgb(54, 36, 66, 112));
        _driftHighlightPen = FrozenPen(Color.FromArgb(235, 255, 255, 255), 1.5);
        _driftRimPen = FrozenPen(Color.FromArgb(72, 143, 184, 224), 0.8);
        _burstBrush = FrozenBrush(Color.FromArgb(235, 248, 252, 255));
        _warmSparkleBrush = FrozenBrush(Color.FromArgb(255, 255, 235, 143));
        _coolSparkleBrush = FrozenBrush(Color.FromArgb(255, 204, 242, 255));
        _snapFillBrush = FrozenBrush(Color.FromArgb(42, 140, 217, 255));
        _coalBrush = FrozenBrush(Color.FromArgb(245, 38, 46, 61));
        _glintBrush = FrozenBrush(Color.FromArgb(185, 255, 255, 255));
        _cheekBrush = FrozenBrush(Color.FromArgb(104, 245, 140, 153));
        _carrotBrush = FrozenBrush(Color.FromArgb(255, 242, 122, 43));
        _carrotHighlightPen = FrozenPen(Color.FromArgb(190, 255, 190, 112), 1.0);
        _twigBrush = FrozenBrush(Color.FromArgb(245, 110, 72, 48));
        _topHatBodyBrush = FrozenBrush(Color.FromArgb(255, 51, 59, 74));
        _topHatBrimBrush = FrozenBrush(Color.FromArgb(255, 41, 46, 59));
        _topHatRibbonBrush = FrozenBrush(Color.FromArgb(255, 217, 56, 66));
        _santaRedBrush = FrozenBrush(Color.FromArgb(255, 219, 46, 56));
        _pureWhiteBrush = FrozenBrush(Color.FromArgb(255, 255, 255, 255));
        _bannerBgBrush = FrozenBrush(Color.FromArgb(208, 26, 46, 77));
        _bannerBorderPen = FrozenPen(Color.FromArgb(145, 166, 217, 255), 1.0);
    }

    private static SolidColorBrush FrozenBrush(Color c)
    {
        var b = new SolidColorBrush(c);
        b.Freeze();
        return b;
    }

    private static Pen FrozenPen(Color c, double thickness)
    {
        var p = new Pen(FrozenBrush(c), thickness)
        {
            StartLineCap = PenLineCap.Round,
            EndLineCap = PenLineCap.Round,
            LineJoin = PenLineJoin.Round
        };
        p.Freeze();
        return p;
    }

    private Point ToSimPoint(Point wpfPoint) => new(wpfPoint.X, Math.Max(0, ActualHeight - wpfPoint.Y));
    private double ToDrawY(double simY) => ActualHeight - simY;

    // MARK: - Pointer Handling

    protected override void OnMouseLeftButtonDown(MouseButtonEventArgs e)
    {
        base.OnMouseLeftButtonDown(e);
        Point simPt = ToSimPoint(e.GetPosition(this));
        bool alt = (Keyboard.Modifiers & ModifierKeys.Alt) != 0;
        _lastEventTicks = Environment.TickCount64;

        if (World.HandleMouseDown(simPt, alt, _preferences.IsPlayMode))
        {
            CaptureMouse();
            e.Handled = true;
            UpdateCursorShape();
        }
    }

    protected override void OnMouseMove(MouseEventArgs e)
    {
        base.OnMouseMove(e);
        if (IsMouseCaptured && e.LeftButton == MouseButtonState.Pressed)
        {
            long now = Environment.TickCount64;
            double dt = Math.Clamp((now - _lastEventTicks) / 1000.0, 1.0 / 240.0, 0.05);
            _lastEventTicks = now;
            World.HandleMouseDragged(ToSimPoint(e.GetPosition(this)), dt);
            UpdateCursorShape();
            e.Handled = true;
        }
    }

    protected override void OnMouseLeftButtonUp(MouseButtonEventArgs e)
    {
        base.OnMouseLeftButtonUp(e);
        if (IsMouseCaptured)
        {
            ReleaseMouseCapture();
        }
        World.HandleMouseUp(ToSimPoint(e.GetPosition(this)));
        UpdateCursorShape();
        e.Handled = true;
    }

    protected override void OnMouseRightButtonDown(MouseButtonEventArgs e)
    {
        base.OnMouseRightButtonDown(e);
        if (World.HandleRightMouseDown(ToSimPoint(e.GetPosition(this))))
        {
            e.Handled = true;
        }
    }

    public void UpdateCursorShape()
    {
        if (World.GrabbedTarget.HasValue)
            Cursor = Cursors.Hand;
        else if (World.HoveredTarget.HasValue)
            Cursor = Cursors.Hand;
        else if (_preferences.IsPlayMode || (Keyboard.Modifiers & ModifierKeys.Alt) != 0)
            Cursor = Cursors.Cross;
        else
            Cursor = Cursors.Arrow;
    }

    // MARK: - Pre-rendered Soft Sprites

    private static BitmapSource CreateSoftFlakeBitmap(int size, double coreStop, double midAlpha)
    {
        var visual = new DrawingVisual();
        using (var dc = visual.RenderOpen())
        {
            double c = size * 0.5;
            var grad = new RadialGradientBrush(
                new GradientStopCollection
                {
                    new(Color.FromArgb(255, 255, 255, 255), 0.0),
                    new(Color.FromArgb((byte)(midAlpha * 255), 242, 250, 255), coreStop),
                    new(Color.FromArgb(0, 230, 242, 255), 1.0)
                });
            grad.Freeze();
            dc.DrawEllipse(grad, null, new Point(c, c), c * 0.96, c * 0.96);
        }
        var rtb = new RenderTargetBitmap(size, size, 96, 96, PixelFormats.Pbgra32);
        rtb.Render(visual);
        rtb.Freeze();
        return rtb;
    }

    private static BitmapSource CreateSnowSphereBitmap(int size)
    {
        var visual = new DrawingVisual();
        using (var dc = visual.RenderOpen())
        {
            double c = size * 0.5;
            double r = size * 0.42;

            // Soft baked drop shadow behind sphere
            var shadowGrad = new RadialGradientBrush(
                new GradientStopCollection
                {
                    new(Color.FromArgb(58, 36, 64, 108), 0.65),
                    new(Color.FromArgb(0, 36, 64, 108), 1.0)
                });
            shadowGrad.Freeze();
            dc.DrawEllipse(shadowGrad, null, new Point(c, c + size * 0.03), r * 1.12, r * 1.12);

            // Off-center spherical radial shading (light from upper-left)
            var ballGrad = new RadialGradientBrush(
                new GradientStopCollection
                {
                    new(Color.FromArgb(255, 255, 255, 255), 0.0),
                    new(Color.FromArgb(252, 242, 250, 255), 0.58),
                    new(Color.FromArgb(250, 199, 222, 245), 1.0)
                })
            {
                GradientOrigin = new Point(0.35, 0.34),
                Center = new Point(0.50, 0.50),
                RadiusX = 0.62,
                RadiusY = 0.62
            };
            ballGrad.Freeze();

            var rimPen = FrozenPen(Color.FromArgb(115, 148, 184, 224), size * 0.015);
            dc.DrawEllipse(ballGrad, rimPen, new Point(c, c), r, r);
        }

        var rtb = new RenderTargetBitmap(size, size, 96, 96, PixelFormats.Pbgra32);
        rtb.Render(visual);
        rtb.Freeze();
        return rtb;
    }

    // MARK: - Main Render Pass

    protected override void OnRender(DrawingContext dc)
    {
        if (ActualWidth <= 1 || ActualHeight <= 1) return;
        _animPhase += 0.06;

        // 1. Background snowflakes
        DrawSnowflakes(dc, foreground: false);

        // 2. Plush KoiArt snowdrifts on windows, Taskbar, and screen floor
        foreach (var id in World.OrderedSurfaceIds)
        {
            if (World.Surfaces.TryGetValue(id, out var surface) && surface.HasVisibleSnow)
            {
                DrawSnowSurface(dc, surface);
            }
        }

        // 3. Snap preview halo
        if (World.SnapPreview.HasValue)
        {
            DrawSnapPreview(dc, World.SnapPreview.Value);
        }

        // 4. Cozy illustrated snowmen
        foreach (var man in World.Snowmen)
        {
            bool highlighted =
                (World.HoveredTarget is { Kind: TargetKind.Snowman } h && h.Id == man.Id) ||
                (World.GrabbedTarget is { Kind: TargetKind.Snowman } g && g.Id == man.Id);
            DrawSnowman(dc, man, highlighted);
        }

        // 5. Shaded rolling snowballs
        foreach (var ball in World.Snowballs)
        {
            bool highlighted =
                (World.HoveredTarget is { Kind: TargetKind.Snowball } h && h.Id == ball.Id) ||
                (World.GrabbedTarget is { Kind: TargetKind.Snowball } g && g.Id == ball.Id);
            DrawSnowball(dc, ball, highlighted);
        }

        // 6. Burst particles, knocked-off accessories & celebration sparkles
        DrawBurstParticles(dc);
        DrawFallingAccessories(dc);
        DrawSparkles(dc);

        // 7. Crisp foreground snowflakes
        DrawSnowflakes(dc, foreground: true);

        // 8. Play Mode subtle floating banner
        if (_isPrimaryScreen && _preferences.IsPlayMode)
        {
            DrawPlayModeBanner(dc);
        }
    }

    private void DrawSnowflakes(DrawingContext dc, bool foreground)
    {
        for (int i = 0; i < World.Snowflakes.Count; i++)
        {
            var f = World.Snowflakes[i];
            bool isFg = f.Depth >= 0.72;
            if (isFg != foreground) continue;

            var sprite = _flakeSprites[Math.Clamp(f.SpriteIndex, 0, 2)];
            double drawR = f.Radius * (f.SpriteIndex == 0 ? 1.85 : 1.45);
            double dy = ToDrawY(f.Y);
            dc.PushOpacity(f.Opacity);
            dc.DrawImage(sprite, new Rect(f.X - drawR, dy - drawR, drawR * 2, drawR * 2));
            dc.Pop();
        }
    }

    private void DrawSnowSurface(DrawingContext dc, SnowSurface surface)
    {
        int count = surface.BinCount;
        if (count < 2) return;

        int i = 0;
        while (i < count)
        {
            while (i < count && (!surface.VisibleMask[i] || surface.Heights[i] <= 0.45)) i++;
            if (i >= count) break;

            int segStart = Math.Max(0, i - 1);
            int j = i;
            while (j < count && surface.VisibleMask[j] && surface.Heights[j] > 0.35) j++;
            int segEnd = Math.Min(count - 1, j);
            i = j + 1;
            if (segEnd <= segStart) continue;

            double maxH = 0;
            var pts = new List<Point>(segEnd - segStart + 1);
            for (int k = segStart; k <= segEnd; k++)
            {
                double wx = surface.WorldX(k);
                double h = surface.VisibleMask[k] ? surface.Heights[k] : 0;
                if (h > maxH) maxH = h;
                pts.Add(new Point(wx, ToDrawY(surface.Y + h)));
            }
            if (maxH <= 0.7) continue;

            double baseDrawY = ToDrawY(surface.Y - (surface.IsWindow ? 2.5 : 1.0));
            double leftX = pts[0].X;
            double rightX = pts[^1].X;

            var fillGeo = new StreamGeometry();
            var strokeGeo = new StreamGeometry();

            using (var fctx = fillGeo.Open())
            using (var sctx = strokeGeo.Open())
            {
                fctx.BeginFigure(new Point(leftX, baseDrawY), isFilled: true, isClosed: true);
                Point firstTop = new(leftX, Math.Min(baseDrawY, pts[0].Y));
                fctx.LineTo(firstTop, isStroked: false, isSmoothJoin: true);
                sctx.BeginFigure(firstTop, isFilled: false, isClosed: false);

                if (pts.Count == 2)
                {
                    fctx.LineTo(pts[1], isStroked: false, isSmoothJoin: true);
                    sctx.LineTo(pts[1], isStroked: true, isSmoothJoin: true);
                }
                else
                {
                    for (int idx = 1; idx < pts.Count - 1; idx++)
                    {
                        var mid = new Point((pts[idx].X + pts[idx + 1].X) * 0.5, (pts[idx].Y + pts[idx + 1].Y) * 0.5);
                        fctx.QuadraticBezierTo(pts[idx], mid, isStroked: false, isSmoothJoin: true);
                        sctx.QuadraticBezierTo(pts[idx], mid, isStroked: true, isSmoothJoin: true);
                    }
                    fctx.LineTo(pts[^1], isStroked: false, isSmoothJoin: true);
                    sctx.LineTo(pts[^1], isStroked: true, isSmoothJoin: true);
                }

                fctx.LineTo(new Point(rightX, baseDrawY), isStroked: false, isSmoothJoin: false);
            }
            fillGeo.Freeze();
            strokeGeo.Freeze();

            // Subtle under-shadow for contrast against light windows
            dc.PushTransform(new TranslateTransform(0, 2.0));
            dc.DrawGeometry(_shadowUnderBrush, null, fillGeo);
            dc.Pop();

            // Vertical plush Nordic snow gradient
            var grad = new LinearGradientBrush(
                new GradientStopCollection
                {
                    new(Color.FromArgb(250, 255, 255, 255), 0.0),
                    new(Color.FromArgb(245, 240, 247, 255), 0.56),
                    new(Color.FromArgb(240, 207, 227, 247), 1.0)
                },
                new Point(0, 0),
                new Point(0, 1));
            grad.Freeze();

            dc.DrawGeometry(grad, null, fillGeo);
            dc.DrawGeometry(null, _driftHighlightPen, strokeGeo);
            dc.DrawGeometry(null, _driftRimPen, strokeGeo);
        }
    }

    private void DrawSnowball(DrawingContext dc, Snowball ball, bool highlighted)
    {
        double r = ball.Radius;
        double sy = ball.SquashY;
        double sx = 1.0 / Math.Sqrt(Math.Max(0.65, sy));
        double drawBaseY = ToDrawY(ball.Y - r);

        if (ball.IsGrounded)
        {
            dc.DrawEllipse(_groundShadowBrush, null, new Point(ball.X, drawBaseY - 1), r * 0.88 * sx, Math.Max(2.2, r * 0.17));
        }

        dc.PushTransform(new TranslateTransform(ball.X, drawBaseY));
        dc.PushTransform(new ScaleTransform(sx, sy));
        dc.PushTransform(new TranslateTransform(0, -r));

        if (highlighted)
        {
            double haloR = r + 3.5 + Math.Sin(_animPhase * 2.2);
            var haloPen = FrozenPen(Color.FromArgb(212, 117, 199, 255), 2.2);
            dc.DrawEllipse(null, haloPen, new Point(0, 0), haloR, haloR);
        }

        DrawShadedSphere(dc, new Point(0, 0), r);

        // Rotating speckles clipped inside sphere
        dc.PushClip(new EllipseGeometry(new Point(0, 0), r, r));
        foreach (var sp in ball.Speckles)
        {
            double a = sp.Angle + ball.Rotation;
            double d = r * sp.DistFactor;
            double sr = Math.Max(1.2, r * sp.SizeFactor);
            double px = Math.Cos(a) * d;
            double py = -Math.Sin(a) * d;
            var brush = sp.IsHighlight
                ? FrozenBrush(Color.FromArgb(165, 255, 255, 255))
                : FrozenBrush(Color.FromArgb(108, 189, 217, 245));
            dc.DrawEllipse(brush, null, new Point(px, py), sr, sr);
        }
        dc.Pop();

        dc.Pop();
        dc.Pop();
        dc.Pop();
    }

    private void DrawShadedSphere(DrawingContext dc, Point center, double r)
    {
        double halfBox = r / 0.84;
        dc.DrawImage(_sphereSprite, new Rect(center.X - halfBox, center.Y - halfBox, halfBox * 2, halfBox * 2));
    }

    private void DrawSnowman(DrawingContext dc, Snowman man, bool highlighted)
    {
        double scale = Math.Max(0.15, man.PopScale);
        double baseDrawY = ToDrawY(man.Y);

        if (man.IsGrounded)
        {
            double br = man.BottomRadius * scale;
            dc.DrawEllipse(_groundShadowBrush, null, new Point(man.X, baseDrawY + 1), br * 1.05, Math.Max(2.8, br * 0.18));
        }

        dc.PushTransform(new TranslateTransform(man.X, baseDrawY));
        dc.PushTransform(new RotateTransform(man.WobbleAngle * 180.0 / Math.PI));
        dc.PushTransform(new ScaleTransform(scale, scale));

        if (highlighted)
        {
            var haloPen = FrozenPen(Color.FromArgb(195, 115, 199, 255), 2.4);
            foreach (var tier in man.Tiers)
                dc.DrawEllipse(null, haloPen, new Point(0, -tier.CenterOffsetY), tier.Radius + 3, tier.Radius + 3);
        }

        // 1. Twig arms
        var torso = man.Tiers.Count >= 3 ? man.Tiers[1] : man.Tiers[0];
        DrawTwigArms(dc, torso);

        // 2. Layered snow spheres
        foreach (var tier in man.Tiers)
            DrawShadedSphere(dc, new Point(0, -tier.CenterOffsetY), tier.Radius);

        // 3. Coal buttons
        int btnCount = man.Tiers.Count >= 3 ? 3 : 2;
        for (int b = 0; b < btnCount; b++)
        {
            double frac = b - (btnCount - 1) * 0.5;
            double upY = torso.CenterOffsetY + (man.Tiers.Count >= 3 ? frac * (torso.Radius * 0.36) : (b == 0 ? 3 : -4));
            double bx = man.FacingRight ? torso.Radius * 0.08 : -torso.Radius * 0.08;
            DrawCoalDot(dc, new Point(bx, -upY), Math.Max(1.9, torso.Radius * 0.115));
        }

        // 4. Swaying striped knit scarf
        var head = man.HeadTier;
        double neckLocalUp = man.NeckY - man.Y;
        DrawScarf(dc, -neckLocalUp, head.Radius * 1.45, man.ScarfPalette, man.ScarfSwayPhase, World.CurrentWind, man.FacingRight);

        // 5. Face + Carrot nose
        DrawSnowmanFace(dc, head, man.Expression, man.FacingRight);

        // 6. Hat / Earmuffs
        DrawHat(dc, man.HatStyle, new Point(0, -head.CenterOffsetY), head.Radius, man.ScarfPalette);

        dc.Pop();
        dc.Pop();
        dc.Pop();
    }

    private void DrawTwigArms(DrawingContext dc, SnowmanTier torso)
    {
        double r = torso.Radius;
        double cy = -(torso.CenterOffsetY + r * 0.12);
        var mainPen = new Pen(_twigBrush, Math.Max(1.8, r * 0.11)) { StartLineCap = PenLineCap.Round, EndLineCap = PenLineCap.Round };
        var forkPen = new Pen(_twigBrush, Math.Max(1.3, r * 0.075)) { StartLineCap = PenLineCap.Round, EndLineCap = PenLineCap.Round };

        foreach (double side in new[] { -1.0, 1.0 })
        {
            var start = new Point(side * r * 0.78, cy);
            var mid = new Point(side * (r + r * 0.62), cy - r * 0.24);
            var tip = new Point(side * (r + r * 1.08), cy - r * 0.56);

            var geo = new StreamGeometry();
            using (var ctx = geo.Open())
            {
                ctx.BeginFigure(start, false, false);
                ctx.QuadraticBezierTo(mid, tip, true, true);
            }
            dc.DrawGeometry(null, mainPen, geo);

            var forkBase = new Point((mid.X + tip.X) * 0.52, (mid.Y + tip.Y) * 0.52);
            dc.DrawLine(forkPen, forkBase, new Point(forkBase.X + side * r * 0.18, forkBase.Y - r * 0.34));
            dc.DrawLine(forkPen, forkBase, new Point(forkBase.X + side * r * 0.30, forkBase.Y + r * 0.06));
        }
    }

    private void DrawScarf(
        DrawingContext dc,
        double neckY,
        double neckWidth,
        ScarfPalette palette,
        double swayPhase,
        double wind,
        bool facingRight)
    {
        var (pr, pg, pb) = Snowman.PrimaryColor(palette);
        var (sr, sg, sb) = Snowman.StripeColor(palette);
        var primaryBrush = FrozenBrush(Color.FromRgb(pr, pg, pb));
        var stripeBrush = FrozenBrush(Color.FromArgb(242, sr, sg, sb));

        double bandH = Math.Max(4.6, neckWidth * 0.25);
        double tailSide = facingRight ? -1 : 1;
        double sway = Math.Sin(swayPhase) * 3.8 + wind * 8.0;

        double tailStartX = tailSide * neckWidth * 0.30;
        double tailLen = neckWidth * 0.72;
        var tailStart = new Point(tailStartX, neckY);
        var tailCtrl = new Point(tailStartX + tailSide * 6 + sway * 0.45, neckY + tailLen * 0.52);
        var tailTip = new Point(tailStartX + tailSide * 4 + sway, neckY + tailLen);

        var tailGeo = new StreamGeometry();
        using (var ctx = tailGeo.Open())
        {
            ctx.BeginFigure(tailStart, false, false);
            ctx.QuadraticBezierTo(tailCtrl, tailTip, true, true);
        }
        var tailPen = new Pen(primaryBrush, Math.Max(4.0, bandH * 0.85)) { StartLineCap = PenLineCap.Round, EndLineCap = PenLineCap.Round };
        dc.DrawGeometry(null, tailPen, tailGeo);

        var stripePen = new Pen(stripeBrush, Math.Max(3.4, bandH * 0.72)) { StartLineCap = PenLineCap.Round, EndLineCap = PenLineCap.Round };
        var s1 = new Point(tailStart.X + (tailTip.X - tailStart.X) * 0.72, tailStart.Y + (tailTip.Y - tailStart.Y) * 0.72);
        var s2 = new Point(tailStart.X + (tailTip.X - tailStart.X) * 0.86, tailStart.Y + (tailTip.Y - tailStart.Y) * 0.86);
        dc.DrawLine(stripePen, s1, s2);

        var bandRect = new Rect(-neckWidth * 0.52, neckY - bandH * 0.5, neckWidth * 1.04, bandH);
        dc.DrawRoundedRectangle(primaryBrush, null, bandRect, bandH * 0.48, bandH * 0.48);

        dc.PushClip(new RectangleGeometry(bandRect, bandH * 0.48, bandH * 0.48));
        double stripeW = Math.Max(1.8, neckWidth * 0.085);
        foreach (double off in new[] { -0.28, 0.04, 0.34 })
            dc.DrawRectangle(stripeBrush, null, new Rect(neckWidth * off, bandRect.Top, stripeW, bandH));
        dc.Pop();
    }

    private void DrawSnowmanFace(DrawingContext dc, SnowmanTier head, SnowmanExpression expr, bool facingRight)
    {
        double r = head.Radius;
        double cy = -head.CenterOffsetY;
        double dir = facingRight ? 1.0 : -1.0;
        double shiftX = dir * r * 0.12;

        // Rosy cheeks
        double cheekR = r * 0.19;
        dc.DrawEllipse(_cheekBrush, null, new Point(shiftX - r * 0.42, cy + r * 0.10), cheekR, cheekR * 0.7);
        dc.DrawEllipse(_cheekBrush, null, new Point(shiftX + r * 0.42, cy + r * 0.10), cheekR, cheekR * 0.7);

        double eyeY = cy - r * 0.18;
        var leftEye = new Point(shiftX - r * 0.28, eyeY);
        var rightEye = new Point(shiftX + r * 0.28, eyeY);
        double eyeR = Math.Max(1.6, r * 0.125);
        var eyeArcPen = new Pen(_coalBrush, Math.Max(1.4, r * 0.09)) { StartLineCap = PenLineCap.Round, EndLineCap = PenLineCap.Round };

        switch (expr)
        {
            case SnowmanExpression.Happy:
                DrawCoalDot(dc, leftEye, eyeR);
                DrawCoalDot(dc, rightEye, eyeR);
                break;
            case SnowmanExpression.Wink:
                DrawCoalDot(dc, facingRight ? leftEye : rightEye, eyeR);
                DrawHappyEyeArc(dc, facingRight ? rightEye : leftEye, eyeR * 1.25, eyeArcPen);
                break;
            case SnowmanExpression.Cozy:
                DrawHappyEyeArc(dc, leftEye, eyeR * 1.2, eyeArcPen);
                DrawHappyEyeArc(dc, rightEye, eyeR * 1.2, eyeArcPen);
                break;
            case SnowmanExpression.Surprised:
                DrawCoalDot(dc, leftEye, eyeR * 1.15);
                DrawCoalDot(dc, rightEye, eyeR * 1.15);
                break;
        }

        if (expr == SnowmanExpression.Surprised)
        {
            DrawCoalDot(dc, new Point(shiftX, cy + r * 0.34), Math.Max(1.5, r * 0.11));
        }
        else
        {
            double dotR = Math.Max(0.95, r * 0.062);
            for (int i = -2; i <= 2; i++)
            {
                double t = i / 2.0;
                double mx = shiftX + t * r * 0.32;
                double my = cy + r * 0.36 - (t * t) * r * 0.11;
                DrawCoalDot(dc, new Point(mx, my), dotR);
            }
        }

        DrawCarrot(dc, new Point(shiftX + dir * r * 0.02, cy + r * 0.02), r * 0.88, Math.Max(2.0, r * 0.16), facingRight);
    }

    private static void DrawHappyEyeArc(DrawingContext dc, Point center, double r, Pen pen)
    {
        var geo = new StreamGeometry();
        using (var ctx = geo.Open())
        {
            ctx.BeginFigure(new Point(center.X - r, center.Y + r * 0.25), false, false);
            ctx.QuadraticBezierTo(new Point(center.X, center.Y - r * 0.75), new Point(center.X + r, center.Y + r * 0.25), true, true);
        }
        dc.DrawGeometry(null, pen, geo);
    }

    private void DrawCoalDot(DrawingContext dc, Point p, double r)
    {
        dc.DrawEllipse(_coalBrush, null, p, r, r);
        double gr = r * 0.34;
        dc.DrawEllipse(_glintBrush, null, new Point(p.X - r * 0.32, p.Y - r * 0.28), gr * 0.55, gr * 0.55);
    }

    private void DrawCarrot(DrawingContext dc, Point origin, double length, double halfW, bool pointingRight)
    {
        double dir = pointingRight ? 1.0 : -1.0;
        var geo = new StreamGeometry();
        using (var ctx = geo.Open())
        {
            ctx.BeginFigure(new Point(origin.X, origin.Y - halfW), true, true);
            ctx.QuadraticBezierTo(
                new Point(origin.X + dir * length * 0.55, origin.Y - halfW * 0.65),
                new Point(origin.X + dir * length, origin.Y + halfW * 0.15),
                true, true);
            ctx.QuadraticBezierTo(
                new Point(origin.X + dir * length * 0.55, origin.Y + halfW * 0.85),
                new Point(origin.X, origin.Y + halfW),
                true, true);
            ctx.ArcTo(
                new Point(origin.X, origin.Y - halfW),
                new Size(halfW, halfW),
                0,
                false,
                pointingRight ? SweepDirection.Clockwise : SweepDirection.Counterclockwise,
                true, true);
        }
        dc.DrawGeometry(_carrotBrush, null, geo);
        dc.DrawLine(
            _carrotHighlightPen,
            new Point(origin.X + dir * length * 0.12, origin.Y - halfW * 0.42),
            new Point(origin.X + dir * length * 0.62, origin.Y - halfW * 0.14));
    }

    private void DrawHat(DrawingContext dc, HatStyle style, Point headCenter, double r, ScarfPalette palette)
    {
        if (style == HatStyle.None) return;

        var (pr, pg, pb) = Snowman.PrimaryColor(palette);
        var (sr, sg, sb) = Snowman.StripeColor(palette);
        var primaryBrush = FrozenBrush(Color.FromRgb(pr, pg, pb));
        var stripeBrush = FrozenBrush(Color.FromRgb(sr, sg, sb));

        dc.PushTransform(new TranslateTransform(headCenter.X, headCenter.Y - r * 0.74));

        switch (style)
        {
            case HatStyle.Beanie:
                double domeW = r * 1.72;
                double domeH = r * 1.15;
                var domeGeo = new StreamGeometry();
                using (var ctx = domeGeo.Open())
                {
                    ctx.BeginFigure(new Point(-domeW * 0.5, 0), true, true);
                    ctx.ArcTo(new Point(domeW * 0.5, 0), new Size(domeW * 0.5, domeW * 0.5), 0, false, SweepDirection.Clockwise, true, true);
                }
                dc.DrawGeometry(primaryBrush, null, domeGeo);

                double cuffH = Math.Max(4.2, r * 0.34);
                var cuffRect = new Rect(-domeW * 0.54, -cuffH * 0.65, domeW * 1.08, cuffH);
                dc.DrawRoundedRectangle(stripeBrush, FrozenPen(Color.FromArgb(90, pr, pg, pb), 1.0), cuffRect, cuffH * 0.45, cuffH * 0.45);

                double pomR = Math.Max(3.6, r * 0.30);
                dc.DrawEllipse(_pureWhiteBrush, FrozenPen(Color.FromArgb(128, 178, 199, 224), 0.8), new Point(0, -domeH * 0.72), pomR, pomR);
                break;

            case HatStyle.TopHat:
                dc.PushTransform(new RotateTransform(4.0));
                double brimW = r * 2.15;
                double brimH = Math.Max(3.4, r * 0.24);
                double crownW = r * 1.38;
                double crownH = r * 1.18;

                dc.DrawRoundedRectangle(_topHatBrimBrush, null, new Rect(-brimW * 0.5, -brimH * 0.7, brimW, brimH), brimH * 0.5, brimH * 0.5);
                dc.DrawRoundedRectangle(_topHatBodyBrush, null, new Rect(-crownW * 0.5, -brimH * 0.2 - crownH, crownW, crownH), 3, 3);
                double bandH = Math.Max(3.0, crownH * 0.23);
                dc.DrawRectangle(_topHatRibbonBrush, null, new Rect(-crownW * 0.5, -brimH * 0.35 - bandH, crownW, bandH));
                dc.Pop();
                break;

            case HatStyle.Earmuffs:
                double bandR = r * 1.04;
                var arcGeo = new StreamGeometry();
                using (var ctx = arcGeo.Open())
                {
                    ctx.BeginFigure(new Point(-bandR, r * 0.70), false, false);
                    ctx.ArcTo(new Point(bandR, r * 0.70), new Size(bandR, bandR), 0, false, SweepDirection.Clockwise, true, true);
                }
                dc.DrawGeometry(null, new Pen(primaryBrush, Math.Max(2.6, r * 0.18)) { StartLineCap = PenLineCap.Round, EndLineCap = PenLineCap.Round }, arcGeo);

                double puffR = Math.Max(4.2, r * 0.38);
                foreach (double side in new[] { -1.0, 1.0 })
                {
                    double px = side * r * 1.02;
                    double py = r * 0.70;
                    dc.DrawEllipse(primaryBrush, null, new Point(px, py), puffR, puffR);
                    dc.DrawEllipse(FrozenBrush(Color.FromArgb(140, sr, sg, sb)), null, new Point(px, py), puffR * 0.55, puffR * 0.55);
                }
                break;

            case HatStyle.SantaHat:
                double w = r * 1.75;
                double h = r * 1.35;
                var capGeo = new StreamGeometry();
                using (var ctx = capGeo.Open())
                {
                    ctx.BeginFigure(new Point(-w * 0.48, 0), true, true);
                    ctx.QuadraticBezierTo(new Point(-w * 0.05, -h * 1.28), new Point(w * 0.52, -h * 0.72), true, true);
                    ctx.QuadraticBezierTo(new Point(w * 0.42, -h * 0.35), new Point(w * 0.48, 0), true, true);
                }
                dc.DrawGeometry(_santaRedBrush, null, capGeo);

                double trimH = Math.Max(4.4, r * 0.36);
                dc.DrawRoundedRectangle(_pureWhiteBrush, null, new Rect(-w * 0.56, -trimH * 0.65, w * 1.12, trimH), trimH * 0.5, trimH * 0.5);
                double bobR = Math.Max(3.6, r * 0.28);
                dc.DrawEllipse(_pureWhiteBrush, null, new Point(w * 0.52, -h * 0.72), bobR, bobR);
                break;
        }

        dc.Pop();
    }

    private void DrawSnapPreview(DrawingContext dc, SnapPreview preview)
    {
        double pulse = 1.0 + Math.Sin(_animPhase * 2.8) * 0.07;
        double r = preview.Radius * pulse;
        var center = new Point(preview.Center.X, ToDrawY(preview.Center.Y));
        var dashPen = new Pen(FrozenBrush(Color.FromArgb(230, 89, 189, 255)), 2.0)
        {
            DashStyle = new DashStyle(new double[] { 4, 3 }, _animPhase * 2)
        };
        dc.DrawEllipse(_snapFillBrush, dashPen, center, r, r);
    }

    private void DrawBurstParticles(DrawingContext dc)
    {
        for (int i = 0; i < World.BurstParticles.Count; i++)
        {
            var p = World.BurstParticles[i];
            double a = p.Alpha;
            double r = p.Radius * (0.55 + 0.45 * a);
            dc.PushOpacity(a * 0.92);
            dc.DrawEllipse(_burstBrush, null, new Point(p.X, ToDrawY(p.Y)), r, r);
            dc.Pop();
        }
    }

    private void DrawSparkles(DrawingContext dc)
    {
        for (int i = 0; i < World.Sparkles.Count; i++)
        {
            var s = World.Sparkles[i];
            double alpha = Math.Clamp(s.Life / Math.Max(s.MaxLife, 0.01), 0, 1);
            double sz = s.Size * (0.4 + 0.6 * Math.Sin(alpha * Math.PI));

            dc.PushOpacity(alpha);
            dc.PushTransform(new TranslateTransform(s.X, ToDrawY(s.Y)));
            dc.PushTransform(new RotateTransform(s.Rotation * 180.0 / Math.PI));

            var geo = new StreamGeometry();
            using (var ctx = geo.Open())
            {
                ctx.BeginFigure(new Point(0, -sz), true, true);
                ctx.QuadraticBezierTo(new Point(sz * 0.16, -sz * 0.16), new Point(sz, 0), true, true);
                ctx.QuadraticBezierTo(new Point(sz * 0.16, sz * 0.16), new Point(0, sz), true, true);
                ctx.QuadraticBezierTo(new Point(-sz * 0.16, sz * 0.16), new Point(-sz, 0), true, true);
                ctx.QuadraticBezierTo(new Point(-sz * 0.16, -sz * 0.16), new Point(0, -sz), true, true);
            }
            dc.DrawGeometry(s.HueWarm ? _warmSparkleBrush : _coolSparkleBrush, null, geo);

            dc.Pop();
            dc.Pop();
            dc.Pop();
        }
    }

    private void DrawFallingAccessories(DrawingContext dc)
    {
        for (int i = 0; i < World.FallingAccessories.Count; i++)
        {
            var a = World.FallingAccessories[i];
            double alpha = Math.Clamp(a.Life / Math.Max(a.MaxLife, 0.01), 0, 1);
            dc.PushOpacity(alpha);
            dc.PushTransform(new TranslateTransform(a.X, ToDrawY(a.Y)));
            dc.PushTransform(new RotateTransform(a.Angle * 180.0 / Math.PI));

            if (a.Kind == AccessoryKind.Hat)
                DrawHat(dc, a.HatStyle, new Point(0, 12 * a.Scale), 15 * a.Scale, ScarfPalette.Crimson);
            else
                DrawCarrot(dc, new Point(-5 * a.Scale, 0), 14 * a.Scale, 2.6 * a.Scale, true);

            dc.Pop();
            dc.Pop();
            dc.Pop();
        }
    }

    private void DrawPlayModeBanner(DrawingContext dc)
    {
        double dpi = VisualTreeHelper.GetDpi(this).PixelsPerDip;
        var ft = new FormattedText(
            "❄️ 눈놀이 모드  ·  드래그로 눈 뭉치기·던지기·쌓기  (Ctrl+Shift+S 해제)",
            CultureInfo.CurrentUICulture,
            FlowDirection.LeftToRight,
            new Typeface(new FontFamily("Segoe UI, Malgun Gothic"), FontStyles.Normal, FontWeights.SemiBold, FontStretches.Normal),
            12.5,
            _pureWhiteBrush,
            dpi
        );

        double padX = 16, padY = 7;
        double pillW = ft.Width + padX * 2;
        double pillH = ft.Height + padY * 2;
        double pillX = (ActualWidth - pillW) * 0.5;
        double pillY = 26;

        dc.DrawRoundedRectangle(_bannerBgBrush, _bannerBorderPen, new Rect(pillX, pillY, pillW, pillH), pillH * 0.5, pillH * 0.5);
        dc.DrawText(ft, new Point(pillX + padX, pillY + padY));
    }
}
