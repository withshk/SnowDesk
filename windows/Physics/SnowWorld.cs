using System;
using System.Collections.Generic;
using System.Linq;
using System.Windows;
using SnowDesk.Models;
using SnowDesk.SystemNative;

namespace SnowDesk.Physics;

public enum TargetKind
{
    Snowball,
    Snowman,
    Snowplow
}

public readonly record struct InteractiveTarget(TargetKind Kind, Guid Id);

public readonly record struct SnapPreview(Point Center, double Radius, bool IsUpgradeToThreeTier);

public interface ISnowWorldAudio
{
    void PlaySnowCrunch(float intensity);
    void PlaySnowWhoosh(float speed);
    void PlaySnowPoof(float intensity);
    void PlaySnowmanChime();
    void PlayPop();
    void PlayWaterSplash(float intensity);
    void PlayThunder();
}

/// <summary>
/// Full per-monitor interactive desktop snow &amp; rain physics simulation (Y-up DIP coordinate space).
/// </summary>
public sealed class SnowWorld
{
    private const double Gravity = -780.0;
    private const int MaxSnowballs = 24;
    private const int MaxSnowmen = 10;
    private const int MaxSnowplows = 4;
    private int _currentMaxBurstParticles = 320;
    private int _currentMaxEmitPerEvent = 12;
    private const int MaxRainSplashes = 260;
    private const int MaxRainRipples = 96;
    private const int MaxGlassDroplets = 90;
    private const int MaxGlassGlints = 44;

    private readonly Random _rng = new();

    public Size Bounds { get; private set; }
    public ISnowWorldAudio? Audio { get; set; }

    public Dictionary<SurfaceID, SnowSurface> Surfaces { get; } = new();
    public List<SurfaceID> OrderedSurfaceIds { get; } = new();

    public List<Snowflake> Snowflakes { get; } = new();
    public List<Raindrop> Raindrops { get; } = new();
    public List<RainSplashDrop> RainSplashes { get; } = new();
    public List<RainRipple> RainRipples { get; } = new();
    public List<GlassDroplet> GlassDroplets { get; } = new();
    public List<GlassGlint> GlassGlints { get; } = new();
    public LightningBolt? ActiveLightning { get; private set; }
    public WipeSweepState? WipeSweep { get; private set; }

    public List<BurstParticle> BurstParticles { get; } = new();
    public List<SparkleParticle> Sparkles { get; } = new();
    public List<FallingAccessory> FallingAccessories { get; } = new();
    public List<Snowball> Snowballs { get; } = new();
    public List<Snowman> Snowmen { get; } = new();
    public List<Snowplow> Snowplows { get; } = new();

    public InteractiveTarget? HoveredTarget { get; private set; }
    public InteractiveTarget? GrabbedTarget { get; private set; }
    public SnapPreview? SnapPreview { get; private set; }
    public Point? PlowPlacementCursor { get; private set; }
    public bool IsAltScoopDragging { get; private set; }

    public bool IsActivelyDragging => GrabbedTarget.HasValue || IsAltScoopDragging;
    public double CurrentWind { get; private set; }

    private Point? _lastCursorPoint;
    private Vector _cursorVelocity;
    private Vector _dragVelocity;
    private Vector _dragOffset;
    private Point? _lastDragPoint;
    private double _cursorSweepMass;
    private double _cursorSweepDirection;
    private double _lastSnowballSpawnTime;

    private double _simTime;
    private double _spawnAccumulator;
    private double _rainSpawnAccumulator;
    private double _glassDropletSpawnAccum;
    private double _crunchCooldown;
    private double _splashCooldown;
    private double _lightningTimer = 7.0;

    private static double Hypot(double a, double b) => Math.Sqrt(a * a + b * b);

    public SnowWorld(Size bounds)
    {
        Bounds = bounds;
        SeedInitialAtmosphere();
    }

    public void Resize(Size newSize)
    {
        Bounds = newSize;
    }

    private void SeedInitialAtmosphere()
    {
        Snowflakes.Clear();
        int count = (int)Math.Max(45, (Bounds.Width / 1000.0) * 140.0);
        for (int i = 0; i < count; i++)
        {
            var flake = Snowflake.Spawn(Bounds.Width, Bounds.Height, 0.12, _rng);
            flake.Y = _rng.NextDouble() * Bounds.Height;
            Snowflakes.Add(flake);
        }
    }

    public void SeedWelcomeDusting()
    {
        foreach (var kv in Surfaces)
        {
            var surface = kv.Value;
            if (surface.IsWindow || surface.IsWindowBottom) continue;
            int count = surface.BinCount;
            if (count <= 6) continue;
            for (int i = 0; i < count; i++)
            {
                if (!surface.VisibleMask[i]) continue;
                double wave = Math.Sin(i * 0.14) * 3.5 + Math.Cos(i * 0.06) * 2.5;
                double baseDepth = 12.0;
                surface.SetImmediateHeight(i, Math.Max(surface.Heights[i], baseDepth + wave));
            }
        }
    }

    public void SyncSurfaces(List<TrackedLedge> ledges, double dt, SnowPreferences prefs)
    {
        bool isFirst = Surfaces.Count == 0;
        _currentMaxBurstParticles = prefs.WindowDropLimit.MaxBurstParticles();
        _currentMaxEmitPerEvent = prefs.WindowDropLimit.MaxEmitPerEvent();
        var activeIds = new HashSet<SurfaceID>();
        OrderedSurfaceIds.Clear();

        foreach (var ledge in ledges)
        {
            activeIds.Add(ledge.Id);
            OrderedSurfaceIds.Add(ledge.Id);
            double maxDepth = ledge.IsWindowBottom
                ? Math.Min(22.0, prefs.MaxSnowDepth.MaxWindowDepth() * 0.68)
                : (ledge.IsWindow ? prefs.MaxSnowDepth.MaxWindowDepth() : prefs.MaxSnowDepth.MaxBottomDepth());

            if (Surfaces.TryGetValue(ledge.Id, out var existing))
            {
                double prevX = existing.XMin;
                double prevY = existing.Y;
                var shed = existing.Sync(ledge, dt, maxDepth, _rng, _currentMaxEmitPerEvent);

                double dx = existing.XMin - prevX;
                double dy = existing.Y - prevY;
                if ((ledge.IsWindow || ledge.IsWindowBottom) && (Math.Abs(dx) > 0.01 || Math.Abs(dy) > 0.01))
                {
                    ApplyWindowMotionToEntities(existing, dx, dy, dt);
                }

                foreach (var p in shed)
                {
                    SpawnBurst(p.X, p.Y, p.Vx, p.Vy, p.Size, 2.2 + _rng.NextDouble() * 1.2, canDeposit: true);
                }
            }
            else
            {
                Surfaces[ledge.Id] = new SnowSurface(ledge);
            }
        }

        // Remove closed / minimized windows and let their snow cascade down
        var toRemove = new List<SurfaceID>();
        foreach (var kv in Surfaces)
        {
            if (!activeIds.Contains(kv.Key)) toRemove.Add(kv.Key);
        }

        int closedCap = prefs.WindowDropLimit.ClosedWindowMaxParticles();
        foreach (var id in toRemove)
        {
            var removed = Surfaces[id];
            if ((removed.IsWindow || removed.IsWindowBottom) && removed.HasVisibleSnow)
            {
                int step = Math.Max(1, removed.BinCount / Math.Max(1, closedCap));
                for (int i = 0; i < removed.BinCount; i += step)
                {
                    double h = removed.Heights[i];
                    if (h > 1.5)
                    {
                        SpawnBurst(
                            removed.WorldX(i),
                            removed.Y + h * 0.5,
                            _rng.NextDouble() * 60 - 30,
                            _rng.NextDouble() * 55 - 20,
                            Math.Min(6.0, Math.Max(2.2, h * 0.35)),
                            1.8 + _rng.NextDouble() * 1.2,
                            canDeposit: true
                        );
                    }
                }
            }

            foreach (var b in Snowballs)
            {
                if (b.AttachedSurfaceId == id)
                {
                    b.AttachedSurfaceId = null;
                    b.IsGrounded = false;
                }
            }
            foreach (var m in Snowmen)
            {
                if (m.AttachedSurfaceId == id)
                {
                    m.AttachedSurfaceId = null;
                    m.IsGrounded = false;
                }
            }
            foreach (var p in Snowplows)
            {
                if (p.AttachedSurfaceId == id)
                {
                    p.AttachedSurfaceId = null;
                    p.IsGrounded = false;
                }
            }
            ReleaseGlassDroplets(id, removed.Rect);
            Surfaces.Remove(id);
        }

        if (isFirst) SeedWelcomeDusting();
    }

    private void ApplyWindowMotionToEntities(SnowSurface surface, double dx, double dy, double dt)
    {
        double accelMag = Hypot(surface.Ax, surface.Ay);
        double speedMag = Hypot(surface.Vx, surface.Vy);

        foreach (var ball in Snowballs)
        {
            if (ball.AttachedSurfaceId != surface.Id || ball.IsGrabbed) continue;
            ball.X += dx * 0.62;
            ball.Y += dy;
            if (Math.Abs(surface.Vx) > 40)
                ball.Vx -= surface.Vx * 0.26 * Math.Min(1.0, dt * 12.0);
            if (Math.Abs(surface.Ax) > 1200)
                ball.Vx -= surface.Ax * dt * 0.30;
            if (surface.Vy < -220)
            {
                ball.AttachedSurfaceId = null;
                ball.IsGrounded = false;
                ball.Vy = Math.Max(ball.Vy, surface.Vy * 0.18);
            }
            if (ball.X < surface.XMin - 2 || ball.X > surface.XMax + 2)
            {
                ball.AttachedSurfaceId = null;
                ball.IsGrounded = false;
                ball.Vx += (ball.X < surface.XMin ? -35 : 35);
            }
        }

        var toppled = new List<int>();
        for (int i = 0; i < Snowmen.Count; i++)
        {
            var man = Snowmen[i];
            if (man.AttachedSurfaceId != surface.Id || man.IsGrabbed) continue;

            double slipFactor = Math.Abs(surface.Vx) > 90 ? 0.78 : 0.94;
            man.X += dx * slipFactor;
            man.Y += dy;
            if (Math.Abs(surface.Vx) > 55)
                man.WobbleVel -= surface.Vx * dt * 0.025;
            if (Math.Abs(surface.Ax) > 850)
                man.WobbleVel -= surface.Ax * dt * 0.0040;
            if (accelMag > 4500 || speedMag > 1050)
                man.Stability -= dt * (accelMag / 4800.0 + speedMag / 1500.0);
            if (surface.Vy < -280)
            {
                man.AttachedSurfaceId = null;
                man.IsGrounded = false;
            }
            if (man.X < surface.XMin - 4 || man.X > surface.XMax + 4)
            {
                man.AttachedSurfaceId = null;
                man.IsGrounded = false;
                man.WobbleVel += (man.X < surface.XMin ? -3.5 : 3.5);
            }
            if (man.Stability <= 0 || Math.Abs(man.WobbleAngle) > 0.68)
                toppled.Add(i);
        }

        for (int k = toppled.Count - 1; k >= 0; k--)
        {
            var man = Snowmen[toppled[k]];
            Snowmen.RemoveAt(toppled[k]);
            ShatterSnowman(man, -surface.Vx * 0.35, 140);
        }

        foreach (var plow in Snowplows)
        {
            if (plow.AttachedSurfaceId != surface.Id || plow.IsGrabbed) continue;
            plow.X += dx;
            plow.Y += dy;
            if (surface.Vy < -280 || plow.X < surface.XMin - 8 || plow.X > surface.XMax + 8)
            {
                plow.AttachedSurfaceId = null;
                plow.IsGrounded = false;
            }
        }
    }

