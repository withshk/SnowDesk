using System;
using System.Collections.Generic;
using System.Windows;
using SnowDesk.SystemNative;

namespace SnowDesk.Physics;

/// <summary>
/// Dual-buffer organic 1D heightfield snow surface (screen bottom, Taskbar, or open window top edge)
/// with buttery-soft TargetHeights -> Heights growth, lateral cursor pushing, inertial trailing-edge
/// snow cascade, and wet-glass reflection state for Rain mode.
/// </summary>
public sealed class SnowSurface
{
    public const double BinWidth = 5.0;

    public SurfaceID Id { get; }
    public bool IsWindow { get; }
    public bool IsWindowBottom { get; }

    public double XMin { get; private set; }
    public double XMax { get; private set; }
    public double Y { get; private set; }
    public Rect Rect { get; private set; }
    public double TopClearance { get; private set; }
    public List<Rect> VisibleGlassRects { get; private set; }

    public double Vx { get; private set; }
    public double Vy { get; private set; }
    public double Ax { get; private set; }
    public double Ay { get; private set; }

    public double SnowSlipVel { get; private set; }
    public double Wetness { get; set; }
    private double _spillAccumLeft;
    private double _spillAccumRight;
    private double _bottomEdgeSpillLeft;
    private double _bottomEdgeSpillRight;

    public double[] Heights { get; private set; }
    public double[] TargetHeights { get; private set; }
    public bool[] VisibleMask { get; private set; }
    private double[] _organicBias;

    public int BinCount => Heights.Length;

    public SnowSurface(TrackedLedge ledge)
    {
        Id = ledge.Id;
        IsWindow = ledge.IsWindow;
        IsWindowBottom = ledge.IsWindowBottom;
        XMin = ledge.XMin;
        XMax = ledge.XMax;
        Y = ledge.Y;
        Rect = ledge.Rect;
        TopClearance = ledge.TopClearance;
        VisibleGlassRects = ledge.VisibleGlassRects;

        int count = Math.Max(4, (int)Math.Ceiling((ledge.XMax - ledge.XMin) / BinWidth) + 1);
        Heights = new double[count];
        TargetHeights = new double[count];
        VisibleMask = new bool[count];
        _organicBias = BuildOrganicBias(count);
        UpdateVisibleMask(ledge.VisibleSpans);
    }

    private static double[] BuildOrganicBias(int count)
    {
        var arr = new double[count];
        for (int i = 0; i < count; i++)
        {
            double t = i * 0.19;
            arr[i] = 0.86 + 0.14 * Math.Sin(t) + 0.08 * Math.Cos(t * 2.13);
        }
        return arr;
    }

    public void SetImmediateHeight(int bin, double value)
    {
        if (bin < 0 || bin >= Heights.Length) return;
        Heights[bin] = value;
        TargetHeights[bin] = value;
    }

