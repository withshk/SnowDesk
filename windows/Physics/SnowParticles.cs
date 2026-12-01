using System;

namespace SnowDesk.Physics;

public struct Snowflake
{
    public double X;
    public double Y;
    public double Vx;
    public double Vy;
    public double Radius;
    public double Depth;
    public double SwayPhase;
    public double SwaySpeed;
    public double SwayAmp;
    public int SpriteIndex;
    public double Opacity;

    public static Snowflake Spawn(double screenWidth, double spawnY, double wind, Random rng)
    {
        double depth = 0.15 + rng.NextDouble() * 0.85;
        double radius = 1.6 + depth * 4.2 + (rng.NextDouble() * 0.8 - 0.3);
        double fallSpeed = -(26.0 + depth * 58.0 + (rng.NextDouble() * 16.0 - 6.0));
        double extraMargin = Math.Abs(wind) * 260.0;
        double x = -extraMargin + rng.NextDouble() * (screenWidth + extraMargin * 2.0);

        int spriteIndex = depth < 0.38 ? 0 : (depth < 0.72 ? 1 : 2);

        return new Snowflake
        {
            X = x,
            Y = spawnY,
            Vx = wind * (25.0 + depth * 75.0),
            Vy = fallSpeed,
            Radius = Math.Max(1.4, radius),
            Depth = depth,
            SwayPhase = rng.NextDouble() * Math.PI * 2.0,
            SwaySpeed = 1.2 + rng.NextDouble() * 1.6,
            SwayAmp = (10.0 + rng.NextDouble() * 18.0) * (0.5 + depth * 0.6),
            SpriteIndex = spriteIndex,
            Opacity = 0.42 + depth * 0.56
        };
    }
}

public struct BurstParticle
{
    public double X;
    public double Y;
    public double Vx;
    public double Vy;
    public double Radius;
    public double Life;
    public double MaxLife;
    public bool CanDeposit;

    public double Alpha
    {
        get
        {
            double ratio = Life / Math.Max(MaxLife, 0.01);
            return Math.Clamp(ratio * 4.0, 0.0, 1.0);
        }
    }
}

public struct SparkleParticle
{
    public double X;
    public double Y;
    public double Vx;
    public double Vy;
    public double Size;
    public double Life;
    public double MaxLife;
    public double Rotation;
    public bool HueWarm;
}

public enum AccessoryKind
{
    Hat,
    Carrot
}

public struct FallingAccessory
{
    public AccessoryKind Kind;
    public HatStyle HatStyle;
    public double X;
    public double Y;
    public double Vx;
    public double Vy;
    public double Angle;
    public double AngularVel;
    public double Scale;
    public double Life;
    public double MaxLife;
}

public readonly record struct ShedSnowParticle(double X, double Y, double Vx, double Vy, double Size);