    public void Step(double rawDt, SnowPreferences prefs, Point? cursorLocalPoint, bool altPressed)
    {
        double dt = Math.Clamp(rawDt, 1.0 / 240.0, 1.0 / 28.0);
        _simTime += dt;
        _currentMaxBurstParticles = prefs.WindowDropLimit.MaxBurstParticles();
        _currentMaxEmitPerEvent = prefs.WindowDropLimit.MaxEmitPerEvent();
        if (_currentMaxBurstParticles < int.MaxValue && BurstParticles.Count > _currentMaxBurstParticles)
            BurstParticles.RemoveRange(0, BurstParticles.Count - _currentMaxBurstParticles);
        _crunchCooldown = Math.Max(0, _crunchCooldown - dt);
        _splashCooldown = Math.Max(0, _splashCooldown - dt);

        double gust = Math.Sin(_simTime * 0.47) * 0.14 + Math.Sin(_simTime * 1.31) * 0.06;
        CurrentWind = prefs.WindStrength + gust;

        UpdateCursorState(cursorLocalPoint, dt, prefs, altPressed);

        bool isRain = prefs.WeatherMode == WeatherMode.Rain;

        if (!isRain && !prefs.IsMelting) SpawnSnowflakes(dt, prefs);
        UpdateSnowflakes(dt, prefs);

        if (isRain)
        {
            SpawnRaindrops(dt, prefs);
            SpawnGlassDroplets(dt, prefs);
            if (prefs.LightningEnabled)
                UpdateLightningScheduler(dt, prefs);
            else
                ActiveLightning = null;
        }
        else
        {
            foreach (var surface in Surfaces.Values)
            {
                if (surface.Wetness > 0)
                    surface.Wetness = Math.Max(0, surface.Wetness - dt * 0.14);
            }
        }
        UpdateRaindrops(dt, prefs);
        UpdateGlassDroplets(dt, isRain);
        UpdateRainSplashesAndRipples(dt);
        UpdateGlassGlints(dt);
        UpdateActiveLightning(dt);
        UpdateWipeSweep(dt);

        foreach (var surface in Surfaces.Values)
        {
            surface.Relax(dt);
            if (surface.IsWindowBottom)
            {
                var edgeDrips = surface.StepBottomEdgeOverflow(dt, CurrentWind, _rng);
                foreach (var drip in edgeDrips)
                {
                    SpawnBurst(drip.X, drip.Y, drip.Vx, drip.Vy, drip.Size, 2.0 + _rng.NextDouble() * 1.2, canDeposit: true);
                }
            }
            if (prefs.IsMelting)
                surface.Melt(22.0, dt);
            else if (isRain && surface.HasVisibleSnow)
                surface.Melt(12.0, dt);

            if (isRain && WipeSweep == null && surface.IsWindow)
            {
                double humidityRate = prefs.Intensity == SnowIntensity.Light ? 0.045 : 0.085;
                if (surface.Wetness < 0.92)
                    surface.Wetness = Math.Min(0.92, surface.Wetness + dt * humidityRate);
            }

            if (isRain && surface.Wetness > 0.20 && surface.IsWindow && Math.Abs(surface.Vx) > 95 &&
                _rng.NextDouble() < Math.Min(0.65, Math.Abs(surface.Vx) / 480.0))
            {
                double trailingX = surface.Vx > 0 ? surface.XMin : surface.XMax;
                SpawnRainSplash(
                    trailingX,
                    surface.Y + 1,
                    surface.Vx * 0.12 + (_rng.NextDouble() * 70 - 35),
                    10 + _rng.NextDouble() * 55,
                    1.4 + _rng.NextDouble() * 1.1
                );
            }
        }

        if (prefs.IsMelting || isRain)
        {
            double meltScale = prefs.IsMelting ? 1.0 : 0.45;
            if (Snowballs.Count > 0 || Snowmen.Count > 0)
                ShrinkEntitiesForMelt(dt * meltScale);
            if (prefs.IsMelting)
            {
                bool anyLeft = Surfaces.Values.Any(s => s.HasVisibleSnow) || Snowballs.Count > 0 || Snowmen.Count > 0;
                if (!anyLeft) prefs.IsMelting = false;
            }
        }

        PlowPlacementCursor = prefs.IsPlacingSnowplow ? cursorLocalPoint : null;

        UpdateSnowballs(dt);
        UpdateSnowmen(dt);
        UpdateSnowplows(dt);
        ResolveSnowballInteractions();
        UpdateBurstParticles(dt, prefs);
        UpdateSparkles(dt);
        UpdateFallingAccessories(dt);
    }

    private void SpawnSnowflakes(double dt, SnowPreferences prefs)
    {
        double widthFactor = Math.Max(Bounds.Width, 600.0) / 1000.0;
        int maxCount = (int)(prefs.Intensity.MaxFlakesPer1000Pt() * widthFactor);
        if (Snowflakes.Count >= maxCount) return;

        _spawnAccumulator += prefs.Intensity.FlakesPerSecondPer1000Pt() * widthFactor * dt;
        int toSpawn = Math.Min(14, (int)_spawnAccumulator);
        _spawnAccumulator -= toSpawn;

        for (int i = 0; i < toSpawn; i++)
        {
            if (Snowflakes.Count >= maxCount) break;
            Snowflakes.Add(Snowflake.Spawn(Bounds.Width, Bounds.Height + 2 + _rng.NextDouble() * 22, CurrentWind, _rng));
        }
    }

    private void UpdateSnowflakes(double dt, SnowPreferences prefs)
    {
        double windAccel = CurrentWind * 140.0;
        double accumScale = prefs.Intensity.AccumulationMultiplier();
        Point? cp = _lastCursorPoint;
        double cursorSpd = Hypot(_cursorVelocity.X, _cursorVelocity.Y);

        int idx = 0;
        while (idx < Snowflakes.Count)
        {
            var f = Snowflakes[idx];
            f.SwayPhase += f.SwaySpeed * dt;

            double targetVx = windAccel * (0.4 + f.Depth * 0.9) + Math.Sin(f.SwayPhase) * f.SwayAmp;
            f.Vx += (targetVx - f.Vx) * Math.Min(1.0, dt * 3.2);

            if (cp.HasValue && cursorSpd > 90)
            {
                double dx = f.X - cp.Value.X;
                double dy = f.Y - cp.Value.Y;
                double distSq = dx * dx + dy * dy;
                const double wakeR = 58.0;
                if (distSq < wakeR * wakeR && distSq > 1.0)
                {
                    double dist = Math.Sqrt(distSq);
                    double factor = (1.0 - dist / wakeR) * Math.Min(1.0, cursorSpd / 600.0) * dt * 16.0;
                    f.Vx += _cursorVelocity.X * factor * 0.45 + (dx / dist) * 90.0 * factor;
                    f.Vy += _cursorVelocity.Y * factor * 0.35;
                }
            }

            double terminalVy = -(26.0 + f.Depth * 58.0);
            f.Vy += (terminalVy - f.Vy) * Math.Min(1.0, dt * 2.5);

            double prevY = f.Y;
            f.X += f.Vx * dt;
            f.Y += f.Vy * dt;

            bool landed = false;
            if (f.Vy < 0 && !prefs.IsMelting)
            {
                for (int s = OrderedSurfaceIds.Count - 1; s >= 0; s--)
                {
                    if (!Surfaces.TryGetValue(OrderedSurfaceIds[s], out var surface)) continue;
                    if (surface.IsWindow && f.Depth < 0.32) continue;
                    if (surface.IsWindowBottom && f.Depth < 0.14) continue;
                    if (f.X < surface.XMin || f.X > surface.XMax) continue;
                    double topY = surface.SurfaceTopY(f.X);
                    if (prevY >= topY - 3 && f.Y <= topY)
                    {
                        if (surface.IsWindow && prefs.AccumulateOnWindowBottoms && _rng.NextDouble() > 0.78)
                            continue;
                        double maxDepth = surface.IsWindowBottom
                            ? Math.Min(22.0, prefs.MaxSnowDepth.MaxWindowDepth() * 0.68)
                            : (surface.IsWindow ? prefs.MaxSnowDepth.MaxWindowDepth() : prefs.MaxSnowDepth.MaxBottomDepth());
                        double amount = (0.34 + f.Radius * 0.14) * accumScale * (surface.IsWindowBottom ? 1.18 : 1.0);
                        if (surface.Deposit(f.X, amount, maxDepth))
                        {
                            landed = true;
                            break;
                        }
                    }
                }
            }

            if (landed || f.Y < -12 || f.X < -360 || f.X > Bounds.Width + 360)
            {
                int last = Snowflakes.Count - 1;
                Snowflakes[idx] = Snowflakes[last];
                Snowflakes.RemoveAt(last);
            }
            else
            {
                Snowflakes[idx] = f;
                idx++;
            }
        }
    }