    public List<ShedSnowParticle> Sync(TrackedLedge ledge, double dt, double maxDepth, Random rng, int maxEmit = 12)
    {
        double safeDt = Math.Max(dt, 1.0 / 120.0);
        double dx = ledge.XMin - XMin;
        double dy = ledge.Y - Y;
        double oldY = Y;

        double newVx = dx / safeDt;
        double newVy = dy / safeDt;

        double instAx = (newVx - Vx) / safeDt;
        double instAy = (newVy - Vy) / safeDt;

        Ax = Ax * 0.40 + instAx * 0.60;
        Ay = Ay * 0.40 + instAy * 0.60;
        Vx = Vx * 0.25 + newVx * 0.75;
        Vy = Vy * 0.25 + newVy * 0.75;

        double newWidth = ledge.XMax - ledge.XMin;
        XMin = ledge.XMin;
        XMax = ledge.XMax;
        Y = ledge.Y;
        Rect = ledge.Rect;
        TopClearance = ledge.TopClearance;
        VisibleGlassRects = ledge.VisibleGlassRects;

        int targetCount = Math.Max(4, (int)Math.Ceiling(newWidth / BinWidth) + 1);
        if (targetCount != Heights.Length)
        {
            var resizedH = new double[targetCount];
            var resizedT = new double[targetCount];
            int copyCount = Math.Min(Heights.Length, targetCount);
            Array.Copy(Heights, resizedH, copyCount);
            Array.Copy(TargetHeights, resizedT, copyCount);
            Heights = resizedH;
            TargetHeights = resizedT;
            VisibleMask = new bool[targetCount];
            _organicBias = BuildOrganicBias(targetCount);
        }

        UpdateVisibleMask(ledge.VisibleSpans);

        var shed = new List<ShedSnowParticle>();
        double effectiveCap = Math.Min(maxDepth, TopClearance);
        for (int i = 0; i < Heights.Length; i++)
        {
            if (!VisibleMask[i])
            {
                Heights[i] *= Math.Max(0, 1.0 - dt * 5.0);
                TargetHeights[i] *= Math.Max(0, 1.0 - dt * 5.0);
                if (Heights[i] < 0.12)
                {
                    Heights[i] = 0;
                    TargetHeights[i] = 0;
                }
            }
            else
            {
                if (Heights[i] > effectiveCap) Heights[i] = effectiveCap;
                if (TargetHeights[i] > effectiveCap) TargetHeights[i] = effectiveCap;
            }
        }

        // Inertial sliding & trailing-edge cascade when dragging a window
        if ((IsWindow || IsWindowBottom) && Heights.Length >= 4)
        {
            const double staticGripSpeed = 18.0;
            double absNewVx = Math.Abs(newVx);

            if (absNewVx > staticGripSpeed)
            {
                double sign = newVx >= 0 ? 1.0 : -1.0;
                double targetSlip = -sign * (absNewVx - staticGripSpeed) * 0.86;
                SnowSlipVel += (targetSlip - SnowSlipVel) * Math.Min(1.0, safeDt * 16.0);
            }
            else
            {
                if (Math.Abs(instAx) > 1100)
                    SnowSlipVel -= instAx * safeDt * 0.16;
                SnowSlipVel *= Math.Pow(0.025, safeDt);
                if (Math.Abs(SnowSlipVel) < 4.0) SnowSlipVel = 0;
            }
            SnowSlipVel = Math.Clamp(SnowSlipVel, -1400, 1400);

            double shiftPt = SnowSlipVel * safeDt;
            if (Math.Abs(shiftPt) > 0.04)
            {
                double shiftBins = shiftPt / BinWidth;
                int n = Heights.Length;

                if (shiftBins < 0)
                {
                    double edgeH = Math.Max(Heights[0], Heights[Math.Min(1, n - 1)]);
                    double spilled = AdvectArrayLeft(Heights, -shiftBins);
                    AdvectArrayLeft(TargetHeights, -shiftBins);
                    _spillAccumLeft += spilled;
                    EmitTrailingEdgeCascade(ref _spillAccumLeft, XMin, edgeH, -1.0, newVx, newVy, maxEmit, rng, shed);
                }
                else
                {
                    double edgeH = Math.Max(Heights[n - 1], Heights[Math.Max(0, n - 2)]);
                    double spilled = AdvectArrayRight(Heights, shiftBins);
                    AdvectArrayRight(TargetHeights, shiftBins);
                    _spillAccumRight += spilled;
                    EmitTrailingEdgeCascade(ref _spillAccumRight, XMax, edgeH, 1.0, newVx, newVy, maxEmit, rng, shed);
                }
            }

            if (newVy < -85)
            {
                double liftRatio = Math.Min(0.42, (Math.Abs(newVy) - 85) / 800.0);
                int maxSamples = Math.Max(8, maxEmit * 2);
                int step = Math.Max(1, Heights.Length / maxSamples);
                for (int i = 0; i < Heights.Length; i += step)
                {
                    double h = Heights[i];
                    if (h <= 1.2) continue;
                    double lost = h * liftRatio;
                    Heights[i] = Math.Max(0, h - lost);
                    TargetHeights[i] = Math.Min(TargetHeights[i], Heights[i]);
                    shed.Add(new ShedSnowParticle(
                        WorldX(i) + (rng.NextDouble() * 6 - 3),
                        oldY + h * (0.45 + rng.NextDouble() * 0.50),
                        newVx * 0.15 + (rng.NextDouble() * 56 - 28),
                        rng.NextDouble() * 53 - 35,
                        Math.Min(6.2, Math.Max(2.2, lost * 0.72 + 1.4))
                    ));
                }
            }

            double accel = Math.Sqrt(Ax * Ax + Ay * Ay);
            if (accel > 3200)
            {
                double shakeRatio = Math.Min(0.32, (accel - 3200) / 11000.0);
                int step = Math.Max(1, Heights.Length / 18);
                for (int i = 0; i < Heights.Length; i += step)
                {
                    double h = Heights[i];
                    if (h <= 1.6) continue;
                    double lost = h * shakeRatio;
                    Heights[i] = Math.Max(0, h - lost);
                    TargetHeights[i] = Math.Min(TargetHeights[i], Heights[i]);
                    shed.Add(new ShedSnowParticle(
                        WorldX(i),
                        Y + h * 0.8,
                        newVx * 0.18 - Ax * 0.012 + (rng.NextDouble() * 130 - 65),
                        25 + rng.NextDouble() * 95,
                        Math.Min(6.0, Math.Max(2.2, lost * 0.75 + 1.2))
                    ));
                }
            }
        }

        return shed;
    }

