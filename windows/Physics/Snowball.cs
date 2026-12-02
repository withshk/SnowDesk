using System;
using System.Windows;
using SnowDesk.SystemNative;

namespace SnowDesk.Physics;

public readonly record struct SnowballSpeckle(double Angle, double DistFactor, double SizeFactor, bool IsHighlight);

public sealed class Snowball
{
    public const double MinRadius = 6.0;

    public Guid Id { get; } = Guid.NewGuid();
    public double X { get; set; }
    public double Y { get; set; }
    public double Vx { get; set; }
    public double Vy { get; set; }
    public double Radius { get; set; }
    public double Rotation { get; set; }

    public SurfaceID? AttachedSurfaceId { get; set; }
    public bool IsGrounded { get; set; }
    public bool IsGrabbed { get; set; }

    public double SquashY { get; private set; } = 1.0;
    private double _squashVel;
    public double SpawnScale { get; set; } = 1.0;
    public double MergeCooldown { get; set; } = 0.25;

    public SnowballSpeckle[] Speckles { get; }

    public Snowball(double x, double y, double radius, double vx, double vy, Random rng)
    {
        X = x;
        Y = y;
        Radius = Math.Max(MinRadius, radius);
        Vx = vx;
        Vy = vy;

        Speckles = new SnowballSpeckle[5];
        for (int i = 0; i < 5; i++)
        {
            Speckles[i] = new SnowballSpeckle(
                i * 1.28 + (rng.NextDouble() * 0.6 - 0.3),
                0.22 + rng.NextDouble() * 0.42,
                0.09 + rng.NextDouble() * 0.07,
                i % 2 == 0
            );
        }
    }

    public bool Contains(Point point, double extraMargin = 14.0)
    {
        double dx = point.X - X;
        double dy = point.Y - Y;
        double hr = Math.Max(Radius + extraMargin, 24.0);
        return dx * dx + dy * dy <= hr * hr;
    }

    public void Grow(double mass)
    {
        if (mass <= 0) return;
        // Realistic 3D sphere volume conservation (V ∝ r^3) calibrated for 100% path snow absorption
        double vol = Radius * Radius * Radius + mass * 26.0;
        Radius = Math.Cbrt(vol);
    }

    public void TriggerSquash(double amount)
    {
        SquashY = Math.Clamp(1.0 - amount, 0.76, 1.18);
        _squashVel = 0;
    }

    public void UpdateSquash(double dt)
    {
        double force = (1.0 - SquashY) * 190.0 - _squashVel * 14.0;
        _squashVel += force * dt;
        SquashY += _squashVel * dt;
        if (SpawnScale < 0.999)
        {
            SpawnScale += (1.0 - SpawnScale) * Math.Min(1.0, dt * 15.0);
            if (SpawnScale > 0.996) SpawnScale = 1.0;
        }
    }
}