    private void UpdateCursorState(Point? cursorLocalPoint, double dt, SnowPreferences prefs, bool altPressed)
    {
        if (!cursorLocalPoint.HasValue)
        {
            _lastCursorPoint = null;
            _cursorVelocity = default;
            HoveredTarget = null;
            _cursorSweepMass = Math.Max(0, _cursorSweepMass - dt * 18.0);
            return;
        }

        Point pt = cursorLocalPoint.Value;
        if (_lastCursorPoint.HasValue)
        {
            double safeDt = Math.Max(dt, 1.0 / 120.0);
            double instVx = (pt.X - _lastCursorPoint.Value.X) / safeDt;
            double instVy = (pt.Y - _lastCursorPoint.Value.Y) / safeDt;
            _cursorVelocity = new Vector(
                _cursorVelocity.X * 0.55 + instVx * 0.45,
                _cursorVelocity.Y * 0.55 + instVy * 0.45
            );
        }
        else
        {
            _cursorVelocity = default;
        }
        _lastCursorPoint = pt;

        if (!GrabbedTarget.HasValue)
        {
            HoveredTarget = FindInteractiveTarget(pt);
            if (!prefs.CursorPushSnowballs && HoveredTarget is { Kind: TargetKind.Snowball } hoveredBall)
            {
                var hb = Snowballs.FirstOrDefault(b => b.Id == hoveredBall.Id);
                if (hb != null && !hb.IsGrabbed)
                {
                    hb.Vx *= Math.Pow(0.06, dt);
                    if (Math.Abs(hb.Vx) < 8) hb.Vx = 0;
                }
            }
        }

        _cursorSweepMass = Math.Max(0, _cursorSweepMass - dt * 11.0);
        if (GrabbedTarget.HasValue) return;

        double speed = Hypot(_cursorVelocity.X, _cursorVelocity.Y);
        if (speed <= 36) return;

        bool pushedExistingSnowball = false;
        if (!IsAltScoopDragging)
        {
            if (prefs.CursorPushSnowballs)
            {
                foreach (var ball in Snowballs)
                {
                    if (ball.IsGrabbed) continue;
                    double dx = ball.X - pt.X;
                    double dy = ball.Y - pt.Y;
                    double dist = Hypot(dx, dy);
                    double touchR = ball.Radius + 20;
                    if (dist < touchR && dist > 0.1)
                    {
                        double str = Math.Min(1.0, (touchR - dist) / touchR);
                        ball.Vx = Math.Clamp(ball.Vx + _cursorVelocity.X * str * 0.42, -520, 520);
                        if (_cursorVelocity.Y > 55)
                            ball.Vy += Math.Min(160, _cursorVelocity.Y * str * 0.16);
                        pushedExistingSnowball = true;
                    }
                }
            }
            else if (HoveredTarget is { Kind: TargetKind.Snowball })
            {
                pushedExistingSnowball = true;
            }

            foreach (var man in Snowmen)
            {
                if (!man.IsGrabbed && man.Contains(pt, 4))
                    man.WobbleVel += Math.Clamp(_cursorVelocity.X * 0.006, -4.0, 4.0) * dt * 28.0;
            }
        }

        // Wipe glass water beads & splash wet ledges during Rain mode!
        if (prefs.WeatherMode == WeatherMode.Rain || GlassDroplets.Count > 0)
        {
            if (speed > 45 && GlassDroplets.Count > 0)
            {
                const double wipeRadius = 38.0;
                int wipedCount = 0;
                int dIdx = 0;
                while (dIdx < GlassDroplets.Count)
                {
                    var d = GlassDroplets[dIdx];
                    if (!Surfaces.TryGetValue(d.SurfaceId, out var surf))
                    {
                        int last = GlassDroplets.Count - 1;
                        GlassDroplets[dIdx] = GlassDroplets[last];
                        GlassDroplets.RemoveAt(last);
                        continue;
                    }
                    double wx = surf.Rect.X + d.LocalX;
                    double wy = surf.Rect.Y + d.LocalY;
                    double dx = wx - pt.X;
                    double dy = wy - pt.Y;
                    double reach = wipeRadius + d.Radius;
                    if (dx * dx + dy * dy <= reach * reach)
                    {
                        wipedCount++;
                        SpawnRainSplash(
                            wx, wy,
                            _cursorVelocity.X * (0.16 + _rng.NextDouble() * 0.22) + (_rng.NextDouble() * 64 - 32),
                            _cursorVelocity.Y * (0.12 + _rng.NextDouble() * 0.18) + (15 + _rng.NextDouble() * 60),
                            Math.Max(1.1, d.Radius * 0.48)
                        );
                        if (wipedCount <= 3) SpawnGlassGlint(wx, wy, d.Radius * 2.8);
                        int last = GlassDroplets.Count - 1;
                        GlassDroplets[dIdx] = GlassDroplets[last];
                        GlassDroplets.RemoveAt(last);
                    }
                    else
                    {
                        dIdx++;
                    }
                }
                if (wipedCount > 0 && _splashCooldown <= 0)
                {
                    Audio?.PlayWaterSplash((float)Math.Min(0.65, wipedCount * 0.16 + speed / 1400.0));
                    _splashCooldown = 0.18;
                }
            }

            if (prefs.WeatherMode == WeatherMode.Rain)
            {
                foreach (var surface in Surfaces.Values)
                {
                    if (surface.Wetness <= 0.14 || pt.X < surface.XMin || pt.X > surface.XMax) continue;
                    if (Math.Abs(pt.Y - surface.Y) <= 20 && speed > 80)
                    {
                        int count = Math.Clamp((int)(speed / 180.0), 1, 5);
                        for (int k = 0; k < count; k++)
                        {
                            SpawnRainSplash(
                                pt.X + (_rng.NextDouble() * 16 - 8),
                                surface.Y + 2,
                                _cursorVelocity.X * (0.18 + _rng.NextDouble() * 0.27) + (_rng.NextDouble() * 90 - 45),
                                65 + _rng.NextDouble() * 110 + Math.Min(120, speed * 0.18),
                                1.3 + _rng.NextDouble() * 1.4
                            );
                        }
                        SpawnRainRipple(pt.X, surface.Y + 1, 12 + _rng.NextDouble() * 14);
                        if (_splashCooldown <= 0)
                        {
                            Audio?.PlayWaterSplash((float)Math.Min(1.0, speed / 700.0));
                            _splashCooldown = 0.16;
                        }
                    }
                }
            }
        }

        if (pushedExistingSnowball)
        {
            _cursorSweepMass = Math.Max(0, _cursorSweepMass - dt * 24.0);
            return;
        }

        double totalSwept = 0;
        SnowSurface? touched = null;
        double pushRadius = (IsAltScoopDragging || altPressed || prefs.IsPlayMode) ? 26.0 : 20.0;

        foreach (var surface in Surfaces.Values)
        {
            double maxDepth = surface.IsWindowBottom
                ? Math.Min(22.0, prefs.MaxSnowDepth.MaxWindowDepth() * 0.68)
                : (surface.IsWindow ? prefs.MaxSnowDepth.MaxWindowDepth() : prefs.MaxSnowDepth.MaxBottomDepth());
            var (swept, spray) = surface.PushSnow(pt.X, pt.Y, _cursorVelocity.X, _cursorVelocity.Y, pushRadius, maxDepth, _rng);
            if (swept > 0)
            {
                totalSwept += swept;
                touched = surface;
                foreach (var s in spray)
                    SpawnBurst(s.X, s.Y, s.Vx, s.Vy, s.Size, 0.45 + _rng.NextDouble() * 0.50, canDeposit: true);
            }
        }

        if (totalSwept > 0.4 && touched != null)
        {
            if (_crunchCooldown <= 0 && totalSwept > 2.2)
            {
                Audio?.PlaySnowCrunch((float)Math.Min(1.0, totalSwept / 18.0));
                _crunchCooldown = 0.14;
            }

            double dir = _cursorVelocity.X >= 0 ? 1.0 : -1.0;
            if (Math.Abs(_cursorVelocity.X) > 48)
            {
                if (_cursorSweepDirection != 0 && _cursorSweepDirection != dir)
                    _cursorSweepMass *= 0.40;
                _cursorSweepDirection = dir;
                _cursorSweepMass += totalSwept * (IsAltScoopDragging ? 1.85 : 1.0);
            }

            double threshold = IsAltScoopDragging ? 9.0 : 14.0;
            double minInterval = IsAltScoopDragging ? 0.35 : 0.75;
            if (_cursorSweepMass >= threshold &&
                (_simTime - _lastSnowballSpawnTime) >= minInterval &&
                Snowballs.Count < MaxSnowballs)
            {
                bool hasNearby = Snowballs.Any(b => Hypot(b.X - pt.X, b.Y - pt.Y) < b.Radius + 32);
                if (!hasNearby)
                {
                    double spawnX = Math.Clamp(pt.X + dir * 12, touched.XMin + 6, Math.Max(touched.XMin + 6, touched.XMax - 6));
                    double seedAbsorbed = touched.AbsorbPath(pt.X, spawnX, 9.0);
                    double seedMass = Math.Min(80.0, seedAbsorbed + _cursorSweepMass * 0.45);
                    double initR = Math.Clamp(Math.Cbrt(Math.Max(0, seedMass) * 26.0), 7.5, 12.5);
                    double baseLedgeY = touched.Y;
                    double rollVx = Math.Clamp(_cursorVelocity.X * 0.62, -340, 340);
                    var ball = new Snowball(spawnX, baseLedgeY + initR * 0.92, initR, rollVx, 0, _rng)
                    {
                        SpawnScale = 0.36,
                        AttachedSurfaceId = touched.Id,
                        IsGrounded = true
                    };
                    ball.TriggerSquash(0.12);
                    Snowballs.Add(ball);

                    _cursorSweepMass = 0;
                    _lastSnowballSpawnTime = _simTime;
                    Audio?.PlayPop();
                }
            }
        }
    }

    public InteractiveTarget? FindInteractiveTarget(Point point)
    {
        for (int i = Snowplows.Count - 1; i >= 0; i--)
            if (Snowplows[i].Contains(point, 8))
                return new InteractiveTarget(TargetKind.Snowplow, Snowplows[i].Id);

        for (int i = Snowballs.Count - 1; i >= 0; i--)
            if (Snowballs[i].Contains(point, 15))
                return new InteractiveTarget(TargetKind.Snowball, Snowballs[i].Id);

        for (int i = Snowmen.Count - 1; i >= 0; i--)
            if (Snowmen[i].Contains(point, 10))
                return new InteractiveTarget(TargetKind.Snowman, Snowmen[i].Id);

        return null;
    }

    public bool IsPointNearSnow(Point point, double margin = 26)
    {
        foreach (var surface in Surfaces.Values)
        {
            if (point.X < surface.XMin - margin || point.X > surface.XMax + margin) continue;
            double cx = Math.Clamp(point.X, surface.XMin, surface.XMax);
            double h = surface.HeightAt(cx);
            if (h > 1.5 && point.Y >= surface.Y - 12 && point.Y <= surface.Y + h + margin)
                return true;
        }
        return false;
    }

    public bool HandleMouseDown(Point point, bool altPressed, bool playMode, SnowPreferences prefs)
    {
        if (prefs.IsPlacingSnowplow)
        {
            if (Snowplows.Count >= MaxSnowplows) Snowplows.RemoveAt(0);
            var plow = new Snowplow(point.X, point.Y, prefs.SnowplowPlacementFacingRight, _rng)
            {
                IsGrabbed = true
            };
            plow.TriggerSquash(0.12);
            Snowplows.Add(plow);
            prefs.IsPlacingSnowplow = false;
            PlowPlacementCursor = null;

            var t = new InteractiveTarget(TargetKind.Snowplow, plow.Id);
            GrabbedTarget = t;
            HoveredTarget = t;
            _dragOffset = default;
            _lastDragPoint = point;
            _dragVelocity = default;
            Audio?.PlayPop();
            return true;
        }

        var target = FindInteractiveTarget(point);
        if (target.HasValue)
        {
            GrabbedTarget = target;
            HoveredTarget = target;
            _lastDragPoint = point;
            _dragVelocity = default;

            if (target.Value.Kind == TargetKind.Snowball)
            {
                var ball = Snowballs.FirstOrDefault(b => b.Id == target.Value.Id);
                if (ball != null)
                {
                    ball.IsGrabbed = true;
                    ball.IsGrounded = false;
                    ball.AttachedSurfaceId = null;
                    ball.Vx = 0;
                    ball.Vy = 0;
                    _dragOffset = new Vector(ball.X - point.X, ball.Y - point.Y);
                    Audio?.PlaySnowCrunch(0.35f);
                }
            }
            else if (target.Value.Kind == TargetKind.Snowman)
            {
                var man = Snowmen.FirstOrDefault(m => m.Id == target.Value.Id);
                if (man != null)
                {
                    man.IsGrabbed = true;
                    man.IsGrounded = false;
                    man.AttachedSurfaceId = null;
                    man.Vx = 0;
                    man.Vy = 0;
                    _dragOffset = new Vector(man.X - point.X, man.Y - point.Y);
                    Audio?.PlaySnowCrunch(0.4f);
                }
            }
            else if (target.Value.Kind == TargetKind.Snowplow)
            {
                var plow = Snowplows.FirstOrDefault(p => p.Id == target.Value.Id);
                if (plow != null)
                {
                    plow.IsGrabbed = true;
                    plow.IsGrounded = false;
                    plow.AttachedSurfaceId = null;
                    plow.Vx = 0;
                    plow.Vy = 0;
                    _dragOffset = new Vector(plow.X - point.X, plow.Y - point.Y);
                    Audio?.PlayPop();
                }
            }
            return true;
        }

        if (altPressed || playMode)
        {
            if (Snowballs.Count < MaxSnowballs)
            {
                for (int s = OrderedSurfaceIds.Count - 1; s >= 0; s--)
                {
                    if (!Surfaces.TryGetValue(OrderedSurfaceIds[s], out var surface)) continue;
                    if (point.X < surface.XMin - 8 || point.X > surface.XMax + 8) continue;
                    double cx = Math.Clamp(point.X, surface.XMin + 4, Math.Max(surface.XMin + 4, surface.XMax - 4));
                    double h = surface.HeightAt(cx);
                    double ly = surface.Y;
                    if (h > 1.5 && point.Y >= ly - 14 && point.Y <= ly + h + 22)
                    {
                        double seedAbsorbed = surface.AbsorbPath(cx - 4, cx + 4, 10.0);
                        double initR = Math.Clamp(Math.Cbrt(Math.Max(0, seedAbsorbed) * 26.0), 7.5, 12.5);
                        var ball = new Snowball(cx, ly + initR * 0.92, initR, 0, 0, _rng)
                        {
                            SpawnScale = 0.42,
                            IsGrabbed = true,
                            IsGrounded = true,
                            AttachedSurfaceId = surface.Id
                        };
                        ball.TriggerSquash(0.14);
                        Snowballs.Add(ball);

                        var t = new InteractiveTarget(TargetKind.Snowball, ball.Id);
                        GrabbedTarget = t;
                        HoveredTarget = t;
                        _dragOffset = default;
                        _lastDragPoint = point;
                        _dragVelocity = default;
                        _lastSnowballSpawnTime = _simTime;
                        Audio?.PlaySnowCrunch(0.42f);
                        return true;
                    }
                }
            }
            IsAltScoopDragging = true;
            _lastDragPoint = point;
            _cursorSweepMass += 6.0;
            return true;
        }

        return false;
    }