    private static double AdvectArrayLeft(double[] arr, double bins)
    {
        int n = arr.Length;
        if (n < 2 || bins <= 0) return 0;

        double spilled = 0;
        int whole = (int)Math.Floor(bins);
        double frac = bins - whole;

        if (whole > 0)
        {
            int cw = Math.Min(whole, n);
            for (int i = 0; i < cw; i++) spilled += arr[i];
            if (cw < n)
            {
                for (int i = 0; i < n - cw; i++) arr[i] = arr[i + cw];
                for (int i = n - cw; i < n; i++) arr[i] = 0;
            }
            else
            {
                Array.Clear(arr, 0, n);
                return spilled;
            }
        }

        if (frac > 0.0001)
        {
            spilled += arr[0] * frac;
            for (int i = 0; i < n - 1; i++)
                arr[i] = arr[i] * (1.0 - frac) + arr[i + 1] * frac;
            arr[n - 1] *= (1.0 - frac);
        }
        return spilled;
    }

    private static double AdvectArrayRight(double[] arr, double bins)
    {
        int n = arr.Length;
        if (n < 2 || bins <= 0) return 0;

        double spilled = 0;
        int whole = (int)Math.Floor(bins);
        double frac = bins - whole;

        if (whole > 0)
        {
            int cw = Math.Min(whole, n);
            for (int i = n - cw; i < n; i++) spilled += arr[i];
            if (cw < n)
            {
                for (int i = n - 1; i >= cw; i--) arr[i] = arr[i - cw];
                for (int i = 0; i < cw; i++) arr[i] = 0;
            }
            else
            {
                Array.Clear(arr, 0, n);
                return spilled;
            }
        }

        if (frac > 0.0001)
        {
            spilled += arr[n - 1] * frac;
            for (int i = n - 1; i >= 1; i--)
                arr[i] = arr[i] * (1.0 - frac) + arr[i - 1] * frac;
            arr[0] *= (1.0 - frac);
        }
        return spilled;
    }

    private void EmitTrailingEdgeCascade(
        ref double accum,
        double edgeX,
        double edgeHeight,
        double dirOutward,
        double windowVx,
        double windowVy,
        int maxEmit,
        Random rng,
        List<ShedSnowParticle> output)
    {
        const double unitMass = 1.05;
        int emitted = 0;
        while (accum >= unitMass && emitted < maxEmit)
        {
            accum -= unitMass;
            emitted++;
            double px = edgeX + dirOutward * (2.5 + rng.NextDouble() * 8.0);
            double py = Y + rng.NextDouble() * Math.Max(3.5, edgeHeight * 0.95);
            double pvx = windowVx * 0.08 + dirOutward * (14.0 + rng.NextDouble() * 32.0) + (rng.NextDouble() * 24.0 - 12.0);
            double pvy = Math.Min(30.0, windowVy * 0.22) + (rng.NextDouble() * 42.0 - 22.0);
            double size = 2.6 + rng.NextDouble() * 3.0;
            output.Add(new ShedSnowParticle(px, py, pvx, pvy, size));
        }
        double maxAccum = Math.Max(24.0, maxEmit * 2.0);
        if (accum > maxAccum) accum = maxAccum;
    }

