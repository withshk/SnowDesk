using System;
using System.Collections.Generic;
using System.Windows;
using SnowDesk.SystemNative;

namespace SnowDesk.Physics;

/// <summary>
/// 1D heightfield snow surface (screen bottom, Taskbar, or an open application window top edge)
/// with angle-of-repose relaxation, lateral cursor pushing, and natural inertial trailing-edge snow cascade.
/// </summary>
public sealed class SnowSurface
{
    public const double BinWidth = 5.0;

    public SurfaceID Id { get; }
    public bool IsWindow { get; }

    public double XMin { get; private set; }
    public double XMax { get; private set; }
    public double Y { get; private set; }
    public Rect Rect { get; private set; }
    public double TopClearance { get; private set; }

    public double Vx { get; private set; }
    public double Vy { get; private set; }
    public double Ax { get; private set; }
    public double Ay { get; private set; }

    public double SnowSlipVel { get; private set; }
    private double _spillAccumLeft;
    private double _spillAccumRight;

    public double[] Heights { get; private set; }
    public bool[] VisibleMask { get; private set; }
    private double[] _organicBias;

    public int BinCount => Heights.Length;

    public SnowSurface(TrackedLedge ledge)
    {
        Id = ledge.Id;
        IsWindow = ledge.IsWindow;
        XMin = ledge.XMin;
        XMax = ledge.XMax;
        Y = ledge.Y;
        Rect = ledge.Rect;
        TopClearance = ledge.TopClearance;

        int count = Math.Max(4, (int)Math.Ceiling((ledge.XMax - ledge.XMin) / BinWidth) + 1);
        Heights = new double[count];
        VisibleMask = new bool[count];
        _organicBias = BuildOrganicBias(count);
        UpdateVisibleMask(ledge.VisibleSpans);
    }

    private static double[] BuildOrganicBias(int count)
    {
        var arr = new double[count];
        for (int i = 0; i < count; i++)
        {
            double t = i * 0.23;
            arr[i] = 0.88 + 0.12 * Math.Sin(t) + 0.06 * Math.Cos(t * 2.17);
        }
        return arr;
    }

    public List<ShedSnowParticle> Sync(TrackedLedge ledge, double dt, double maxDepth, Random rng)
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