    public void HandleMouseDragged(Point point, double dt)
    {
        if (_lastDragPoint.HasValue)
        {
            double safeDt = Math.Max(dt, 1.0 / 120.0);
            double vx = (point.X - _lastDragPoint.Value.X) / safeDt;
            double vy = (point.Y - _lastDragPoint.Value.Y) / safeDt;
            _dragVelocity = new Vector(_dragVelocity.X * 0.45 + vx * 0.55, _dragVelocity.Y * 0.45 + vy * 0.55);
        }
        _lastDragPoint = point;

        if (!GrabbedTarget.HasValue) return;

        if (GrabbedTarget.Value.Kind == TargetKind.Snowball)
        {
            var ball = Snowballs.FirstOrDefault(b => b.Id == GrabbedTarget.Value.Id);
            if (ball == null) return;
            double prevX = ball.X;
            double targetX = point.X + _dragOffset.X;
            double targetY = point.Y + _dragOffset.Y;
            double clampRX = Math.Min(ball.Radius, Bounds.Width * 0.48);
            double clampRY = Math.Min(ball.Radius, Bounds.Height * 0.48);
            ball.X = Math.Clamp(targetX, clampRX, Bounds.Width - clampRX);
            ball.Y = Math.Clamp(targetY, clampRY, Bounds.Height - clampRY);
            double dragStep = Math.Abs(ball.X - prevX);
            ball.Rotation -= (ball.X - prevX) / Math.Max(ball.Radius, 6.0);

            double contactR = Math.Min(56.0, Math.Max(6.5, ball.Radius * 0.68));
            bool rollingOnSurface = false;
            for (int s = OrderedSurfaceIds.Count - 1; s >= 0; s--)
            {
                if (!Surfaces.TryGetValue(OrderedSurfaceIds[s], out var surface)) continue;
                if (ball.X + contactR < surface.XMin || ball.X - contactR > surface.XMax) continue;
                double ly = surface.Y;
                double topY = surface.SurfaceTopY(ball.X);
                double ballBottom = ball.Y - ball.Radius;
                if (ballBottom >= ly - 16 && ballBottom <= Math.Max(ly + 16, topY + 14))
                {
                    if (targetY <= ly + ball.Radius + Math.Max(18.0, topY - ly))
                    {
                        ball.Y = Math.Clamp(ly + ball.Radius * 0.92, clampRY, Bounds.Height - clampRY);
                        ball.IsGrounded = true;
                        ball.AttachedSurfaceId = surface.Id;
                        rollingOnSurface = true;
                    }
                    if (dragStep > 0.25)
                    {
                        double absorbed = surface.AbsorbPath(prevX, ball.X, contactR);
                        if (absorbed > 0.05)
                        {
                            ball.Grow(absorbed);
                            if (rollingOnSurface)
                                ball.Y = Math.Clamp(ly + ball.Radius * 0.92, clampRY, Bounds.Height - clampRY);
                            if (_crunchCooldown <= 0)
                            {
                                Audio?.PlaySnowCrunch(0.45f);
                                _crunchCooldown = 0.13;
                            }
                        }
                    }
                    break;
                }
            }
            if (!rollingOnSurface)
            {
                ball.IsGrounded = false;
                ball.AttachedSurfaceId = null;
            }

            SnapPreview = FindSnapCandidate(ball);
        }
        else if (GrabbedTarget.Value.Kind == TargetKind.Snowman)
        {
            var man = Snowmen.FirstOrDefault(m => m.Id == GrabbedTarget.Value.Id);
            if (man == null) return;
            double manClampX = Math.Min(man.BottomRadius, Bounds.Width * 0.48);
            man.X = Math.Clamp(point.X + _dragOffset.X, manClampX, Bounds.Width - manClampX);
            man.Y = Math.Clamp(point.Y + _dragOffset.Y, 0, Math.Max(0, Bounds.Height - man.TotalHeight));
            man.WobbleAngle = Math.Clamp(-_dragVelocity.X * 0.0005, -0.35, 0.35);
        }
        else if (GrabbedTarget.Value.Kind == TargetKind.Snowplow)
        {
            var plow = Snowplows.FirstOrDefault(p => p.Id == GrabbedTarget.Value.Id);
            if (plow == null) return;
            plow.X = Math.Clamp(point.X + _dragOffset.X, 18, Bounds.Width - 18);
            plow.Y = Math.Clamp(point.Y + _dragOffset.Y, 0, Bounds.Height - 26);
            if (Math.Abs(_dragVelocity.X) > 120)
                plow.FacingRight = _dragVelocity.X >= 0;
        }
    }

    public void HandleMouseUp(Point point)
    {
        IsAltScoopDragging = false;
        _lastDragPoint = null;

        if (!GrabbedTarget.HasValue)
        {
            SnapPreview = null;
            return;
        }

        var target = GrabbedTarget.Value;
        GrabbedTarget = null;

        double releaseSpeed = Hypot(_dragVelocity.X, _dragVelocity.Y);
        double clampedVx = Math.Clamp(_dragVelocity.X * 0.82, -1250, 1250);
        double clampedVy = Math.Clamp(_dragVelocity.Y * 0.82, -1100, 1250);

        if (target.Kind == TargetKind.Snowball)
        {
            int idx = Snowballs.FindIndex(b => b.Id == target.Id);
            if (idx >= 0)
            {
                var ball = Snowballs[idx];
                ball.IsGrabbed = false;

                if (releaseSpeed < 340 && AttemptSnapMerge(idx))
                {
                    SnapPreview = null;
                    return;
                }

                ball.Vx = clampedVx;
                ball.Vy = clampedVy;
                if (releaseSpeed > 260)
                    Audio?.PlaySnowWhoosh((float)Math.Min(1.0, releaseSpeed / 900.0));
            }
        }
        else if (target.Kind == TargetKind.Snowman)
        {
            var man = Snowmen.FirstOrDefault(m => m.Id == target.Id);
            if (man != null)
            {
                man.IsGrabbed = false;
                man.Vx = clampedVx * 0.55;
                man.Vy = clampedVy * 0.55;
            }
        }
        else if (target.Kind == TargetKind.Snowplow)
        {
            var plow = Snowplows.FirstOrDefault(p => p.Id == target.Id);
            if (plow != null)
            {
                plow.IsGrabbed = false;
                plow.Vx = Math.Clamp(clampedVx * 0.45, -240, 240);
                plow.Vy = Math.Clamp(clampedVy * 0.45, -180, 220);
                if (Math.Abs(clampedVx) > 80)
                    plow.FacingRight = clampedVx >= 0;
            }
        }

        SnapPreview = null;
    }

    public bool HandleRightMouseDown(Point point, SnowPreferences prefs)
    {
        if (prefs.IsPlacingSnowplow)
        {
            prefs.SnowplowPlacementFacingRight = !prefs.SnowplowPlacementFacingRight;
            Audio?.PlayPop();
            return true;
        }

        for (int i = Snowplows.Count - 1; i >= 0; i--)
        {
            if (Snowplows[i].Contains(point, 8))
            {
                Snowplows[i].FlipDirection();
                Audio?.PlayPop();
                return true;
            }
        }

        for (int i = Snowmen.Count - 1; i >= 0; i--)
        {
            if (Snowmen[i].Contains(point, 6))
            {
                Snowmen[i].CycleAppearance(_rng);
                Audio?.PlayPop();
                SpawnCelebrationSparkles(new Point(Snowmen[i].X, Snowmen[i].Y + Snowmen[i].TotalHeight * 0.8), 8);
                return true;
            }
        }

        for (int i = Snowballs.Count - 1; i >= 0; i--)
        {
            if (Snowballs[i].Contains(point, 6))
            {
                var ball = Snowballs[i];
                Snowballs.RemoveAt(i);
                ShatterSnowball(ball, 90);
                Audio?.PlaySnowPoof(0.45f);
                return true;
            }
        }

        return false;
    }

    private void UpdateSnowballs(double dt)
    {
        foreach (var ball in Snowballs)
        {
            ball.UpdateSquash(dt);
            ball.MergeCooldown = Math.Max(0, ball.MergeCooldown - dt);
            if (ball.IsGrabbed) continue;

            if (!ball.IsGrounded)
            {
                ball.Vy += Gravity * dt;
                ball.Vx += CurrentWind * 28.0 * dt;
            }
            else
            {
                ball.Vy += Gravity * dt * 0.35;
            }

            double prevX = ball.X;
            double prevBottom = ball.Y - ball.Radius;
            ball.X += ball.Vx * dt;
            ball.Y += ball.Vy * dt;

            if (ball.Radius < Bounds.Width * 0.48)
            {
                if (ball.X - ball.Radius < 0)
                {
                    ball.X = ball.Radius;
                    ball.Vx = Math.Abs(ball.Vx) * 0.52;
                    ball.TriggerSquash(0.08);
                }
                else if (ball.X + ball.Radius > Bounds.Width)
                {
                    ball.X = Bounds.Width - ball.Radius;
                    ball.Vx = -Math.Abs(ball.Vx) * 0.52;
                    ball.TriggerSquash(0.08);
                }
            }
            else
            {
                if (ball.X < 0) { ball.X = 0; ball.Vx = Math.Abs(ball.Vx) * 0.52; }
                else if (ball.X > Bounds.Width) { ball.X = Bounds.Width; ball.Vx = -Math.Abs(ball.Vx) * 0.52; }
            }
            if (ball.Radius < Bounds.Height * 0.48 && ball.Y + ball.Radius > Bounds.Height)
            {
                ball.Y = Bounds.Height - ball.Radius;
                ball.Vy = -Math.Abs(ball.Vy) * 0.4;
            }

            SnowSurface? landed = null;
            double bestY = double.NegativeInfinity;

            foreach (var id in OrderedSurfaceIds)
            {
                if (!Surfaces.TryGetValue(id, out var surface)) continue;
                if (ball.X < surface.XMin - 2 || ball.X > surface.XMax + 2) continue;
                int bin = surface.BinIndex(ball.X);
                if (bin >= 0 && !surface.VisibleMask[bin]) continue;

                double ledgeY = surface.Y;
                double newBottom = ball.Y - ball.Radius;
                bool wasOnThis = ball.AttachedSurfaceId == id;

                if ((ball.Vy <= 0 && prevBottom >= ledgeY - 14 && newBottom <= ledgeY + 4) ||
                    (wasOnThis && newBottom <= ledgeY + 10 && ball.Vy <= 25))
                {
                    if (ledgeY > bestY)
                    {
                        bestY = ledgeY;
                        landed = surface;
                    }
                }
            }

            if (landed != null)
            {
                double impact = Math.Abs(ball.Vy);
                bool wasAir = !ball.IsGrounded;

                ball.Y = bestY + ball.Radius * 0.92;
                ball.AttachedSurfaceId = landed.Id;
                ball.IsGrounded = true;

                if (wasAir && impact > 180)
                {
                    ball.Vy = impact * 0.22;
                    ball.Vx *= 0.82;
                    ball.TriggerSquash(Math.Min(0.22, impact / 1400.0));
                    Audio?.PlaySnowPoof((float)Math.Min(0.7, impact / 850.0));
                    for (int k = 0; k < 7; k++)
                    {
                        SpawnBurst(
                            ball.X + (_rng.NextDouble() * 2 - 1) * ball.Radius,
                            bestY + 2,
                            ball.Vx * 0.2 + (_rng.NextDouble() * 150 - 75),
                            30 + _rng.NextDouble() * 85,
                            2.0 + _rng.NextDouble() * 2.5,
                            0.4 + _rng.NextDouble() * 0.45,
                            canDeposit: true
                        );
                    }
                    if (ball.Vy < 45) ball.Vy = 0;
                }
                else
                {
                    ball.Vy = 0;
                }

                ball.Vx *= Math.Pow(0.22, dt);
                if (Math.Abs(ball.Vx) < 4) ball.Vx = 0;

                double rollDist = Math.Abs(ball.Vx * dt);
                ball.Rotation -= (ball.Vx * dt) / Math.Max(ball.Radius, 6.0);

                if (rollDist > 0.25 && Math.Abs(ball.Vx) > 14)
                {
                    double contactR = Math.Min(56.0, Math.Max(6.5, ball.Radius * 0.68));
                    double absorbed = landed.AbsorbPath(prevX, ball.X, contactR);
                    if (absorbed > 0.05)
                    {
                        ball.Grow(absorbed);
                        if (_crunchCooldown <= 0 && Math.Abs(ball.Vx) > 55)
                        {
                            Audio?.PlaySnowCrunch((float)Math.Min(0.75, Math.Abs(ball.Vx) / 360.0));
                            _crunchCooldown = 0.16;
                        }
                    }
                }
            }
            else
            {
                ball.IsGrounded = false;
                ball.AttachedSurfaceId = null;
                ball.Rotation -= (ball.Vx * dt) / Math.Max(ball.Radius * 1.4, 8.0);

                if (ball.Y - ball.Radius < 0)
                {
                    ball.Y = ball.Radius;
                    ball.Vy = Math.Abs(ball.Vy) * 0.25;
                    ball.Vx *= 0.78;
                    ball.IsGrounded = true;
                    ball.AttachedSurfaceId = SurfaceID.ScreenBottom;
                }
            }
        }
    }