    public void UpdateVisibleMask(List<(double Start, double End)> spans)
    {
        for (int i = 0; i < VisibleMask.Length; i++)
        {
            double wx = WorldX(i);
            bool vis = false;
            for (int s = 0; s < spans.Count; s++)
            {
                if (wx >= spans[s].Start && wx <= spans[s].End)
                {
                    vis = true;
                    break;
                }
            }
            VisibleMask[i] = vis;
        }
    }

    public double WorldX(int index) => XMin + index * BinWidth;

    public int BinIndex(double worldX)
    {
        if (worldX < XMin || worldX > XMax) return -1;
        int idx = (int)Math.Round((worldX - XMin) / BinWidth);
        return (idx >= 0 && idx < Heights.Length) ? idx : -1;
    }

    public double HeightAt(double worldX)
    {
        if (worldX < XMin || worldX > XMax || Heights.Length < 2) return 0;
        double exact = (worldX - XMin) / BinWidth;
        int i0 = Math.Clamp((int)Math.Floor(exact), 0, Heights.Length - 1);
        int i1 = Math.Min(Heights.Length - 1, i0 + 1);
        double frac = exact - i0;
        return Heights[i0] * (1.0 - frac) + Heights[i1] * frac;
    }

    public double SurfaceTopY(double worldX) => Y + HeightAt(worldX);

    public bool IsPointInVisibleGlass(Point pt, double margin = 0)
    {
        for (int i = 0; i < VisibleGlassRects.Count; i++)
        {
            var r = VisibleGlassRects[i];
            if (pt.X >= r.X + margin && pt.X <= r.X + r.Width - margin &&
                pt.Y >= r.Y + margin && pt.Y <= r.Y + r.Height - margin)
                return true;
        }
        return false;
    }

    /// <summary>Wide 11-bin organic Gaussian deposit into TargetHeights for buttery-soft snow growth.</summary>
    public bool Deposit(double worldX, double amount, double maxDepth)
    {
        int center = BinIndex(worldX);
        if (center < 0 || !VisibleMask[center]) return false;

        double effectiveCap = Math.Min(maxDepth, TopClearance);
        if (effectiveCap <= 2.0) return false;

        ReadOnlySpan<double> kernel = stackalloc double[] { 0.04, 0.08, 0.14, 0.21, 0.27, 0.30, 0.27, 0.21, 0.14, 0.08, 0.04 };
        int half = kernel.Length / 2;
        bool deposited = false;

        for (int offset = -half; offset <= half; offset++)
        {
            int idx = center + offset;
            if (idx < 0 || idx >= TargetHeights.Length || !VisibleMask[idx]) continue;

            double cap = effectiveCap * _organicBias[idx];
            int edgeDist = Math.Min(idx, TargetHeights.Length - 1 - idx);
            bool isBounded = IsWindow || IsWindowBottom;
            double edgeFactor = isBounded
                ? (edgeDist == 0 ? 0.0 : Math.Sin(Math.Min(1.0, edgeDist / 5.0) * Math.PI * 0.5))
                : 1.0;
            double localCap = cap * edgeFactor;

            double next = Math.Min(localCap, TargetHeights[idx] + amount * kernel[offset + half]);
            if (next > TargetHeights[idx])
            {
                TargetHeights[idx] = next;
                deposited = true;
            }
        }
        return deposited;
    }