        int targetCount = Math.Max(4, (int)Math.Ceiling(newWidth / BinWidth) + 1);
        if (targetCount != Heights.Length)
        {
            var resized = new double[targetCount];
            Array.Copy(Heights, resized, Math.Min(Heights.Length, targetCount));
            Heights = resized;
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
                if (Heights[i] < 0.2) Heights[i] = 0;
            }
            else if (Heights[i] > effectiveCap)
            {
                Heights[i] = effectiveCap;
            }
        }

        // Inertial sliding & trailing-edge cascade when dragging a window
        if (IsWindow && Heights.Length >= 4)
        {
            const double staticGripSpeed = 28.0;
            double absNewVx = Math.Abs(newVx);

            if (absNewVx > staticGripSpeed)
            {
                double sign = newVx >= 0 ? 1.0 : -1.0;
                double targetSlip = -sign * (absNewVx - staticGripSpeed) * 0.72;
                SnowSlipVel += (targetSlip - SnowSlipVel) * Math.Min(1.0, safeDt * 14.0);
            }
            else
            {
                if (Math.Abs(instAx) > 1200)
                    SnowSlipVel -= instAx * safeDt * 0.18;
                SnowSlipVel *= Math.Pow(0.015, safeDt);
                if (Math.Abs(SnowSlipVel) < 4.0) SnowSlipVel = 0;
            }
            SnowSlipVel = Math.Clamp(SnowSlipVel, -1400, 1400);

            double shiftPt = SnowSlipVel * safeDt;
            if (Math.Abs(shiftPt) > 0.08)
            {
                double shiftBins = shiftPt / BinWidth;
                int n = Heights.Length;

                if (shiftBins < 0)
                {
                    double edgeH = Math.Max(Heights[0], Heights[Math.Min(1, n - 1)]);
                    double spilled = AdvectLeft(-shiftBins);
                    _spillAccumLeft += spilled;
                    EmitTrailingEdgeCascade(ref _spillAccumLeft, XMin, edgeH, -1.0, newVx, newVy, rng, shed);
                }
                else
                {
                    double edgeH = Math.Max(Heights[n - 1], Heights[Math.Max(0, n - 2)]);
                    double spilled = AdvectRight(shiftBins);
                    _spillAccumRight += spilled;
                    EmitTrailingEdgeCascade(ref _spillAccumRight, XMax, edgeH, 1.0, newVx, newVy, rng, shed);
                }
            }

            // Downward drag lifts snow behind into falling particles
            if (newVy < -110)
            {
                double liftRatio = Math.Min(0.42, (Math.Abs(newVy) - 110) / 850.0);
                int step = Math.Max(1, Heights.Length / 26);
                for (int i = 0; i < Heights.Length; i += step)
                {
                    double h = Heights[i];
                    if (h <= 1.2) continue;
                    double lost = h * liftRatio;
                    Heights[i] = Math.Max(0, h - lost);
                    shed.Add(new ShedSnowParticle(
                        WorldX(i) + (rng.NextDouble() * 6 - 3),
                        oldY + h * (0.45 + rng.NextDouble() * 0.50),
                        newVx * 0.15 + (rng.NextDouble() * 56 - 28),
                        rng.NextDouble() * 53 - 35,
                        Math.Min(6.2, Math.Max(2.2, lost * 0.72 + 1.4))
                    ));
                }
            }

            // Rapid shaking scatters wisps upward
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

    private double AdvectLeft(double bins)
    {
        int n = Heights.Length;
        if (n < 2 || bins <= 0) return 0;

        double spilled = 0;
        int whole = (int)Math.Floor(bins);
        double frac = bins - whole;

        if (whole > 0)
        {
            int cw = Math.Min(whole, n);
            for (int i = 0; i < cw; i++) spilled += Heights[i];
            if (cw < n)
            {
                for (int i = 0; i < n - cw; i++) Heights[i] = Heights[i + cw];
                for (int i = n - cw; i < n; i++) Heights[i] = 0;
            }
            else
            {
                Array.Clear(Heights, 0, n);
                return spilled;
            }
        }

        if (frac > 0.0001)
        {
            spilled += Heights[0] * frac;
            for (int i = 0; i < n - 1; i++)
                Heights[i] = Heights[i] * (1.0 - frac) + Heights[i + 1] * frac;
            Heights[n - 1] *= (1.0 - frac);
        }
        return spilled;
    }

    private double AdvectRight(double bins)
    {
        int n = Heights.Length;
        if (n < 2 || bins <= 0) return 0;

        double spilled = 0;
        int whole = (int)Math.Floor(bins);
        double frac = bins - whole;

        if (whole > 0)
        {
            int cw = Math.Min(whole, n);
            for (int i = n - cw; i < n; i++) spilled += Heights[i];
            if (cw < n)
            {
                for (int i = n - 1; i >= cw; i--) Heights[i] = Heights[i - cw];
                for (int i = 0; i < cw; i++) Heights[i] = 0;
            }
            else
            {
                Array.Clear(Heights, 0, n);
                return spilled;
            }
        }

        if (frac > 0.0001)
        {
            spilled += Heights[n - 1] * frac;
            for (int i = n - 1; i >= 1; i--)
                Heights[i] = Heights[i] * (1.0 - frac) + Heights[i - 1] * frac;
            Heights[0] *= (1.0 - frac);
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
        Random rng,
        List<ShedSnowParticle> output)
    {
        const double unitMass = 1.05;
        int emitted = 0;
        while (accum >= unitMass && emitted < 12)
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
        if (accum > 24.0) accum = 24.0;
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

    public bool Deposit(double worldX, double amount, double maxDepth)
    {
        int center = BinIndex(worldX);
        if (center < 0 || !VisibleMask[center]) return false;

        double effectiveCap = Math.Min(maxDepth, TopClearance);
        if (effectiveCap <= 2.0) return false;

        ReadOnlySpan<double> kernel = stackalloc double[] { 0.14, 0.28, 0.46, 0.28, 0.14 };
        int half = 2;
        bool deposited = false;

        for (int offset = -half; offset <= half; offset++)
        {
            int idx = center + offset;
            if (idx < 0 || idx >= Heights.Length || !VisibleMask[idx]) continue;

            double cap = effectiveCap * _organicBias[idx];
            int edgeDist = Math.Min(idx, Heights.Length - 1 - idx);
            double edgeFactor = IsWindow ? Math.Min(1.0, (edgeDist + 1) / 5.0) : 1.0;
            double localCap = cap * edgeFactor;

            double next = Math.Min(localCap, Heights[idx] + amount * kernel[offset + half]);
            if (next > Heights[idx])
            {
                Heights[idx] = next;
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
                scooped += removeAmt;
            }
        }
        return scooped;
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
        if (localH <= 1.2) return (0, spray);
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
            if (h <= 0.8) continue;

            double bx = WorldX(i);
            double normDist = Math.Abs(bx - worldX) / Math.Max(radius, 1.0);
            if (normDist >= 1.0) continue;

            double desiredFloor = Math.Max(0, (cursorY - Y) - radius * 0.35);
            double available = Math.Max(0, h - desiredFloor);
            if (available <= 0.3) continue;

            double falloff = Math.Cos(normDist * Math.PI * 0.5);
            double moved = Math.Min(available, available * pushFactor * falloff + 0.55 * falloff);
            Heights[i] -= moved;
            sweptMass += moved;

            int targetIdx = i + dir * Math.Max(2, (int)(radius / (BinWidth * 1.6)));
            if (targetIdx >= 0 && targetIdx < Heights.Length && VisibleMask[targetIdx])
            {
                Heights[targetIdx] = Math.Min(effectiveCap, Heights[targetIdx] + moved * 0.62);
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
        if (Heights.Length < 3) return;
        const double maxSlope = 2.4;
        double rate = Math.Min(0.32, dt * 8.5);

        for (int i = 0; i < Heights.Length - 1; i++)
        {
            double diff = Heights[i] - Heights[i + 1];
            if (Math.Abs(diff) > maxSlope)
            {
                double excess = (Math.Abs(diff) - maxSlope) * rate * 0.5;
                if (diff > 0)
                {
                    Heights[i] -= excess;
                    if (VisibleMask[i + 1]) Heights[i + 1] += excess * 0.96;
                }
                else
                {
                    Heights[i + 1] -= excess;
                    if (VisibleMask[i]) Heights[i] += excess * 0.96;
                }
            }
        }

        if (Heights.Length >= 5)
        {
            double smoothAlpha = Math.Min(0.12, dt * 2.2);
            double prev = Heights[0];
            for (int i = 1; i < Heights.Length - 1; i++)
            {
                double curr = Heights[i];
                double avg = (prev + curr * 2.0 + Heights[i + 1]) * 0.25;
                Heights[i] = curr + (avg - curr) * smoothAlpha;
                prev = curr;
            }
        }

        if (IsWindow && Math.Abs(SnowSlipVel) < 12)
        {
            Heights[0] *= 0.92;
            Heights[Heights.Length - 1] *= 0.92;
        }
    }

    public void Melt(double rate, double dt)
    {
        double delta = rate * dt;
        for (int i = 0; i < Heights.Length; i++)
        {
            if (Heights[i] > 0) Heights[i] = Math.Max(0, Heights[i] - delta);
        }
    }

    public void Clear() => Array.Clear(Heights, 0, Heights.Length);

    public bool HasVisibleSnow
    {
        get
        {
            for (int i = 0; i < Heights.Length; i++)
                if (Heights[i] > 0.6) return true;
            return false;
        }
    }
}