    private void UpdateSnowmen(double dt)
    {
        foreach (var man in Snowmen)
        {
            man.UpdateAnimation(dt, CurrentWind);
            if (man.IsGrabbed) continue;

            man.Vy += Gravity * dt * (man.IsGrounded ? 0.25 : 1.0);
            double prevY = man.Y;
            double manClampX = Math.Min(man.BottomRadius, Bounds.Width * 0.48);
            man.X = Math.Clamp(man.X + man.Vx * dt, manClampX, Bounds.Width - manClampX);
            man.Y += man.Vy * dt;

            SnowSurface? landed = null;
            double bestY = double.NegativeInfinity;

            foreach (var id in OrderedSurfaceIds)
            {
                if (!Surfaces.TryGetValue(id, out var surface)) continue;
                if (man.X < surface.XMin - 4 || man.X > surface.XMax + 4) continue;
                double topY = surface.SurfaceTopY(man.X);
                bool wasOnThis = man.AttachedSurfaceId == id;

                if ((man.Vy <= 0 && prevY >= topY - 12 && man.Y <= topY + 3) ||
                    (wasOnThis && man.Y <= topY + 8 && man.Vy <= 20))
                {
                    if (topY > bestY)
                    {
                        bestY = topY;
                        landed = surface;
                    }
                }
            }

            if (landed != null)
            {
                double impact = Math.Abs(man.Vy);
                bool wasAir = !man.IsGrounded;
                man.Y = bestY - 1.5;
                man.Vy = 0;
                man.Vx *= Math.Pow(0.04, dt);
                if (Math.Abs(man.Vx) < 3) man.Vx = 0;
                man.AttachedSurfaceId = landed.Id;
                man.IsGrounded = true;

                if (wasAir && impact > 160)
                {
                    man.WobbleVel += _rng.NextDouble() * 6.4 - 3.2;
                    Audio?.PlaySnowPoof(0.35f);
                }
            }
            else
            {
                man.IsGrounded = false;
                man.AttachedSurfaceId = null;
                if (man.Y < 0)
                {
                    man.Y = 0;
                    man.Vy = 0;
                    man.Vx *= 0.6;
                    man.IsGrounded = true;
                    man.AttachedSurfaceId = SurfaceID.ScreenBottom;
                }
            }
        }
    }

    private void UpdateSnowplows(double dt)
    {
        if (Snowplows.Count == 0) return;
        var toRemove = new HashSet<Guid>();

        foreach (var plow in Snowplows)
        {
            plow.UpdateAnimation(dt);
            if (plow.IsGrabbed) continue;

            double dir = plow.FacingRight ? 1.0 : -1.0;
            plow.Vy += Gravity * dt * (plow.IsGrounded ? 0.35 : 1.0);

            double prevY = plow.Y;
            plow.X += plow.Vx * dt;
            plow.Y += plow.Vy * dt;

            // Fade smoothly as it enters the screen wall and disappear once past it!
            const double marginWall = 56.0;
            double edgeDist = dir > 0 ? (Bounds.Width - plow.X) : plow.X;
            if (edgeDist < 28.0)
                plow.FadeAlpha = Math.Clamp((edgeDist + marginWall) / (28.0 + marginWall), 0.0, 1.0);
            else
                plow.FadeAlpha = 1.0;

            if (plow.X < -marginWall || plow.X > Bounds.Width + marginWall)
            {
                toRemove.Add(plow.Id);
                continue;
            }

            // Land on highest valid surface underneath
            SnowSurface? landed = null;
            double bestSurfaceY = double.NegativeInfinity;
            foreach (var id in OrderedSurfaceIds)
            {
                if (!Surfaces.TryGetValue(id, out var surf)) continue;
                if (plow.X < surf.XMin - 4 || plow.X > surf.XMax + 4) continue;
                int bin = surf.BinIndex(plow.X);
                if (bin >= 0 && !surf.VisibleMask[bin]) continue;

                double sy = surf.Y;
                bool wasOnThis = plow.AttachedSurfaceId == id;
                if ((plow.Vy <= 0 && prevY >= sy - 14 && plow.Y <= sy + 18) ||
                    (wasOnThis && plow.Y <= sy + 20 && plow.Vy <= 25))
                {
                    if (sy > bestSurfaceY)
                    {
                        bestSurfaceY = sy;
                        landed = surf;
                    }
                }
            }

            double bladeX = plow.BladeWorldX;

            if (landed != null)
            {
                bool wasAir = !plow.IsGrounded;
                double impact = Math.Abs(plow.Vy);
                double underH = Math.Min(4.5, landed.HeightAt(Math.Clamp(plow.X, landed.XMin, landed.XMax)) * 0.25);

                plow.Y = bestSurfaceY + underH;
                plow.Vy = 0;
                plow.IsGrounded = true;
                plow.AttachedSurfaceId = landed.Id;

                if (wasAir && impact > 140)
                {
                    plow.TriggerSquash(Math.Min(0.22, impact / 1200.0));
                    Audio?.PlaySnowPoof((float)Math.Min(0.6, impact / 900.0));
                    double scoopedOnLand = landed.Scoop(plow.X, plow.Width * 0.55, 0.65);
                    if (scoopedOnLand > 0.5)
                    {
                        for (int k = 0; k < 8; k++)
                        {
                            SpawnBurst(
                                plow.X + (_rng.NextDouble() * 44 - 22),
                                bestSurfaceY + 4,
                                _rng.NextDouble() * 190 - 95,
                                45 + _rng.NextDouble() * 90,
                                2.2 + _rng.NextDouble() * 2.6,
                                0.5 + _rng.NextDouble() * 0.5,
                                canDeposit: false
                            );
                        }
                    }
                }

                // Drive relentlessly forward — never reverses at ledges!
                double clampedBladeX = Math.Clamp(bladeX, landed.XMin, landed.XMax);
                double snowAhead = landed.HeightAt(clampedBladeX);
                double targetSpeed = dir * (plow.CruiseSpeed / (1.0 + snowAhead * 0.020));
                plow.Vx += (targetSpeed - plow.Vx) * Math.Min(1.0, dt * 9.0);
                plow.WheelAngle -= (plow.Vx * dt) / 5.5;

                double scooped = landed.Scoop(bladeX, 19.0, 0.88)
                    + landed.Scoop(plow.X + dir * 10, 14.0, 0.72);

                if (scooped > 0.2)
                {
                    plow.BladeLoad = Math.Min(1.0, plow.BladeLoad + dt * 6.5);
                    if (_crunchCooldown <= 0)
                    {
                        Audio?.PlaySnowCrunch((float)Math.Min(0.85, scooped / 14.0 + 0.25));
                        _crunchCooldown = 0.13;
                    }
                    int sprayCount = Math.Clamp((int)(scooped * 0.58), 1, 6);
                    for (int k = 0; k < sprayCount; k++)
                    {
                        double pvx = dir * (55 + _rng.NextDouble() * 95) + (_rng.NextDouble() * 50 - 25);
                        double pvy = 85 + _rng.NextDouble() * 120 + snowAhead * 2.2;
                        SpawnBurst(
                            bladeX - dir * (_rng.NextDouble() * 6),
                            bestSurfaceY + 3 + _rng.NextDouble() * Math.Max(5, snowAhead),
                            pvx, pvy,
                            2.2 + _rng.NextDouble() * 2.8,
                            0.45 + _rng.NextDouble() * 0.5,
                            canDeposit: false
                        );
                    }
                }
                else
                {
                    plow.BladeLoad = Math.Max(0, plow.BladeLoad - dt * 4.5);
                }
            }
            else
            {
                plow.IsGrounded = false;
                plow.AttachedSurfaceId = null;
                plow.BladeLoad = Math.Max(0, plow.BladeLoad - dt * 5.0);
                double minAirSpeed = dir * (plow.CruiseSpeed * 0.85);
                if ((dir > 0 && plow.Vx < minAirSpeed) || (dir < 0 && plow.Vx > minAirSpeed))
                    plow.Vx += (minAirSpeed - plow.Vx) * Math.Min(1.0, dt * 4.0);
                plow.WheelAngle -= (plow.Vx * dt) / 5.5;

                if (plow.Y < 0)
                {
                    plow.Y = 0;
                    plow.Vy = 0;
                    plow.IsGrounded = true;
                    plow.AttachedSurfaceId = SurfaceID.ScreenBottom;
                }
            }

            // Bulldoze straight through snowballs!
            var smashedBalls = new HashSet<Guid>();
            foreach (var ball in Snowballs)
            {
                if (ball.IsGrabbed) continue;
                double dx = ball.X - bladeX;
                double dy = Math.Abs((ball.Y - ball.Radius) - plow.Y);
                if (dy < 28 && Math.Abs(dx) < ball.Radius + 16 && (dx * dir > -14))
                {
                    if (ball.Radius < 22)
                    {
                        smashedBalls.Add(ball.Id);
                        ShatterSnowball(ball, 180);
                        Audio?.PlaySnowPoof(0.55f);
                    }
                    else
                    {
                        ball.Vx = dir * Math.Max(260, Math.Abs(plow.Vx) * 2.8);
                        ball.Vy = Math.Max(ball.Vy, 130);
                        ball.TriggerSquash(0.18);
                    }
                }
            }
            if (smashedBalls.Count > 0) Snowballs.RemoveAll(b => smashedBalls.Contains(b.Id));

            // Bulldoze straight through snowmen!
            for (int mIdx = Snowmen.Count - 1; mIdx >= 0; mIdx--)
            {
                var man = Snowmen[mIdx];
                if (man.IsGrabbed) continue;
                double dx = man.X - plow.X;
                double dy = Math.Abs(man.Y - plow.Y);
                if (dy < 32 && Math.Abs(dx) < (plow.Width * 0.5 + man.BottomRadius + 14) && (dx * dir > -10))
                {
                    Snowmen.RemoveAt(mIdx);
                    ShatterSnowman(man, dir * 240, 170);
                    plow.TriggerSquash(0.08);
                }
            }
        }

        if (toRemove.Count > 0) Snowplows.RemoveAll(p => toRemove.Contains(p.Id));
    }

    private SnapPreview? FindSnapCandidate(Snowball dragged)
    {
        SnapPreview? best = null;
        double bestDist = double.PositiveInfinity;

        foreach (var man in Snowmen)
        {
            if (man.IsGrabbed) continue;
            var snapPt = new Point(man.X, man.Y + man.HeadTier.CenterOffsetY + (man.HeadTier.Radius + dragged.Radius) * 0.76);
            double dist = Hypot(dragged.X - snapPt.X, dragged.Y - snapPt.Y);
            if (dist <= man.HeadTier.Radius + dragged.Radius + 30 && dist < bestDist)
            {
                bestDist = dist;
                best = new SnapPreview(snapPt, dragged.Radius, IsUpgradeToThreeTier: true);
            }
        }
        if (best.HasValue) return best;

        foreach (var other in Snowballs)
        {
            if (other.Id == dragged.Id || other.IsGrabbed) continue;
            double expectedY = other.Y + (other.Radius + dragged.Radius) * 0.76;
            double dist = Hypot(dragged.X - other.X, dragged.Y - expectedY);
            if (dist <= other.Radius + dragged.Radius + 28 && dist < bestDist)
            {
                bestDist = dist;
                best = new SnapPreview(new Point(other.X, expectedY), dragged.Radius, IsUpgradeToThreeTier: false);
            }
        }
        return best;
    }