    public double Scoop(double worldX, double radius, double strength)
    {
        if (worldX + radius < XMin || worldX - radius > XMax) return 0;
        int startBin = Math.Max(0, (int)Math.Floor((worldX - radius - XMin) / BinWidth));
        int endBin = Math.Min(Heights.Length - 1, (int)Math.Ceiling((worldX + radius - XMin) / BinWidth));
        if (startBin > endBin) return 0;

        double scooped = 0;
        double invR = 1.0 / Math.Max(radius, 1.0);
        for (int i = startBin; i <= endBin; i++)
        {
            double dist = Math.Abs(WorldX(i) - worldX) * invR;
            if (dist >= 1.0) continue;
            double falloff = 1.0 - dist * dist;
            double removeAmt = Math.Min(Heights[i], Heights[i] * strength * falloff + strength * 0.65 * falloff);
            if (removeAmt > 0)
            {
                Heights[i] = Math.Max(0, Heights[i] - removeAmt);
                TargetHeights[i] = Math.Min(TargetHeights[i], Heights[i]);
                scooped += removeAmt;
            }
        }
        return scooped;
    }

    public double AbsorbPath(double fromX, double toX, double contactHalfWidth)
    {
        double lo = Math.Min(fromX, toX);
        double hi = Math.Max(fromX, toX);
        double halfW = Math.Max(4.0, contactHalfWidth * 0.55);
        double coreMin = lo - halfW;
        double coreMax = hi + halfW;
        if (coreMax < XMin || coreMin > XMax) return 0;

        int startBin = Math.Max(0, (int)Math.Floor((coreMin - XMin) / BinWidth));
        int endBin = Math.Min(Heights.Length - 1, (int)Math.Ceiling((coreMax - XMin) / BinWidth));
        if (startBin > endBin) return 0;

        double absorbed = 0;
        for (int i = startBin; i <= endBin; i++)
        {
            double h = Heights[i];
            double th = TargetHeights[i];
            if (h <= 0.01 && th <= 0.01) continue;
            double bx = WorldX(i);
            if (bx >= coreMin && bx <= coreMax)
            {
                absorbed += Math.Max(h, th * 0.85);
                Heights[i] = 0;
                TargetHeights[i] = 0;
            }
        }
        return absorbed;
    }

    public (double SweptMass, List<ShedSnowParticle> Spray) PushSnow(
        double worldX,
        double cursorY,
        double vx,
        double vy,
        double radius,
        double maxDepth,
        Random rng)
    {
        var spray = new List<ShedSnowParticle>();
        if (worldX + radius < XMin || worldX - radius > XMax) return (0, spray);

        double localH = HeightAt(worldX);
        if (localH <= 1.0) return (0, spray);
        if (cursorY < Y - 10 || cursorY > Y + localH + radius * 0.75) return (0, spray);

        double speed = Math.Sqrt(vx * vx + vy * vy);
        if (speed <= 28) return (0, spray);

        int startBin = Math.Max(0, (int)Math.Floor((worldX - radius - XMin) / BinWidth));
        int endBin = Math.Min(Heights.Length - 1, (int)Math.Ceiling((worldX + radius - XMin) / BinWidth));
        if (startBin > endBin) return (0, spray);

        int dir = vx >= 0 ? 1 : -1;
        double pushFactor = Math.Min(0.55, speed / 950.0);
        double effectiveCap = Math.Min(maxDepth * 1.25, TopClearance);
        double sweptMass = 0;

        for (int i = startBin; i <= endBin; i++)
        {
            double h = Heights[i];
            if (h <= 0.6) continue;

            double bx = WorldX(i);
            double normDist = Math.Abs(bx - worldX) / Math.Max(radius, 1.0);
            if (normDist >= 1.0) continue;

            double desiredFloor = Math.Max(0, (cursorY - Y) - radius * 0.35);
            double available = Math.Max(0, h - desiredFloor);
            if (available <= 0.25) continue;

            double falloff = Math.Cos(normDist * Math.PI * 0.5);
            double moved = Math.Min(available, available * pushFactor * falloff + 0.55 * falloff);
            Heights[i] -= moved;
            TargetHeights[i] = Math.Min(TargetHeights[i], Heights[i]);
            sweptMass += moved;

            int targetIdx = i + dir * Math.Max(2, (int)(radius / (BinWidth * 1.6)));
            if (targetIdx >= 0 && targetIdx < Heights.Length && VisibleMask[targetIdx])
            {
                double added = Math.Min(effectiveCap, Heights[targetIdx] + moved * 0.62);
                Heights[targetIdx] = added;
                TargetHeights[targetIdx] = Math.Max(TargetHeights[targetIdx], added);
            }

            if (moved > 0.75 && spray.Count < 8 && rng.NextDouble() < 0.45)
            {
                double svx = vx * (0.22 + rng.NextDouble() * 0.30) + (rng.NextDouble() * 70 - 35);
                double svy = Math.Max(30, Math.Abs(vx) * (0.14 + rng.NextDouble() * 0.20) + Math.Max(0, vy * 0.3) + (20 + rng.NextDouble() * 45));
                spray.Add(new ShedSnowParticle(bx, Y + Heights[i] + 2, svx, svy, 2.0 + rng.NextDouble() * 2.6));
            }
        }

        return (sweptMass, spray);
    }

