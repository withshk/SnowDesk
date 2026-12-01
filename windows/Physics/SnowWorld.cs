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
    Snowman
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
}

/// <summary>
/// Full per-monitor interactive winter snow physics simulation (Y-up DIP coordinate space).
/// </summary>
public sealed class SnowWorld
{
    private const double Gravity = -780.0;
    private const int MaxSnowballs = 24;
    private const int MaxSnowmen = 10;
    private const int MaxBurstParticles = 280;

    private readonly Random _rng = new();

    public Size Bounds { get; private set; }
    public ISnowWorldAudio? Audio { get; set; }

    public Dictionary<SurfaceID, SnowSurface> Surfaces { get; } = new();
    public List<SurfaceID> OrderedSurfaceIds { get; } = new();

    public List<Snowflake> Snowflakes { get; } = new();
    public List<BurstParticle> BurstParticles { get; } = new();
    public List<SparkleParticle> Sparkles { get; } = new();
    public List<FallingAccessory> FallingAccessories { get; } = new();
    public List<Snowball> Snowballs { get; } = new();
    public List<Snowman> Snowmen { get; } = new();

    public InteractiveTarget? HoveredTarget { get; private set; }
    public InteractiveTarget? GrabbedTarget { get; private set; }
    public SnapPreview? SnapPreview { get; private set; }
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
    private double _crunchCooldown;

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
            if (surface.IsWindow) continue;
            int count = surface.BinCount;
            if (count <= 6) continue;
            for (int i = 0; i < count; i++)
            {
                if (!surface.VisibleMask[i]) continue;
                double wave = Math.Sin(i * 0.14) * 3.5 + Math.Cos(i * 0.06) * 2.5;
                double baseDepth = 12.0;
                surface.Heights[i] = Math.Max(surface.Heights[i], baseDepth + wave);
            }
        }
    }

    public void SyncSurfaces(List<TrackedLedge> ledges, double dt, SnowPreferences prefs)
    {
        bool isFirst = Surfaces.Count == 0;
        var activeIds = new HashSet<SurfaceID>();
        OrderedSurfaceIds.Clear();

        foreach (var ledge in ledges)
        {
            activeIds.Add(ledge.Id);
            OrderedSurfaceIds.Add(ledge.Id);
            double maxDepth = ledge.IsWindow
                ? prefs.MaxSnowDepth.MaxWindowDepth()
                : prefs.MaxSnowDepth.MaxBottomDepth();

            if (Surfaces.TryGetValue(ledge.Id, out var existing))
            {
                double prevX = existing.XMin;
                double prevY = existing.Y;
                var shed = existing.Sync(ledge, dt, maxDepth, _rng);

                double dx = existing.XMin - prevX;
                double dy = existing.Y - prevY;
                if (ledge.IsWindow && (Math.Abs(dx) > 0.01 || Math.Abs(dy) > 0.01))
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

        foreach (var id in toRemove)
        {
            var removed = Surfaces[id];
            if (removed.IsWindow && removed.HasVisibleSnow)
            {
                int step = Math.Max(1, removed.BinCount / 22);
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
    }

    public void Step(double rawDt, SnowPreferences prefs, Point? cursorLocalPoint, bool altPressed)
    {
        double dt = Math.Clamp(rawDt, 1.0 / 240.0, 1.0 / 28.0);
        _simTime += dt;
        _crunchCooldown = Math.Max(0, _crunchCooldown - dt);

        double gust = Math.Sin(_simTime * 0.47) * 0.14 + Math.Sin(_simTime * 1.31) * 0.06;
        CurrentWind = prefs.WindStrength + gust;

        UpdateCursorState(cursorLocalPoint, dt, prefs, altPressed);

        if (!prefs.IsMelting) SpawnSnowflakes(dt, prefs);
        UpdateSnowflakes(dt, prefs);

        foreach (var surface in Surfaces.Values)
        {
            surface.Relax(dt);
            if (prefs.IsMelting) surface.Melt(22.0, dt);
        }

        if (prefs.IsMelting)
        {
            ShrinkEntitiesForMelt(dt);
            bool anyLeft = Surfaces.Values.Any(s => s.HasVisibleSnow) || Snowballs.Count > 0 || Snowmen.Count > 0;
            if (!anyLeft) prefs.IsMelting = false;
        }

        UpdateSnowballs(dt);
        UpdateSnowmen(dt);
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
                    if (f.X < surface.XMin || f.X > surface.XMax) continue;
                    double topY = surface.SurfaceTopY(f.X);
                    if (prevY >= topY - 3 && f.Y <= topY)
                    {
                        double maxDepth = surface.IsWindow
                            ? prefs.MaxSnowDepth.MaxWindowDepth()
                            : prefs.MaxSnowDepth.MaxBottomDepth();
                        double amount = (0.34 + f.Radius * 0.14) * accumScale;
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
            HoveredTarget = FindInteractiveTarget(pt);

        _cursorSweepMass = Math.Max(0, _cursorSweepMass - dt * 11.0);
        if (GrabbedTarget.HasValue) return;

        double speed = Hypot(_cursorVelocity.X, _cursorVelocity.Y);
        if (speed <= 36) return;

        if (!IsAltScoopDragging)
        {
            foreach (var ball in Snowballs)
            {
                if (ball.IsGrabbed) continue;
                double dx = ball.X - pt.X;
                double dy = ball.Y - pt.Y;
                double dist = Hypot(dx, dy);
                double touchR = ball.Radius + 14;
                if (dist < touchR && dist > 0.1)
                {
                    double str = Math.Min(1.0, (touchR - dist) / touchR);
                    ball.Vx = Math.Clamp(ball.Vx + _cursorVelocity.X * str * 0.34, -520, 520);
                    if (_cursorVelocity.Y > 40)
                        ball.Vy += Math.Min(180, _cursorVelocity.Y * str * 0.18);
                }
            }

            foreach (var man in Snowmen)
            {
                if (!man.IsGrabbed && man.Contains(pt, 4))
                    man.WobbleVel += Math.Clamp(_cursorVelocity.X * 0.006, -4.0, 4.0) * dt * 28.0;
            }
        }

        double totalSwept = 0;
        SnowSurface? touched = null;
        double pushRadius = (IsAltScoopDragging || altPressed || prefs.IsPlayMode) ? 28.0 : 21.0;

        foreach (var surface in Surfaces.Values)
        {
            double maxDepth = surface.IsWindow
                ? prefs.MaxSnowDepth.MaxWindowDepth()
                : prefs.MaxSnowDepth.MaxBottomDepth();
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
            if (Math.Abs(_cursorVelocity.X) > 55)
            {
                if (_cursorSweepDirection != 0 && _cursorSweepDirection != dir)
                    _cursorSweepMass *= 0.45;
                _cursorSweepDirection = dir;
                _cursorSweepMass += totalSwept * (IsAltScoopDragging ? 1.85 : 1.0);
            }

            double threshold = IsAltScoopDragging ? 12.0 : 24.0;
            double minInterval = IsAltScoopDragging ? 0.35 : 0.85;
            if (_cursorSweepMass >= threshold &&
                (_simTime - _lastSnowballSpawnTime) >= minInterval &&
                Snowballs.Count < MaxSnowballs)
            {
                bool hasNearby = Snowballs.Any(b => Hypot(b.X - pt.X, b.Y - pt.Y) < b.Radius + 26);
                if (!hasNearby)
                {
                    double initR = IsAltScoopDragging ? 12.5 : 11.0;
                    double spawnX = pt.X + dir * 10;
                    double surfaceY = touched.SurfaceTopY(spawnX);
                    double rollVx = Math.Clamp(_cursorVelocity.X * 0.52, -300, 300);
                    var ball = new Snowball(spawnX, surfaceY + initR * 0.85, initR, rollVx, 35, _rng)
                    {
                        AttachedSurfaceId = touched.Id,
                        IsGrounded = true
                    };
                    ball.TriggerSquash(0.14);
                    Snowballs.Add(ball);

                    _cursorSweepMass = 0;
                    _lastSnowballSpawnTime = _simTime;
                    Audio?.PlayPop();

                    for (int i = 0; i < 6; i++)
                    {
                        SpawnBurst(
                            spawnX,
                            surfaceY + 4,
                            rollVx * 0.35 + (_rng.NextDouble() * 110 - 55),
                            30 + _rng.NextDouble() * 65,
                            2.0 + _rng.NextDouble() * 2.2,
                            0.4 + _rng.NextDouble() * 0.4,
                            canDeposit: false
                        );
                    }
                }
            }
        }
    }

    public InteractiveTarget? FindInteractiveTarget(Point point)
    {
        for (int i = Snowballs.Count - 1; i >= 0; i--)
            if (Snowballs[i].Contains(point, 7))
                return new InteractiveTarget(TargetKind.Snowball, Snowballs[i].Id);

        for (int i = Snowmen.Count - 1; i >= 0; i--)
            if (Snowmen[i].Contains(point, 6))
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

    public bool HandleMouseDown(Point point, bool altPressed, bool playMode)
    {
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
            else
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
            return true;
        }

        if (altPressed || playMode)
        {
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
            ball.X = Math.Clamp(point.X + _dragOffset.X, ball.Radius, Bounds.Width - ball.Radius);
            ball.Y = Math.Clamp(point.Y + _dragOffset.Y, ball.Radius, Bounds.Height - ball.Radius);
            ball.Rotation -= _dragVelocity.X * 0.002;

            foreach (var surface in Surfaces.Values)
            {
                if (ball.X < surface.XMin || ball.X > surface.XMax) continue;
                double topY = surface.SurfaceTopY(ball.X);
                if (Math.Abs((ball.Y - ball.Radius) - topY) < 12 && Math.Abs(_dragVelocity.X) > 40)
                {
                    double scooped = surface.Scoop(ball.X, ball.Radius * 0.72, 0.24);
                    if (scooped > 0.1)
                    {
                        ball.Grow(scooped);
                        if (_crunchCooldown <= 0)
                        {
                            Audio?.PlaySnowCrunch(0.45f);
                            _crunchCooldown = 0.13;
                        }
                    }
                }
            }

            SnapPreview = FindSnapCandidate(ball);
        }
        else
        {
            var man = Snowmen.FirstOrDefault(m => m.Id == GrabbedTarget.Value.Id);
            if (man == null) return;
            man.X = Math.Clamp(point.X + _dragOffset.X, man.BottomRadius, Bounds.Width - man.BottomRadius);
            man.Y = Math.Clamp(point.Y + _dragOffset.Y, 0, Math.Max(0, Bounds.Height - man.TotalHeight));
            man.WobbleAngle = Math.Clamp(-_dragVelocity.X * 0.0005, -0.35, 0.35);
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
        else
        {
            var man = Snowmen.FirstOrDefault(m => m.Id == target.Id);
            if (man != null)
            {
                man.IsGrabbed = false;
                man.Vx = clampedVx * 0.55;
                man.Vy = clampedVy * 0.55;
            }
        }

        SnapPreview = null;
    }

    public bool HandleRightMouseDown(Point point)
    {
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

            double prevBottom = ball.Y - ball.Radius;
            ball.X += ball.Vx * dt;
            ball.Y += ball.Vy * dt;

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
            if (ball.Y + ball.Radius > Bounds.Height)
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

                double topY = surface.SurfaceTopY(ball.X);
                double newBottom = ball.Y - ball.Radius;
                bool wasOnThis = ball.AttachedSurfaceId == id;

                if ((ball.Vy <= 0 && prevBottom >= topY - 12 && newBottom <= topY + 3) ||
                    (wasOnThis && newBottom <= topY + 8 && ball.Vy <= 25))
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
                double impact = Math.Abs(ball.Vy);
                bool wasAir = !ball.IsGrounded;

                ball.Y = bestY + ball.Radius * 0.88;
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

                double leftH = landed.HeightAt(Math.Max(landed.XMin, ball.X - 10));
                double rightH = landed.HeightAt(Math.Min(landed.XMax, ball.X + 10));
                double slope = (rightH - leftH) / 20.0;
                ball.Vx -= slope * 210.0 * dt;
                ball.Vx *= Math.Pow(0.22, dt);
                if (Math.Abs(ball.Vx) < 4) ball.Vx = 0;

                double rollDist = Math.Abs(ball.Vx * dt);
                ball.Rotation -= (ball.Vx * dt) / Math.Max(ball.Radius, 6.0);

                if (rollDist > 0.35 && Math.Abs(ball.Vx) > 22)
                {
                    double scooped = landed.Scoop(ball.X, ball.Radius * 0.78, Math.Min(0.32, rollDist * 0.045));
                    if (scooped > 0.08)
                    {
                        ball.Grow(scooped);
                        if (_crunchCooldown <= 0 && Math.Abs(ball.Vx) > 55)
                        {
                            Audio?.PlaySnowCrunch((float)Math.Min(0.75, Math.Abs(ball.Vx) / 360.0));
                            _crunchCooldown = 0.16;
                        }
                        if (_rng.NextDouble() < 0.38)
                        {
                            SpawnBurst(
                                ball.X - (ball.Vx > 0 ? ball.Radius * 0.6 : -ball.Radius * 0.6),
                                bestY + 2,
                                -ball.Vx * 0.18 + (_rng.NextDouble() * 50 - 25),
                                18 + _rng.NextDouble() * 37,
                                1.8 + _rng.NextDouble() * 1.7,
                                0.3 + _rng.NextDouble() * 0.35,
                                canDeposit: false
                            );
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
            man.X = Math.Clamp(man.X + man.Vx * dt, man.BottomRadius, Bounds.Width - man.BottomRadius);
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

    private SnapPreview? FindSnapCandidate(Snowball dragged)
    {
        foreach (var man in Snowmen)
        {
            if (man.TierCount != 2 || man.IsGrabbed) continue;
            var snapPt = man.TopSnapPoint();
            double dist = Hypot(dragged.X - snapPt.X, dragged.Y - snapPt.Y);
            if (dist <= man.HeadTier.Radius + dragged.Radius + 26 && dragged.Radius <= man.HeadTier.Radius * 1.25)
                return new SnapPreview(snapPt, dragged.Radius, IsUpgradeToThreeTier: true);
        }

        SnapPreview? best = null;
        double bestDist = double.PositiveInfinity;
        foreach (var other in Snowballs)
        {
            if (other.Id == dragged.Id || other.IsGrabbed) continue;
            double expectedY = other.Y + (other.Radius + dragged.Radius) * 0.78;
            double dist = Hypot(dragged.X - other.X, dragged.Y - expectedY);
            if (dist <= other.Radius + dragged.Radius + 24 && dist < bestDist)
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

        foreach (var man in Snowmen)
        {
            if (man.TierCount != 2 || man.IsGrabbed) continue;
            var snapPt = man.TopSnapPoint();
            if (Hypot(ball.X - snapPt.X, ball.Y - snapPt.Y) <= man.HeadTier.Radius + ball.Radius + 26 &&
                ball.Radius <= man.HeadTier.Radius * 1.25)
            {
                Snowballs.RemoveAt(ballIndex);
                man.AddThirdTier(ball.Radius, _rng);
                Audio?.PlaySnowmanChime();
                SpawnCelebrationSparkles(new Point(man.X, man.Y + man.TotalHeight * 0.78), 16);
                return true;
            }
        }

        if (Snowmen.Count >= MaxSnowmen) return false;

        int candidateIdx = -1;
        double bestDist = double.PositiveInfinity;
        for (int i = 0; i < Snowballs.Count; i++)
        {
            if (i == ballIndex || Snowballs[i].IsGrabbed) continue;
            var other = Snowballs[i];
            double expectedY = other.Y + (other.Radius + ball.Radius) * 0.78;
            double dist = Hypot(ball.X - other.X, ball.Y - expectedY);
            if (dist <= other.Radius + ball.Radius + 24 && dist < bestDist)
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
            double[] radii = { Math.Max(baseBall.Radius, topBall.Radius), Math.Min(baseBall.Radius, topBall.Radius) };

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
                if (verticalStack && relSpeed < 220 && a.MergeCooldown <= 0 && b.MergeCooldown <= 0 &&
                    Snowmen.Count + newSnowmen.Count < MaxSnowmen)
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
                            new[] { Math.Max(lower.Radius, upper.Radius), Math.Min(lower.Radius, upper.Radius) },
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

                if (man.TierCount == 2 && speed < 230 && ball.MergeCooldown <= 0)
                {
                    var topPt = man.TopSnapPoint();
                    if (Hypot(ball.X - topPt.X, ball.Y - topPt.Y) < man.HeadTier.Radius + ball.Radius + 10 &&
                        ball.Y > man.Y + man.HeadTier.CenterOffsetY &&
                        ball.Radius <= man.HeadTier.Radius * 1.25)
                    {
                        ballsToRemove.Add(ball.Id);
                        man.AddThirdTier(ball.Radius, _rng);
                        Audio?.PlaySnowmanChime();
                        SpawnCelebrationSparkles(new Point(man.X, man.Y + man.TotalHeight * 0.78), 16);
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
        if (BurstParticles.Count >= MaxBurstParticles) BurstParticles.RemoveAt(0);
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
                        double maxDepth = surface.IsWindow
                            ? prefs.MaxSnowDepth.MaxWindowDepth()
                            : prefs.MaxSnowDepth.MaxBottomDepth();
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