    private bool AttemptSnapMerge(int ballIndex)
    {
        if (ballIndex < 0 || ballIndex >= Snowballs.Count) return false;
        var ball = Snowballs[ballIndex];

        Snowman? bestMan = null;
        double bestManDist = double.PositiveInfinity;
        foreach (var man in Snowmen)
        {
            if (man.IsGrabbed) continue;
            var snapPt = new Point(man.X, man.Y + man.HeadTier.CenterOffsetY + (man.HeadTier.Radius + ball.Radius) * 0.76);
            double dist = Hypot(ball.X - snapPt.X, ball.Y - snapPt.Y);
            if (dist <= man.HeadTier.Radius + ball.Radius + 30 && dist < bestManDist)
            {
                bestManDist = dist;
                bestMan = man;
            }
        }
        if (bestMan != null)
        {
            Snowballs.RemoveAt(ballIndex);
            bestMan.AddTier(ball.Radius, _rng);
            Audio?.PlaySnowmanChime();
            SpawnCelebrationSparkles(new Point(bestMan.X, bestMan.Y + bestMan.TotalHeight * 0.82), 16);
            return true;
        }

        int candidateIdx = -1;
        double bestDist = double.PositiveInfinity;
        for (int i = 0; i < Snowballs.Count; i++)
        {
            if (i == ballIndex || Snowballs[i].IsGrabbed) continue;
            var other = Snowballs[i];
            double expectedY = other.Y + (other.Radius + ball.Radius) * 0.76;
            double dist = Hypot(ball.X - other.X, ball.Y - expectedY);
            if (dist <= other.Radius + ball.Radius + 28 && dist < bestDist)
            {
                bestDist = dist;
                candidateIdx = i;
            }
        }

        if (candidateIdx >= 0)
        {
            var other = Snowballs[candidateIdx];
            var baseBall = other.Y <= ball.Y ? other : ball;
            var topBall = other.Y <= ball.Y ? ball : other;
            double[] radii = { baseBall.Radius, topBall.Radius };

            var man = new Snowman(
                baseBall.X,
                baseBall.Y - baseBall.Radius * 0.9,
                radii,
                baseBall.AttachedSurfaceId,
                _rng
            ) { IsGrounded = baseBall.IsGrounded };

            int hi = Math.Max(ballIndex, candidateIdx);
            int lo = Math.Min(ballIndex, candidateIdx);
            Snowballs.RemoveAt(hi);
            Snowballs.RemoveAt(lo);

            Snowmen.Add(man);
            Audio?.PlaySnowmanChime();
            SpawnCelebrationSparkles(new Point(man.X, man.Y + man.TotalHeight * 0.65), 14);
            return true;
        }

        return false;
    }

    private void ResolveSnowballInteractions()
    {
        var ballsToRemove = new HashSet<Guid>();
        var newSnowmen = new List<Snowman>();

        for (int i = 0; i < Snowballs.Count; i++)
        {
            var a = Snowballs[i];
            if (a.IsGrabbed || ballsToRemove.Contains(a.Id)) continue;
            for (int j = i + 1; j < Snowballs.Count; j++)
            {
                var b = Snowballs[j];
                if (b.IsGrabbed || ballsToRemove.Contains(b.Id)) continue;

                double dx = b.X - a.X;
                double dy = b.Y - a.Y;
                double dist = Hypot(dx, dy);
                double minDist = a.Radius + b.Radius;
                if (dist >= minDist || dist <= 0.001) continue;

                double relVx = b.Vx - a.Vx;
                double relVy = b.Vy - a.Vy;
                double relSpeed = Hypot(relVx, relVy);

                if (relSpeed > 265)
                {
                    ballsToRemove.Add(a.Id);
                    ballsToRemove.Add(b.Id);
                    ShatterSnowball(a, relSpeed * 0.35);
                    ShatterSnowball(b, relSpeed * 0.35);
                    Audio?.PlaySnowPoof((float)Math.Min(1.0, relSpeed / 650.0));
                    break;
                }

                bool verticalStack = Math.Abs(dy) > Math.Abs(dx) * 0.85;
                if (verticalStack && relSpeed < 220 && a.MergeCooldown <= 0 && b.MergeCooldown <= 0)
                {
                    var lower = a.Y < b.Y ? a : b;
                    var upper = a.Y < b.Y ? b : a;
                    if (lower.IsGrounded)
                    {
                        ballsToRemove.Add(a.Id);
                        ballsToRemove.Add(b.Id);
                        var man = new Snowman(
                            lower.X,
                            lower.Y - lower.Radius * 0.9,
                            new[] { lower.Radius, upper.Radius },
                            lower.AttachedSurfaceId,
                            _rng
                        ) { IsGrounded = true };
                        newSnowmen.Add(man);
                        Audio?.PlaySnowmanChime();
                        SpawnCelebrationSparkles(new Point(man.X, man.Y + man.TotalHeight * 0.65), 14);
                        break;
                    }
                }

                double nx = dx / dist;
                double ny = dy / dist;
                double overlap = (minDist - dist) * 0.52;
                a.X -= nx * overlap;
                a.Y -= ny * overlap;
                b.X += nx * overlap;
                b.Y += ny * overlap;

                double closing = relVx * nx + relVy * ny;
                if (closing < 0)
                {
                    double impulse = -closing * 0.62;
                    a.Vx -= nx * impulse;
                    a.Vy -= ny * impulse;
                    b.Vx += nx * impulse;
                    b.Vy += ny * impulse;
                }
            }
        }

        var menToRemove = new HashSet<Guid>();
        foreach (var ball in Snowballs)
        {
            if (ball.IsGrabbed || ballsToRemove.Contains(ball.Id)) continue;
            foreach (var man in Snowmen)
            {
                if (man.IsGrabbed || menToRemove.Contains(man.Id)) continue;
                double speed = Hypot(ball.Vx, ball.Vy);

                if (speed < 230 && ball.MergeCooldown <= 0)
                {
                    var topPt = new Point(man.X, man.Y + man.HeadTier.CenterOffsetY + (man.HeadTier.Radius + ball.Radius) * 0.76);
                    if (Hypot(ball.X - topPt.X, ball.Y - topPt.Y) < man.HeadTier.Radius + ball.Radius + 14 &&
                        ball.Y > man.Y + man.HeadTier.CenterOffsetY)
                    {
                        ballsToRemove.Add(ball.Id);
                        man.AddTier(ball.Radius, _rng);
                        Audio?.PlaySnowmanChime();
                        SpawnCelebrationSparkles(new Point(man.X, man.Y + man.TotalHeight * 0.82), 16);
                        break;
                    }
                }

                if (man.Contains(new Point(ball.X, ball.Y), ball.Radius * 0.7))
                {
                    if (speed > 215)
                    {
                        ballsToRemove.Add(ball.Id);
                        ShatterSnowball(ball, speed * 0.35);

                        double damage = (speed - 170) / 300.0;
                        man.Stability -= damage;
                        man.WobbleVel += (ball.Vx >= 0 ? 1 : -1) * Math.Min(9.0, speed * 0.015);

                        if (man.Stability <= 0.15 || speed > 360)
                        {
                            menToRemove.Add(man.Id);
                            ShatterSnowman(man, ball.Vx * 0.45, Math.Max(90, ball.Vy * 0.3 + 120));
                        }
                        else
                        {
                            Audio?.PlaySnowPoof(0.55f);
                        }
                        break;
                    }
                    else if (speed > 25)
                    {
                        double pushDir = ball.X >= man.X ? 1.0 : -1.0;
                        ball.Vx = pushDir * Math.Max(40, Math.Abs(ball.Vx) * 0.5);
                        man.WobbleVel -= pushDir * 1.6;
                    }
                }
            }
        }

        if (ballsToRemove.Count > 0) Snowballs.RemoveAll(b => ballsToRemove.Contains(b.Id));
        if (menToRemove.Count > 0) Snowmen.RemoveAll(m => menToRemove.Contains(m.Id));
        if (newSnowmen.Count > 0) Snowmen.AddRange(newSnowmen);
    }

    private void ShatterSnowball(Snowball ball, double extraSpeed)
    {
        int count = (int)Math.Clamp(ball.Radius * 0.85, 10, 28);
        for (int i = 0; i < count; i++)
        {
            double angle = _rng.NextDouble() * Math.PI * 2.0;
            double spd = 40 + _rng.NextDouble() * (120 + extraSpeed);
            double offset = _rng.NextDouble() * ball.Radius * 0.6;
            SpawnBurst(
                ball.X + Math.Cos(angle) * offset,
                ball.Y + Math.Sin(angle) * offset,
                ball.Vx * 0.25 + Math.Cos(angle) * spd,
                ball.Vy * 0.25 + Math.Sin(angle) * spd + (25 + _rng.NextDouble() * 70),
                2.2 + _rng.NextDouble() * 3.6,
                0.55 + _rng.NextDouble() * 0.8,
                canDeposit: true
            );
        }
    }

    private void ShatterSnowman(Snowman man, double impactVx, double impactVy)
    {
        Audio?.PlaySnowPoof(0.88f);

        foreach (var tier in man.Tiers)
        {
            double cx = man.X + Math.Sin(man.WobbleAngle) * tier.CenterOffsetY;
            double cy = man.Y + Math.Cos(man.WobbleAngle) * tier.CenterOffsetY;
            int count = (int)Math.Max(10, tier.Radius * 0.9);
            for (int i = 0; i < count; i++)
            {
                double angle = _rng.NextDouble() * Math.PI * 2.0;
                double spd = 55 + _rng.NextDouble() * 175;
                double off = _rng.NextDouble() * tier.Radius;
                SpawnBurst(
                    cx + Math.Cos(angle) * off,
                    cy + Math.Sin(angle) * off,
                    impactVx + Math.Cos(angle) * spd,
                    impactVy + Math.Sin(angle) * spd,
                    2.5 + _rng.NextDouble() * 3.7,
                    0.7 + _rng.NextDouble() * 0.8,
                    canDeposit: true
                );
            }
        }

        var head = man.HeadTier;
        double hx = man.X + Math.Sin(man.WobbleAngle) * head.CenterOffsetY;
        double hy = man.Y + Math.Cos(man.WobbleAngle) * head.CenterOffsetY;

        if (man.HatStyle != HatStyle.None)
        {
            FallingAccessories.Add(new FallingAccessory
            {
                Kind = AccessoryKind.Hat,
                HatStyle = man.HatStyle,
                X = hx,
                Y = hy + head.Radius * 0.85,
                Vx = impactVx * 0.75 + (_rng.NextDouble() * 180 - 90),
                Vy = Math.Max(180, impactVy + 120 + _rng.NextDouble() * 100),
                Angle = man.WobbleAngle,
                AngularVel = _rng.NextDouble() * 17 - 8.5,
                Scale = head.Radius / 16.0,
                Life = 1.5,
                MaxLife = 1.5
            });
        }

        FallingAccessories.Add(new FallingAccessory
        {
            Kind = AccessoryKind.Carrot,
            X = hx + (man.FacingRight ? head.Radius * 0.45 : -head.Radius * 0.45),
            Y = hy,
            Vx = impactVx * 0.8 + (_rng.NextDouble() * 220 - 110),
            Vy = Math.Max(140, impactVy + 80 + _rng.NextDouble() * 100),
            Angle = 0,
            AngularVel = _rng.NextDouble() * 22 - 11,
            Scale = head.Radius / 16.0,
            Life = 1.25,
            MaxLife = 1.25
        });
    }

    private void SpawnBurst(double x, double y, double vx, double vy, double radius, double life, bool canDeposit)
    {
        if (_currentMaxBurstParticles < int.MaxValue && BurstParticles.Count >= _currentMaxBurstParticles)
            BurstParticles.RemoveAt(0);
        BurstParticles.Add(new BurstParticle
        {
            X = x,
            Y = y,
            Vx = vx,
            Vy = vy,
            Radius = radius,
            Life = life,
            MaxLife = life,
            CanDeposit = canDeposit
        });
    }

    private void SpawnCelebrationSparkles(Point point, int count)
    {
        for (int i = 0; i < count; i++)
        {
            double angle = (i / (double)Math.Max(1, count)) * Math.PI * 2.0 + (_rng.NextDouble() * 0.5 - 0.25);
            double spd = 45 + _rng.NextDouble() * 90;
            Sparkles.Add(new SparkleParticle
            {
                X = point.X,
                Y = point.Y,
                Vx = Math.Cos(angle) * spd,
                Vy = Math.Sin(angle) * spd + 35,
                Size = 4.5 + _rng.NextDouble() * 5.0,
                Life = 0.55 + _rng.NextDouble() * 0.40,
                MaxLife = 0.95,
                Rotation = _rng.NextDouble() * Math.PI,
                HueWarm = i % 3 == 0
            });
        }
    }