    public void Relax(double dt)
    {
        int n = Heights.Length;
        if (n < 3) return;

        // 1. Soft organic swell toward TargetHeights
        double swellAlpha = Math.Min(1.0, dt * 3.4);
        for (int i = 0; i < n; i++)
        {
            if (TargetHeights[i] > Heights[i])
                Heights[i] += (TargetHeights[i] - Heights[i]) * swellAlpha;
            else
                TargetHeights[i] = Heights[i];
        }

        // 2. Smooth angle-of-repose relaxation
        const double maxSlope = 1.9;
        double rate = Math.Min(0.35, dt * 9.0);
        for (int i = 0; i < n - 1; i++)
        {
            double diff = TargetHeights[i] - TargetHeights[i + 1];
            if (Math.Abs(diff) > maxSlope)
            {
                double excess = (Math.Abs(diff) - maxSlope) * rate * 0.5;
                if (diff > 0)
                {
                    TargetHeights[i] -= excess;
                    Heights[i] = Math.Max(0, Heights[i] - excess * 0.6);
                    if (VisibleMask[i + 1]) TargetHeights[i + 1] += excess * 0.96;
                }
                else
                {
                    TargetHeights[i + 1] -= excess;
                    Heights[i + 1] = Math.Max(0, Heights[i + 1] - excess * 0.6);
                    if (VisibleMask[i]) TargetHeights[i] += excess * 0.96;
                }
            }
        }

        // 3. Silky pillow diffusion
        if (n >= 5)
        {
            double smoothAlpha = Math.Min(0.22, dt * 4.5);
            double prevH = Heights[0];
            double prevT = TargetHeights[0];
            for (int i = 1; i < n - 1; i++)
            {
                double currH = Heights[i];
                double avgH = (prevH + currH * 2.0 + Heights[i + 1]) * 0.25;
                Heights[i] = currH + (avgH - currH) * smoothAlpha;
                prevH = currH;

                double currT = TargetHeights[i];
                double avgT = (prevT + currT * 2.0 + TargetHeights[i + 1]) * 0.25;
                TargetHeights[i] = currT + (avgT - currT) * smoothAlpha;
                prevT = currT;
            }
        }

        if ((IsWindow || IsWindowBottom) && Math.Abs(SnowSlipVel) < 8 && Math.Abs(Vx) < 20)
        {
            double edgeDecay = Math.Pow(0.28, dt);
            Heights[0] *= edgeDecay;
            Heights[n - 1] *= edgeDecay;
            TargetHeights[0] *= edgeDecay;
            TargetHeights[n - 1] *= edgeDecay;
            if (n >= 5)
            {
                double edgeEase = Math.Min(1.0, dt * 8.0);
                double leftCap = Heights[2] * 0.62;
                if (Heights[1] > leftCap)
                {
                    Heights[1] += (leftCap - Heights[1]) * edgeEase;
                    TargetHeights[1] = Math.Min(TargetHeights[1], Heights[1]);
                }
                double rightCap = Heights[n - 3] * 0.62;
                if (Heights[n - 2] > rightCap)
                {
                    Heights[n - 2] += (rightCap - Heights[n - 2]) * edgeEase;
                    TargetHeights[n - 2] = Math.Min(TargetHeights[n - 2], Heights[n - 2]);
                }
            }
        }
    }

