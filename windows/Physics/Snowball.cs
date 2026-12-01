using System;
using System.Windows;
using SnowDesk.SystemNative;

namespace SnowDesk.Physics;

public readonly record struct SnowballSpeckle(double Angle, double DistFactor, double SizeFactor, bool IsHighlight);

public sealed class Snowball
{
    public const double MinRadius = 9.0;
    public const double MaxRadius = 35.0;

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
    public double MergeCooldown { get; set; } = 0.25;

    public SnowballSpeckle[] Speckles { get; }

    public Snowball(double x, double y, double radius, double vx, double vy, Random rng)
    {
        X = x;
        Y = y;
        Radius = Math.Clamp(radius, MinRadius, MaxRadius);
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

    public bool Contains(Point point, double extraMargin = 8.0)
    {
        double dx = point.X - X;
        double dy = point.Y - Y;
        double hr = Radius + extraMargin;
        return dx * dx + dy * dy <= hr * hr;
    }

    public void Grow(double mass)
    {
        if (mass <= 0 || Radius >= MaxRadius) return;
        double area = Math.PI * Radius * Radius + mass * 16.5;
        Radius = Math.Min(MaxRadius, Math.Sqrt(area / Math.PI));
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
    }
}
