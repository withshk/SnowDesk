using System;
using System.Collections.Generic;
using System.Windows;
using SnowDesk.Models;
using SnowDesk.SystemNative;

namespace SnowDesk.Physics;

public struct Raindrop
{
    public double X;
    public double Y;
    public double Vx;
    public double Vy;
    public double Length;
    public double Thickness;
    public double Depth;
    public double Opacity;

    public static Raindrop Spawn(double screenWidth, double spawnY, double wind, SnowIntensity intensity, Random rng)
    {
        double depth = 0.18 + rng.NextDouble() * 0.82;
        double speedScale = intensity == SnowIntensity.Blizzard ? 1.25 : (intensity == SnowIntensity.Heavy ? 1.12 : 1.0);
        double fallSpeed = -(460.0 + depth * 520.0 + (rng.NextDouble() * 110.0 - 40.0)) * speedScale;
        double windVx = wind * (140.0 + depth * 290.0) + (rng.NextDouble() * 24.0 - 12.0);
        double extraMargin = Math.Abs(wind) * 420.0 + 80.0;
        double x = -extraMargin + rng.NextDouble() * (screenWidth + extraMargin * 2.0);

        return new Raindrop
        {
            X = x,
            Y = spawnY,
            Vx = windVx,
            Vy = fallSpeed,
            Length = (10.0 + depth * 22.0) * speedScale,
            Thickness = 0.75 + depth * 1.15,
            Depth = depth,
            Opacity = 0.22 + depth * 0.56
        };
    }
}

public struct RainSplashDrop
{
    public double X;
    public double Y;
    public double Vx;
    public double Vy;
    public double Radius;
    public double Life;
    public double MaxLife;

    public readonly double Alpha => Math.Clamp(Life / Math.Max(MaxLife, 0.01), 0.0, 1.0);
}

public struct RainRipple
{
    public double X;
    public double Y;
    public double Radius;
    public double MaxRadius;
    public double Life;
    public double MaxLife;

    public readonly double Progress => 1.0 - Math.Clamp(Life / Math.Max(MaxLife, 0.01), 0.0, 1.0);
}

public sealed class LightningBolt
{
    public List<(Point A, Point B)> MainSegments { get; }
    public List<(Point A, Point B)> BranchSegments { get; }
    public double Life { get; set; }
    public double MaxLife { get; }
    public double PeakVeilAlpha { get; }

    public LightningBolt(List<(Point A, Point B)> main, List<(Point A, Point B)> branches, double maxLife, double peakVeilAlpha)
    {
        MainSegments = main;
        BranchSegments = branches;
        Life = maxLife;
        MaxLife = maxLife;
        PeakVeilAlpha = peakVeilAlpha;
    }

    public double Intensity
    {
        get
        {
            double t = 1.0 - Math.Clamp(Life / Math.Max(MaxLife, 0.01), 0.0, 1.0);
            if (t < 0.14) return t / 0.14;
            if (t < 0.26) return 0.45 + 0.55 * (1.0 - (t - 0.14) / 0.12);
            if (t < 0.36) return 0.45 + 0.50 * ((t - 0.26) / 0.10);
            return Math.Max(0.0, 0.95 * (1.0 - (t - 0.36) / 0.64));
        }
    }

    public static LightningBolt Generate(Size bounds, Random rng)
    {
        double startX = bounds.Width * (0.14 + rng.NextDouble() * 0.72);
        double startY = bounds.Height + 10.0;
        double endY = bounds.Height * (0.26 + rng.NextDouble() * 0.32);

        var main = new List<(Point, Point)>();
        var branches = new List<(Point, Point)>();

        int steps = rng.Next(10, 16);
        var cur = new Point(startX, startY);
        double stepY = (startY - endY) / steps;

        for (int i = 0; i < steps; i++)
        {
            var next = new Point(
                cur.X + (rng.NextDouble() * 68.0 - 34.0),
                cur.Y - stepY * (0.82 + rng.NextDouble() * 0.36)
            );
            main.Add((cur, next));

            if (i >= 2 && i <= steps - 3 && rng.NextDouble() < 0.36)
            {
                var bCur = next;
                double bDir = rng.Next(2) == 0 ? 1.0 : -1.0;
                int bSteps = rng.Next(3, 6);
                for (int b = 0; b < bSteps; b++)
                {
                    var bNext = new Point(
                        bCur.X + bDir * (12.0 + rng.NextDouble() * 18.0) + (rng.NextDouble() * 16.0 - 8.0),
                        bCur.Y - stepY * (0.55 + rng.NextDouble() * 0.40)
                    );
                    branches.Add((bCur, bNext));
                    bCur = bNext;
                }
            }
            cur = next;
        }

        return new LightningBolt(main, branches, 0.44, 0.16);
    }
}

public sealed class GlassDroplet
{
    public SurfaceID SurfaceId { get; set; }
    public double LocalX { get; set; }
    public double LocalY { get; set; }
    public double Radius { get; set; }
    public double Vy { get; set; }
    public double WobblePhase { get; set; }
    public double WobbleSpeed { get; set; }
    public List<Point> Trail { get; } = new();
    public double FadeAlpha { get; set; }
    public bool IsFadingOut { get; set; }

    public double StretchY => 1.06 + Math.Min(0.38, Math.Abs(Vy) / 180.0);
}

public struct GlassGlint
{
    public double X;
    public double Y;
    public double Radius;
    public double Life;
    public double MaxLife;

    public readonly double Alpha
    {
        get
        {
            double t = Math.Clamp(Life / Math.Max(MaxLife, 0.01), 0.0, 1.0);
            return Math.Sin(t * Math.PI);
        }
    }
}

public sealed class WipeSweepState
{
    public double Y { get; set; }
    public double PrevY { get; set; }
    public double Speed { get; set; }
}