    private void UpdateBurstParticles(double dt, SnowPreferences prefs)
    {
        int idx = 0;
        while (idx < BurstParticles.Count)
        {
            var p = BurstParticles[idx];
            p.Life -= dt;
            p.Vy += Gravity * 0.58 * dt;
            p.Vx += CurrentWind * 40.0 * dt;
            p.Vx *= Math.Pow(0.35, dt);

            double prevY = p.Y;
            p.X += p.Vx * dt;
            p.Y += p.Vy * dt;

            bool settled = false;
            if (p.CanDeposit && p.Vy < 0 && !prefs.IsMelting)
            {
                for (int s = OrderedSurfaceIds.Count - 1; s >= 0; s--)
                {
                    if (!Surfaces.TryGetValue(OrderedSurfaceIds[s], out var surface)) continue;
                    if (p.X < surface.XMin || p.X > surface.XMax) continue;
                    double topY = surface.SurfaceTopY(p.X);
                    if (prevY >= topY - 4 && p.Y <= topY)
                    {
                        double maxDepth = surface.IsWindowBottom
                            ? Math.Min(22.0, prefs.MaxSnowDepth.MaxWindowDepth() * 0.68)
                            : (surface.IsWindow ? prefs.MaxSnowDepth.MaxWindowDepth() : prefs.MaxSnowDepth.MaxBottomDepth());
                        surface.Deposit(p.X, p.Radius * 0.42, maxDepth);
                        settled = true;
                        break;
                    }
                }
            }

            if (settled || p.Life <= 0 || p.Y < -15)
            {
                int last = BurstParticles.Count - 1;
                BurstParticles[idx] = BurstParticles[last];
                BurstParticles.RemoveAt(last);
            }
            else
            {
                BurstParticles[idx] = p;
                idx++;
            }
        }
    }

    private void UpdateSparkles(double dt)
    {
        int idx = 0;
        while (idx < Sparkles.Count)
        {
            var s = Sparkles[idx];
            s.Life -= dt;
            s.X += s.Vx * dt;
            s.Y += s.Vy * dt;
            s.Vx *= Math.Pow(0.15, dt);
            s.Vy *= Math.Pow(0.15, dt);
            s.Rotation += dt * 2.8;
            if (s.Life <= 0)
            {
                int last = Sparkles.Count - 1;
                Sparkles[idx] = Sparkles[last];
                Sparkles.RemoveAt(last);
            }
            else
            {
                Sparkles[idx] = s;
                idx++;
            }
        }
    }

    private void UpdateFallingAccessories(double dt)
    {
        int idx = 0;
        while (idx < FallingAccessories.Count)
        {
            var a = FallingAccessories[idx];
            a.Life -= dt;
            a.Vy += Gravity * 0.65 * dt;
            a.X += a.Vx * dt;
            a.Y += a.Vy * dt;
            a.Angle += a.AngularVel * dt;
            if (a.Life <= 0 || a.Y < -40)
            {
                int last = FallingAccessories.Count - 1;
                FallingAccessories[idx] = FallingAccessories[last];
                FallingAccessories.RemoveAt(last);
            }
            else
            {
                FallingAccessories[idx] = a;
                idx++;
            }
        }
    }

    // MARK: - Rain, Window Glass Droplets, Squeegee Wipe & Atmospheric Lightning

    public void TriggerLightning()
    {
        ActiveLightning = LightningBolt.Generate(Bounds, _rng);
        Audio?.PlayThunder();
    }

    public void TriggerWipeMoisture()
    {
        double startY = Bounds.Height + 24;
        WipeSweep = new WipeSweepState
        {
            Y = startY,
            PrevY = startY,
            Speed = Math.Max(1850, Bounds.Height * 2.15)
        };
        Audio?.PlayWaterSplash(0.55f);
    }

    private void ReleaseGlassDroplets(SurfaceID surfaceId, Rect rect)
    {
        int idx = 0;
        while (idx < GlassDroplets.Count)
        {
            if (GlassDroplets[idx].SurfaceId == surfaceId)
            {
                var d = GlassDroplets[idx];
                SpawnRainSplash(
                    rect.X + d.LocalX,
                    rect.Y + d.LocalY,
                    _rng.NextDouble() * 44 - 22,
                    _rng.NextDouble() * 45 - 30,
                    Math.Max(1.3, d.Radius * 0.55)
                );
                int last = GlassDroplets.Count - 1;
                GlassDroplets[idx] = GlassDroplets[last];
                GlassDroplets.RemoveAt(last);
            }
            else
            {
                idx++;
            }
        }
    }

    private void SpawnRaindrops(double dt, SnowPreferences prefs)
    {
        double widthFactor = Math.Max(Bounds.Width, 600.0) / 1000.0;
        int maxCount = (int)(prefs.Intensity.MaxRaindropsPer1000Pt() * widthFactor);
        if (Raindrops.Count >= maxCount) return;

        _rainSpawnAccumulator += prefs.Intensity.RaindropsPerSecondPer1000Pt() * widthFactor * dt;
        int toSpawn = Math.Min(22, (int)_rainSpawnAccumulator);
        _rainSpawnAccumulator -= toSpawn;

        for (int i = 0; i < toSpawn; i++)
        {
            if (Raindrops.Count >= maxCount) break;
            Raindrops.Add(Raindrop.Spawn(Bounds.Width, Bounds.Height + 8 + _rng.NextDouble() * 40, CurrentWind, prefs.Intensity, _rng));
        }
    }

    private void UpdateRaindrops(double dt, SnowPreferences prefs)
    {
        double windBase = CurrentWind * 220.0;
        Point? cp = _lastCursorPoint;

        int idx = 0;
        while (idx < Raindrops.Count)
        {
            var drop = Raindrops[idx];
            double targetVx = windBase * (0.45 + drop.Depth * 0.95);
            drop.Vx += (targetVx - drop.Vx) * Math.Min(1.0, dt * 4.5);

            double prevY = drop.Y;
            drop.X += drop.Vx * dt;
            drop.Y += drop.Vy * dt;

            if (cp.HasValue && drop.Depth > 0.45)
            {
                double dx = drop.X - cp.Value.X;
                double dy = drop.Y - cp.Value.Y;
                if (dx * dx + dy * dy < 16 * 16)
                {
                    SpawnRainSplash(
                        drop.X, drop.Y,
                        dx * 9.0 + _cursorVelocity.X * 0.25 + (_rng.NextDouble() * 70 - 35),
                        45 + _rng.NextDouble() * 75,
                        1.1 + _rng.NextDouble() * 1.1
                    );
                    int last = Raindrops.Count - 1;
                    Raindrops[idx] = Raindrops[last];
                    Raindrops.RemoveAt(last);
                    continue;
                }
            }

            bool hit = false;
            for (int s = OrderedSurfaceIds.Count - 1; s >= 0; s--)
            {
                if (!Surfaces.TryGetValue(OrderedSurfaceIds[s], out var surface)) continue;
                if (surface.IsWindowBottom) continue;
                if (surface.IsWindow && drop.Depth < 0.34) continue;
                if (drop.X < surface.XMin || drop.X > surface.XMax) continue;
                int bin = surface.BinIndex(drop.X);
                if (bin >= 0 && !surface.VisibleMask[bin]) continue;

                double ly = surface.Y;
                if (prevY >= ly - 2 && drop.Y <= ly)
                {
                    surface.Wetness = Math.Min(1.0, surface.Wetness + 0.022);
                    int splashCount = drop.Depth > 0.7 ? 3 : 2;
                    for (int k = 0; k < splashCount; k++)
                    {
                        SpawnRainSplash(
                            drop.X + (_rng.NextDouble() * 4 - 2),
                            ly + 1,
                            drop.Vx * 0.15 + (_rng.NextDouble() * 150 - 75),
                            (55 + _rng.NextDouble() * 100) * (0.55 + drop.Depth * 0.55),
                            1.0 + _rng.NextDouble() * 1.2
                        );
                    }
                    if (drop.Depth > 0.45 && _rng.NextDouble() < 0.60)
                        SpawnRainRipple(drop.X, ly + 1, (9 + _rng.NextDouble() * 11) * (0.6 + drop.Depth * 0.5));
                    if (drop.Depth > 0.72 && _rng.NextDouble() < 0.24)
                        SpawnGlassGlint(drop.X, ly + 1, 6 + _rng.NextDouble() * 8);
                    hit = true;
                    break;
                }
            }

            if (hit || drop.Y < -30 || drop.X < -480 || drop.X > Bounds.Width + 480)
            {
                int last = Raindrops.Count - 1;
                Raindrops[idx] = Raindrops[last];
                Raindrops.RemoveAt(last);
            }
            else
            {
                Raindrops[idx] = drop;
                idx++;
            }
        }
    }

    private void SpawnGlassDroplets(double dt, SnowPreferences prefs)
    {
        if (WipeSweep != null) return;

        double spawnRate = prefs.Intensity switch
        {
            SnowIntensity.Light => 4.0,
            SnowIntensity.Medium => 8.5,
            SnowIntensity.Heavy => 14.0,
            SnowIntensity.Blizzard => 20.0,
            _ => 8.5
        };
        _glassDropletSpawnAccum += spawnRate * dt;
        int toSpawn = Math.Min(3, (int)_glassDropletSpawnAccum);
        if (toSpawn <= 0) return;
        _glassDropletSpawnAccum -= toSpawn;

        var candidates = new List<(SnowSurface Surface, Rect Rect, double Weight)>();
        double totalWeight = 0;
        foreach (var id in OrderedSurfaceIds)
        {
            if (!Surfaces.TryGetValue(id, out var surf) || surf.VisibleGlassRects.Count == 0) continue;
            foreach (var r in surf.VisibleGlassRects)
            {
                double area = r.Width * r.Height;
                if (area <= 1800) continue;
                double w = Math.Sqrt(area);
                candidates.Add((surf, r, w));
                totalWeight += w;
            }
        }
        if (totalWeight <= 0) return;

        for (int n = 0; n < toSpawn; n++)
        {
            double pick = _rng.NextDouble() * totalWeight;
            var chosen = candidates[0];
            foreach (var c in candidates)
            {
                pick -= c.Weight;
                if (pick <= 0) { chosen = c; break; }
            }

            var surf = chosen.Surface;
            var gr = chosen.Rect;
            double padX = Math.Min(14, gr.Width * 0.10);
            double padY = Math.Min(14, gr.Height * 0.10);
            if (gr.Width <= padX * 2 + 8 || gr.Height <= padY * 2 + 8) continue;

            double wx, wy;
            if (_rng.NextDouble() < 0.56)
            {
                int band = _rng.Next(3);
                if (band == 0)
                {
                    wx = gr.X + padX + _rng.NextDouble() * (gr.Width - padX * 2);
                    double minBandY = Math.Max(gr.Y + padY, gr.Y + gr.Height - Math.Min(gr.Height * 0.34, 140));
                    wy = minBandY + _rng.NextDouble() * Math.Max(1, (gr.Y + gr.Height - padY) - minBandY);
                }
                else if (band == 1)
                {
                    wx = gr.X + padX + _rng.NextDouble() * Math.Max(1, Math.Min(gr.Width * 0.24, 120) - padX);
                    wy = gr.Y + padY + _rng.NextDouble() * (gr.Height - padY * 2);
                }
                else
                {
                    double minBandX = Math.Max(gr.X + padX, gr.X + gr.Width - Math.Min(gr.Width * 0.24, 120));
                    wx = minBandX + _rng.NextDouble() * Math.Max(1, (gr.X + gr.Width - padX) - minBandX);
                    wy = gr.Y + padY + _rng.NextDouble() * (gr.Height - padY * 2);
                }
            }
            else
            {
                wx = gr.X + padX + _rng.NextDouble() * (gr.Width - padX * 2);
                wy = gr.Y + padY + _rng.NextDouble() * (gr.Height - padY * 2);
            }

            double localX = wx - surf.Rect.X;
            double localY = wy - surf.Rect.Y;
            double newR = 2.0 + _rng.NextDouble() * 2.3;
            const double maxMergeR = 5.5;
            surf.Wetness = Math.Min(1.0, surf.Wetness + 0.025);

            bool merged = false;
            for (int i = 0; i < GlassDroplets.Count; i++)
            {
                var ex = GlassDroplets[i];
                if (ex.SurfaceId != surf.Id || ex.IsFadingOut) continue;
                double dx = ex.LocalX - localX;
                double dy = ex.LocalY - localY;
                if (dx * dx + dy * dy < 15 * 15)
                {
                    ex.Radius = Math.Min(maxMergeR, Math.Sqrt(ex.Radius * ex.Radius + newR * newR * 0.52));
                    if (ex.Radius > maxMergeR * 0.78 && ex.Vy == 0)
                        ex.Vy = -(22 + _rng.NextDouble() * 30);
                    merged = true;
                    break;
                }
            }

            if (!merged)
            {
                if (GlassDroplets.Count >= MaxGlassDroplets) GlassDroplets.RemoveAt(0);
                bool startTrickle = newR > maxMergeR * 0.72 && _rng.NextDouble() < 0.35;
                GlassDroplets.Add(new GlassDroplet
                {
                    SurfaceId = surf.Id,
                    LocalX = localX,
                    LocalY = localY,
                    Radius = newR,
                    Vy = startTrickle ? -(16 + _rng.NextDouble() * 22) : 0,
                    WobblePhase = _rng.NextDouble() * Math.PI * 2.0,
                    WobbleSpeed = 3.5 + _rng.NextDouble() * 4.0,
                    FadeAlpha = 0.05,
                    IsFadingOut = false
                });
            }
        }
    }

