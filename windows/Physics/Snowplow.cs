using System;
using System.Windows;
using SnowDesk.SystemNative;

namespace SnowDesk.Physics;

/// <summary>
/// Draggable unstoppable mini snowplow that bulldozes straight through piled snow, snowballs,
/// snowmen, and off window edges until exiting the screen wall.
/// </summary>
public sealed class Snowplow
{
    public Guid Id { get; } = Guid.NewGuid();

    public double X { get; set; }
    public double Y { get; set; }
    public double Vx { get; set; }
    public double Vy { get; set; }

    public double Width => 46.0;
    public double Height => 26.0;
    public double CruiseSpeed => 92.0;

    public bool FacingRight { get; set; }
    public SurfaceID? AttachedSurfaceId { get; set; }
    public bool IsGrounded { get; set; }
    public bool IsGrabbed { get; set; }

    public double WheelAngle { get; set; }
    public double BeaconPhase { get; set; }
    public double BladeLoad { get; set; }
    public double EngineRumblePhase { get; set; }
    public double SquashY { get; set; } = 1.0;
    public double SquashVel { get; set; }
    public double FadeAlpha { get; set; } = 1.0;

    public Snowplow(double x, double y, bool facingRight, Random rng)
    {
        X = x;
        Y = y;
        FacingRight = facingRight;
        BeaconPhase = rng.NextDouble() * Math.PI * 2.0;
    }

    public double BladeWorldX => X + (FacingRight ? (Width * 0.5 + 7.0) : -(Width * 0.5 + 7.0));

    public bool Contains(Point point, double extraMargin = 10.0)
    {
        double halfW = Width * 0.5 + extraMargin + 6.0;
        return point.X >= X - halfW &&
               point.X <= X + halfW &&
               point.Y >= Y - extraMargin &&
               point.Y <= Y + Height + extraMargin + 6.0;
    }

    public void FlipDirection()
    {
        FacingRight = !FacingRight;
        Vx = FacingRight ? 35.0 : -35.0;
        TriggerSquash(0.10);
    }

    public void TriggerSquash(double amount)
    {
        SquashY = Math.Clamp(1.0 - amount, 0.76, 1.18);
        SquashVel = 0;
    }

    public void UpdateAnimation(double dt)
    {
        BeaconPhase += dt * 7.5;
        EngineRumblePhase += dt * (22.0 + BladeLoad * 18.0);

        const double k = 210.0;
        const double damping = 15.0;
        double force = (1.0 - SquashY) * k - SquashVel * damping;
        SquashVel += force * dt;
        SquashY += SquashVel * dt;
    }
}
