using System;
using System.Collections.Generic;
using System.Linq;
using System.Windows;
using SnowDesk.SystemNative;

namespace SnowDesk.Physics;

public enum HatStyle
{
    Beanie = 0,
    TopHat = 1,
    Earmuffs = 2,
    SantaHat = 3,
    None = 4
}

public enum ScarfPalette
{
    Crimson = 0,
    PineGreen = 1,
    WarmMustard = 2,
    NordicBlue = 3,
    BerryPlum = 4
}

public enum SnowmanExpression
{
    Happy = 0,
    Wink = 1,
    Cozy = 2,
    Surprised = 3
}

public readonly record struct SnowmanTier(double Radius, double CenterOffsetY);

public sealed class Snowman
{
    public Guid Id { get; } = Guid.NewGuid();
    public double X { get; set; }
    public double Y { get; set; }
    public double Vx { get; set; }
    public double Vy { get; set; }

    public List<SnowmanTier> Tiers { get; private set; }
    public SurfaceID? AttachedSurfaceId { get; set; }
    public bool IsGrounded { get; set; }
    public bool IsGrabbed { get; set; }

    public HatStyle HatStyle { get; set; }
    public ScarfPalette ScarfPalette { get; set; }
    public SnowmanExpression Expression { get; set; }
    public bool FacingRight { get; }

    public double PopScale { get; set; } = 0.28;
    public double PopScaleVel { get; set; } = 7.5;
    public double WobbleAngle { get; set; }
    public double WobbleVel { get; set; }
    public double ScarfSwayPhase { get; private set; }
    public double Stability { get; set; } = 1.0;

    public int TierCount => Tiers.Count;
    public double BottomRadius => Tiers.Count > 0 ? Tiers[0].Radius : 20.0;
    public SnowmanTier HeadTier => Tiers.Count > 0 ? Tiers[^1] : new SnowmanTier(14, 34);
    public double TotalHeight => Tiers.Count > 0 ? Tiers[^1].CenterOffsetY + Tiers[^1].Radius : 40.0;

    public double NeckY
    {
        get
        {
            if (Tiers.Count < 2) return Y + BottomRadius * 1.4;
            var head = Tiers[^1];
            var below = Tiers[^2];
            double offset = (below.CenterOffsetY + below.Radius * 0.72 + (head.CenterOffsetY - head.Radius * 0.72)) * 0.5;
            return Y + offset;
        }
    }

    public Snowman(double x, double y, IEnumerable<double> tierRadii, SurfaceID? attachedSurfaceId, Random rng)
    {
        X = x;
        Y = y;
        AttachedSurfaceId = attachedSurfaceId;
        Tiers = LayoutTiers(tierRadii);

        HatStyle[] defaultHats = { HatStyle.Beanie, HatStyle.TopHat, HatStyle.Earmuffs, HatStyle.SantaHat };
        HatStyle = defaultHats[rng.Next(defaultHats.Length)];
        ScarfPalette = (ScarfPalette)rng.Next(5);
        SnowmanExpression[] defaultExpr = { SnowmanExpression.Happy, SnowmanExpression.Happy, SnowmanExpression.Wink, SnowmanExpression.Cozy };
        Expression = defaultExpr[rng.Next(defaultExpr.Length)];
        FacingRight = rng.Next(2) == 0;
        ScarfSwayPhase = rng.NextDouble() * Math.PI * 2.0;
    }

    public static List<SnowmanTier> LayoutTiers(IEnumerable<double> radii)
    {
        var sorted = radii.OrderByDescending(r => r).ToList();
        var result = new List<SnowmanTier>(sorted.Count);
        double cursorY = 0;

        for (int i = 0; i < sorted.Count; i++)
        {
            double r = sorted[i];
            if (i > 0)
            {
                double prevR = result[i - 1].Radius;
                r = Math.Min(r, prevR * 0.86);
                r = Math.Max(r, prevR * 0.52);
                r = Math.Max(9.5, r);
            }
            if (i == 0)
                cursorY = r * 0.92;
            else
                cursorY += (result[i - 1].Radius + r) * 0.76;

            result.Add(new SnowmanTier(r, cursorY));
        }
        return result;
    }

    public void AddThirdTier(double headRadius, Random rng)
    {
        if (Tiers.Count != 2) return;
        var radii = Tiers.Select(t => t.Radius).Append(headRadius);
        Tiers = LayoutTiers(radii);
        PopScale = 0.84;
        PopScaleVel = 4.2;
        WobbleVel += rng.NextDouble() * 4.4 - 2.2;
    }

    public void CycleAppearance(Random rng)
    {
        HatStyle = (HatStyle)(((int)HatStyle + 1) % 5);
        ScarfPalette = (ScarfPalette)(((int)ScarfPalette + 1) % 5);
        Expression = (SnowmanExpression)(((int)Expression + 1) % 4);
        PopScale = 0.90;
        PopScaleVel = 3.2;
        WobbleVel += rng.NextDouble() * 4.0 - 2.0;
    }

    public Point TopSnapPoint()
    {
        var head = HeadTier;
        return new Point(X, Y + head.CenterOffsetY + head.Radius * 0.82);
    }

    public bool Contains(Point point, double extraMargin = 8.0)
    {
        foreach (var tier in Tiers)
        {
            double cx = X + Math.Sin(WobbleAngle) * tier.CenterOffsetY;
            double cy = Y + Math.Cos(WobbleAngle) * tier.CenterOffsetY;
            double dx = point.X - cx;
            double dy = point.Y - cy;
            double hr = tier.Radius + extraMargin;
            if (dx * dx + dy * dy <= hr * hr) return true;
        }
        return false;
    }

    public void UpdateAnimation(double dt, double wind)
    {
        double popForce = (1.0 - PopScale) * 210.0 - PopScaleVel * 14.5;
        PopScaleVel += popForce * dt;
        PopScale += PopScaleVel * dt;

        double windLean = wind * 0.035;
        double wobForce = (windLean - WobbleAngle) * 110.0 - WobbleVel * 7.5;
        WobbleVel += wobForce * dt;
        WobbleAngle += WobbleVel * dt;

        Stability = Math.Min(1.0, Stability + dt * 0.25);
        ScarfSwayPhase += dt * (2.2 + Math.Abs(wind) * 2.8);
    }

    public static (byte R, byte G, byte B) PrimaryColor(ScarfPalette p) => p switch
    {
        ScarfPalette.Crimson => (214, 59, 66),
        ScarfPalette.PineGreen => (46, 138, 92),
        ScarfPalette.WarmMustard => (224, 166, 48),
        ScarfPalette.NordicBlue => (61, 128, 199),
        ScarfPalette.BerryPlum => (148, 64, 133),
        _ => (214, 59, 66)
    };

    public static (byte R, byte G, byte B) StripeColor(ScarfPalette p) => p switch
    {
        ScarfPalette.Crimson => (250, 240, 224),
        ScarfPalette.PineGreen => (240, 219, 168),
        ScarfPalette.WarmMustard => (250, 245, 230),
        ScarfPalette.NordicBlue => (230, 245, 255),
        ScarfPalette.BerryPlum => (247, 224, 235),
        _ => (250, 240, 224)
    };
}