    private void UpdateGlassDroplets(double dt, bool isRain)
    {
        if (GlassDroplets.Count == 0) return;

        int idx = 0;
        while (idx < GlassDroplets.Count)
        {
            var d = GlassDroplets[idx];
            if (!Surfaces.TryGetValue(d.SurfaceId, out var surf))
            {
                int last = GlassDroplets.Count - 1;
                GlassDroplets[idx] = GlassDroplets[last];
                GlassDroplets.RemoveAt(last);
                continue;
            }

            if (!isRain) d.IsFadingOut = true;

            if (d.IsFadingOut)
            {
                d.FadeAlpha -= dt * 0.55;
                d.Radius = Math.Max(0.8, d.Radius - dt * 0.45);
                if (d.FadeAlpha <= 0.02)
                {
                    int last = GlassDroplets.Count - 1;
                    GlassDroplets[idx] = GlassDroplets[last];
                    GlassDroplets.RemoveAt(last);
                    continue;
                }
            }
            else
            {
                d.FadeAlpha = Math.Min(1.0, d.FadeAlpha + dt * 3.8);
            }

            double windowShake = surf.IsWindow ? Hypot(surf.Ax, surf.Ay) : 0;
            if (d.Vy == 0)
            {
                if ((d.Radius > 3.8 && _rng.NextDouble() < dt * (d.Radius - 3.5) * 0.65) ||
                    (windowShake > 1800 && _rng.NextDouble() < dt * 8.0))
                {
                    d.Vy = -(22 + _rng.NextDouble() * 28);
                }
            }
            else
            {
                d.WobblePhase += d.WobbleSpeed * dt;
                d.Vy = Math.Max(-155.0, d.Vy - (38.0 + d.Radius * 11.0) * dt);
                d.LocalX += (Math.Sin(d.WobblePhase) * 12.0 + CurrentWind * 9.0) * dt;
                d.LocalY += d.Vy * dt;

                var curPt = new Point(d.LocalX, d.LocalY);
                if (d.Trail.Count == 0 || Hypot(curPt.X - d.Trail[^1].X, curPt.Y - d.Trail[^1].Y) >= 6.5)
                {
                    d.Trail.Add(curPt);
                    if (d.Trail.Count > 12) d.Trail.RemoveAt(0);
                }

                d.Radius = Math.Max(1.9, d.Radius - dt * 0.08);
                if (d.Radius < 2.45 && _rng.NextDouble() < dt * 1.4)
                {
                    d.Vy *= 0.25;
                    if (Math.Abs(d.Vy) < 8) d.Vy = 0;
                }
            }

            var worldPt = new Point(surf.Rect.X + d.LocalX, surf.Rect.Y + d.LocalY);
            if (!surf.IsPointInVisibleGlass(worldPt, d.Radius + 3.0))
            {
                if (d.Vy < -10)
                {
                    SpawnRainSplash(
                        worldPt.X, worldPt.Y,
                        (_rng.NextDouble() * 28 - 14) + surf.Vx * 0.12,
                        Math.Min(-20, d.Vy * 0.45),
                        Math.Max(1.2, d.Radius * 0.48)
                    );
                }
                int last = GlassDroplets.Count - 1;
                GlassDroplets[idx] = GlassDroplets[last];
                GlassDroplets.RemoveAt(last);
                continue;
            }
            idx++;
        }

        if (GlassDroplets.Count >= 2)
        {
            var removed = new HashSet<int>();
            for (int i = 0; i < GlassDroplets.Count; i++)
            {
                if (removed.Contains(i) || GlassDroplets[i].Vy == 0) continue;
                var a = GlassDroplets[i];
                for (int j = 0; j < GlassDroplets.Count; j++)
                {
                    if (j == i || removed.Contains(j)) continue;
                    var b = GlassDroplets[j];
                    if (a.SurfaceId != b.SurfaceId) continue;
                    double dx = a.LocalX - b.LocalX;
                    double dy = a.LocalY - b.LocalY;
                    double reach = (a.Radius + b.Radius) * 1.12;
                    if (dx * dx + dy * dy <= reach * reach)
                    {
                        a.Radius = Math.Min(5.6, Math.Sqrt(a.Radius * a.Radius + b.Radius * b.Radius * 0.58));
                        a.Vy = Math.Max(-165, Math.Min(a.Vy, b.Vy) - 16);
                        removed.Add(j);
                    }
                }
            }
            if (removed.Count > 0)
            {
                foreach (int rIdx in removed.OrderByDescending(x => x))
                    GlassDroplets.RemoveAt(rIdx);
            }
        }
    }

    private void SpawnRainSplash(double x, double y, double vx, double vy, double radius)
    {
        if (RainSplashes.Count >= MaxRainSplashes) RainSplashes.RemoveAt(0);
        double life = 0.22 + _rng.NextDouble() * 0.26;
        RainSplashes.Add(new RainSplashDrop { X = x, Y = y, Vx = vx, Vy = vy, Radius = radius, Life = life, MaxLife = life });
    }

    private void SpawnRainRipple(double x, double y, double maxRadius)
    {
        if (RainRipples.Count >= MaxRainRipples) RainRipples.RemoveAt(0);
        double life = 0.28 + _rng.NextDouble() * 0.24;
        RainRipples.Add(new RainRipple { X = x, Y = y, Radius = 2.0, MaxRadius = maxRadius, Life = life, MaxLife = life });
    }

    private void SpawnGlassGlint(double x, double y, double radius)
    {
        if (GlassGlints.Count >= MaxGlassGlints) GlassGlints.RemoveAt(0);
        double life = 0.18 + _rng.NextDouble() * 0.16;
        GlassGlints.Add(new GlassGlint { X = x, Y = y, Radius = radius, Life = life, MaxLife = life });
    }

    private void UpdateRainSplashesAndRipples(double dt)
    {
        int sIdx = 0;
        while (sIdx < RainSplashes.Count)
        {
            var s = RainSplashes[sIdx];
            s.Life -= dt;
            s.Vy += Gravity * 0.95 * dt;
            s.X += s.Vx * dt;
            s.Y += s.Vy * dt;
            if (s.Life <= 0 || s.Y < -15)
            {
                int last = RainSplashes.Count - 1;
                RainSplashes[sIdx] = RainSplashes[last];
                RainSplashes.RemoveAt(last);
            }
            else
            {
                RainSplashes[sIdx] = s;
                sIdx++;
            }
        }

        int rIdx = 0;
        while (rIdx < RainRipples.Count)
        {
            var r = RainRipples[rIdx];
            r.Life -= dt;
            r.Radius = 2.0 + (r.MaxRadius - 2.0) * r.Progress;
            if (r.Life <= 0)
            {
                int last = RainRipples.Count - 1;
                RainRipples[rIdx] = RainRipples[last];
                RainRipples.RemoveAt(last);
            }
            else
            {
                RainRipples[rIdx] = r;
                rIdx++;
            }
        }
    }

    private void UpdateGlassGlints(double dt)
    {
        int idx = 0;
        while (idx < GlassGlints.Count)
        {
            var g = GlassGlints[idx];
            g.Life -= dt;
            if (g.Life <= 0)
            {
                int last = GlassGlints.Count - 1;
                GlassGlints[idx] = GlassGlints[last];
                GlassGlints.RemoveAt(last);
            }
            else
            {
                GlassGlints[idx] = g;
                idx++;
            }
        }
    }

    private void UpdateLightningScheduler(double dt, SnowPreferences prefs)
    {
        if (!prefs.LightningEnabled) return;
        double rateScale = prefs.Intensity switch
        {
            SnowIntensity.Light => 0.22,
            SnowIntensity.Medium => 0.55,
            SnowIntensity.Heavy => 1.0,
            SnowIntensity.Blizzard => 1.85,
            _ => 0.55
        };
        _lightningTimer -= dt * rateScale;
        if (_lightningTimer <= 0)
        {
            TriggerLightning();
            _lightningTimer = 9.0 + _rng.NextDouble() * 10.0;
        }
    }

    private void UpdateActiveLightning(double dt)
    {
        if (ActiveLightning == null) return;
        ActiveLightning.Life -= dt;
        if (ActiveLightning.Life <= 0) ActiveLightning = null;
    }

    private void UpdateWipeSweep(double dt)
    {
        if (WipeSweep == null) return;
        WipeSweep.PrevY = WipeSweep.Y;
        WipeSweep.Y -= WipeSweep.Speed * dt;

        int dIdx = 0;
        while (dIdx < GlassDroplets.Count)
        {
            var d = GlassDroplets[dIdx];
            double wy = (Surfaces.TryGetValue(d.SurfaceId, out var surf) ? surf.Rect.Y : 0) + d.LocalY;
            if (wy >= WipeSweep.Y)
            {
                double wx = (surf != null ? surf.Rect.X : 0) + d.LocalX;
                SpawnGlassGlint(wx, wy, d.Radius * 2.4);
                int last = GlassDroplets.Count - 1;
                GlassDroplets[dIdx] = GlassDroplets[last];
                GlassDroplets.RemoveAt(last);
            }
            else
            {
                dIdx++;
            }
        }

        foreach (var surf in Surfaces.Values)
        {
            if (surf.Y >= WipeSweep.Y || (surf.Id == SurfaceID.ScreenBottom && WipeSweep.Y <= 16))
            {
                if (surf.Wetness > 0.05) surf.ClearWater();
                if (surf.HasVisibleSnow) surf.Clear();
            }
        }

        RainRipples.RemoveAll(r => r.Y >= WipeSweep.Y);
        RainSplashes.RemoveAll(s => s.Y >= WipeSweep.Y);

        if (WipeSweep.Y < -36)
        {
            foreach (var surf in Surfaces.Values) surf.ClearWater();
            GlassDroplets.Clear();
            RainRipples.Clear();
            WipeSweep = null;
        }
    }

    public void SummonSnowball()
    {
        if (Snowballs.Count >= MaxSnowballs) return;
        double sx = Bounds.Width * (0.25 + _rng.NextDouble() * 0.50);
        double sy = Bounds.Height * (0.58 + _rng.NextDouble() * 0.18);
        double r = 14 + _rng.NextDouble() * 10;
        Snowballs.Add(new Snowball(sx, sy, r, _rng.NextDouble() * 140 - 70, 40, _rng));
        Audio?.PlayPop();
        SpawnCelebrationSparkles(new Point(sx, sy), 6);
    }

    public void ClearAllSnow()
    {
        foreach (var s in Surfaces.Values) s.Clear();
        Snowballs.Clear();
        Snowmen.Clear();
        Snowplows.Clear();
        RainSplashes.Clear();
        RainRipples.Clear();
        GlassDroplets.Clear();
        GlassGlints.Clear();
        WipeSweep = null;
        BurstParticles.Clear();
        FallingAccessories.Clear();
        GrabbedTarget = null;
        HoveredTarget = null;
        SnapPreview = null;
    }

    private void ShrinkEntitiesForMelt(double dt)
    {
        for (int i = Snowballs.Count - 1; i >= 0; i--)
        {
            Snowballs[i].Radius -= dt * 8.0;
            if (Snowballs[i].Radius < 4.5) Snowballs.RemoveAt(i);
        }
        for (int i = Snowmen.Count - 1; i >= 0; i--)
        {
            Snowmen[i].PopScale -= dt * 0.45;
            if (Snowmen[i].PopScale < 0.15) Snowmen.RemoveAt(i);
        }
    }
}