    public List<ShedSnowParticle> StepBottomEdgeOverflow(double dt, double wind, Random rng)
    {
        var drips = new List<ShedSnowParticle>();
        if (!IsWindowBottom || Heights.Length < 8 || !HasVisibleSnow) return drips;

        int n = Heights.Length;
        int edgeZone = Math.Min(7, n / 3);
        const double holdDepth = 1.9;
        double baseFlow = Math.Min(0.55, dt * 2.15);
        double leftWindBoost = 1.0 + Math.Max(0, -wind) * 0.75;
        double rightWindBoost = 1.0 + Math.Max(0, wind) * 0.75;

        if (VisibleMask[1])
        {
            double carry = 0;
            for (int i = edgeZone; i >= 1; i--)
            {
                double h = Heights[i];
                double excess = Math.Max(0, h - holdDepth);
                double creep = (excess + Math.Min(h, holdDepth) * 0.16) * baseFlow * leftWindBoost;
                double moved = Math.Min(h, creep);
                Heights[i] = Math.Max(0, h - moved) + carry;
                TargetHeights[i] = Math.Max(0, TargetHeights[i] - moved * 0.92) + carry;
                carry = moved;
            }
            if (Heights[0] > 0)
            {
                carry += Heights[0];
                Heights[0] = 0;
                TargetHeights[0] = 0;
            }
            _bottomEdgeSpillLeft = Math.Min(10.0, _bottomEdgeSpillLeft + carry);
        }

        if (VisibleMask[n - 2])
        {
            double carry = 0;
            for (int i = n - 1 - edgeZone; i <= n - 2; i++)
            {
                double h = Heights[i];
                double excess = Math.Max(0, h - holdDepth);
                double creep = (excess + Math.Min(h, holdDepth) * 0.16) * baseFlow * rightWindBoost;
                double moved = Math.Min(h, creep);
                Heights[i] = Math.Max(0, h - moved) + carry;
                TargetHeights[i] = Math.Max(0, TargetHeights[i] - moved * 0.92) + carry;
                carry = moved;
            }
            if (Heights[n - 1] > 0)
            {
                carry += Heights[n - 1];
                Heights[n - 1] = 0;
                TargetHeights[n - 1] = 0;
            }
            _bottomEdgeSpillRight = Math.Min(10.0, _bottomEdgeSpillRight + carry);
        }

        const double unitMass = 0.52;
        int emittedL = 0;
        while (_bottomEdgeSpillLeft >= unitMass && emittedL < 3)
        {
            _bottomEdgeSpillLeft -= unitMass;
            emittedL++;
            drips.Add(new ShedSnowParticle(
                XMin - (0.5 + rng.NextDouble() * 5.0),
                Y + (rng.NextDouble() * 4.0 - 0.5),
                -(12.0 + rng.NextDouble() * 24.0) + wind * 18.0,
                rng.NextDouble() * 24.0 - 14.0,
                2.0 + rng.NextDouble() * 2.0
            ));
        }

        int emittedR = 0;
        while (_bottomEdgeSpillRight >= unitMass && emittedR < 3)
        {
            _bottomEdgeSpillRight -= unitMass;
            emittedR++;
            drips.Add(new ShedSnowParticle(
                XMax + (0.5 + rng.NextDouble() * 5.0),
                Y + (rng.NextDouble() * 4.0 - 0.5),
                (12.0 + rng.NextDouble() * 24.0) + wind * 18.0,
                rng.NextDouble() * 24.0 - 14.0,
                2.0 + rng.NextDouble() * 2.0
            ));
        }

        return drips;
    }

    public void Melt(double rate, double dt)
    {
        double delta = rate * dt;
        for (int i = 0; i < Heights.Length; i++)
        {
            if (Heights[i] > 0) Heights[i] = Math.Max(0, Heights[i] - delta);
            if (TargetHeights[i] > 0) TargetHeights[i] = Math.Max(0, TargetHeights[i] - delta);
        }
    }

    public void ClearWater() => Wetness = 0;

    public void Clear()
    {
        Array.Clear(Heights, 0, Heights.Length);
        Array.Clear(TargetHeights, 0, TargetHeights.Length);
        ClearWater();
    }

    public bool HasVisibleSnow
    {
        get
        {
            for (int i = 0; i < Heights.Length; i++)
                if (Heights[i] > 0.15) return true;
            return false;
        }
    }
}
