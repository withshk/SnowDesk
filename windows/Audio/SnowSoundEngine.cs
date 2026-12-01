using System;
using System.IO;
using System.Windows.Media;
using SnowDesk.Models;
using SnowDesk.Physics;

namespace SnowDesk.Audio;

/// <summary>
/// Pure-C# procedural winter &amp; rain sound synthesizer using WAV generation + WPF MediaPlayer pool
/// (supports polyphonic playback, looping rain ambience, and volume control with zero external NuGet packages).
/// </summary>
public sealed class SnowSoundEngine : ISnowWorldAudio, IDisposable
{
    private const int SampleRate = 44100;
    private readonly SnowPreferences _preferences;
    private readonly MediaPlayer[] _players;
    private readonly MediaPlayer _rainAmbiencePlayer = new();
    private bool _isRainAmbiencePlaying;
    private int _nextPlayer;
    private readonly Random _rng = new();

    private readonly Uri?[] _crunchUris = new Uri?[3];
    private readonly Uri? _whooshUri;
    private readonly Uri? _poofUri;
    private readonly Uri? _chimeUri;
    private readonly Uri? _popUri;
    private readonly Uri? _splashUri;
    private readonly Uri? _thunderUri;
    private readonly Uri? _rainAmbienceUri;

    public SnowSoundEngine(SnowPreferences preferences)
    {
        _preferences = preferences;
        _players = new MediaPlayer[6];
        for (int i = 0; i < _players.Length; i++)
            _players[i] = new MediaPlayer();

        _rainAmbiencePlayer.MediaEnded += (_, _) =>
        {
            if (_isRainAmbiencePlaying)
            {
                try
                {
                    _rainAmbiencePlayer.Position = TimeSpan.Zero;
                    _rainAmbiencePlayer.Play();
                }
                catch { }
            }
        };

        try
        {
            string dir = Path.Combine(Path.GetTempPath(), "SnowDeskAudio");
            Directory.CreateDirectory(dir);

            for (int i = 0; i < 3; i++)
                _crunchUris[i] = WriteWav(Path.Combine(dir, $"crunch_{i}.wav"), GenerateCrunch(i));

            _whooshUri = WriteWav(Path.Combine(dir, "whoosh.wav"), GenerateWhoosh());
            _poofUri = WriteWav(Path.Combine(dir, "poof.wav"), GeneratePoof());
            _chimeUri = WriteWav(Path.Combine(dir, "chime.wav"), GenerateChime());
            _popUri = WriteWav(Path.Combine(dir, "pop.wav"), GeneratePop());
            _splashUri = WriteWav(Path.Combine(dir, "splash.wav"), GenerateSplash());
            _thunderUri = WriteWav(Path.Combine(dir, "thunder.wav"), GenerateThunder());
            _rainAmbienceUri = WriteWav(Path.Combine(dir, "rain_ambience.wav"), GenerateRainAmbience());
        }
        catch
        {
            // Gracefully stay silent if temp/audio is unavailable
        }
    }

    private void Play(Uri? uri, float gain)
    {
        if (uri == null || !_preferences.SoundEnabled || _preferences.SoundVolume <= 0.01) return;
        try
        {
            var player = _players[_nextPlayer % _players.Length];
            _nextPlayer++;
            player.Stop();
            player.Open(uri);
            player.Volume = Math.Clamp(_preferences.SoundVolume * gain, 0.0, 1.0);
            player.Play();
        }
        catch { }
    }

    public void PlaySnowCrunch(float intensity) =>
        Play(_crunchUris[_rng.Next(_crunchUris.Length)], 0.25f + intensity * 0.42f);

    public void PlaySnowWhoosh(float speed) =>
        Play(_whooshUri, 0.28f + speed * 0.45f);

    public void PlaySnowPoof(float intensity) =>
        Play(_poofUri, 0.35f + intensity * 0.55f);

    public void PlaySnowmanChime() =>
        Play(_chimeUri, 0.72f);

    public void PlayPop() =>
        Play(_popUri, 0.48f);

    public void PlayWaterSplash(float intensity) =>
        Play(_splashUri, 0.25f + intensity * 0.40f);

    public void PlayThunder() =>
        Play(_thunderUri, 0.78f);

    public void UpdateRainAmbience(bool active, SnowIntensity intensity)
    {
        bool shouldPlay = active && _preferences.SoundEnabled && _preferences.SoundVolume > 0.01 &&
                          !_preferences.IsPaused && !_preferences.IsAutoPausedByFullScreen;
        try
        {
            if (shouldPlay && _rainAmbienceUri != null)
            {
                double intensityGain = intensity switch
                {
                    SnowIntensity.Light => 0.22,
                    SnowIntensity.Medium => 0.36,
                    SnowIntensity.Heavy => 0.54,
                    SnowIntensity.Blizzard => 0.72,
                    _ => 0.36
                };
                _rainAmbiencePlayer.Volume = Math.Clamp(_preferences.SoundVolume * intensityGain, 0.0, 1.0);
                if (!_isRainAmbiencePlaying)
                {
                    _rainAmbiencePlayer.Stop();
                    _rainAmbiencePlayer.Open(_rainAmbienceUri);
                    _rainAmbiencePlayer.Play();
                    _isRainAmbiencePlaying = true;
                }
            }
            else if (_isRainAmbiencePlaying)
            {
                _rainAmbiencePlayer.Stop();
                _isRainAmbiencePlaying = false;
            }
        }
        catch { }
    }

    public void Dispose()
    {
        _isRainAmbiencePlaying = false;
        try { _rainAmbiencePlayer.Close(); } catch { }
        foreach (var p in _players)
        {
            try { p.Close(); } catch { }
        }
    }

    private static Uri WriteWav(string path, float[] samples)
    {
        using var fs = new FileStream(path, FileMode.Create, FileAccess.Write, FileShare.Read);
        using var bw = new BinaryWriter(fs);

        int dataBytes = samples.Length * 2;
        bw.Write(new[] { 'R', 'I', 'F', 'F' });
        bw.Write(36 + dataBytes);
        bw.Write(new[] { 'W', 'A', 'V', 'E' });
        bw.Write(new[] { 'f', 'm', 't', ' ' });
        bw.Write(16);
        bw.Write((short)1);
        bw.Write((short)1);
        bw.Write(SampleRate);
        bw.Write(SampleRate * 2);
        bw.Write((short)2);
        bw.Write((short)16);
        bw.Write(new[] { 'd', 'a', 't', 'a' });
        bw.Write(dataBytes);

        for (int i = 0; i < samples.Length; i++)
        {
            short pcm = (short)(Math.Clamp(samples[i], -1.0f, 1.0f) * 32767.0f);
            bw.Write(pcm);
        }

        return new Uri(path, UriKind.Absolute);
    }

    private static float[] GenerateCrunch(int seed)
    {
        int count = (int)(SampleRate * 0.115);
        var buf = new float[count];
        float lp1 = 0, lp2 = 0;
        uint state = (uint)(14293 + seed * 9973);

        for (int i = 0; i < count; i++)
        {
            float t = (float)i / count;
            float env = MathF.Sin(t * MathF.PI) * (0.65f + 0.35f * MathF.Sin(t * MathF.PI * (5 + seed)));
            state = unchecked(state * 1664525u + 1013904223u);
            float white = ((state & 0xFFFF) / 32768.0f) - 1.0f;
            lp1 += (white - lp1) * 0.36f;
            lp2 += (lp1 - lp2) * 0.12f;
            buf[i] = (lp1 - lp2) * env * 0.55f;
        }
        return buf;
    }

    private static float[] GenerateWhoosh()
    {
        int count = (int)(SampleRate * 0.17);
        var buf = new float[count];
        float lp = 0;
        uint state = 88213;

        for (int i = 0; i < count; i++)
        {
            float t = (float)i / count;
            float env = MathF.Pow(MathF.Sin(t * MathF.PI), 1.4f);
            state = unchecked(state * 1664525u + 1013904223u);
            float white = ((state & 0xFFFF) / 32768.0f) - 1.0f;
            float cutoff = 0.06f + MathF.Sin(t * MathF.PI) * 0.16f;
            lp += (white - lp) * cutoff;
            buf[i] = lp * env * 0.65f;
        }
        return buf;
    }

    private static float[] GeneratePoof()
    {
        int count = (int)(SampleRate * 0.20);
        var buf = new float[count];
        float lp = 0, phase = 0;
        uint state = 33199;

        for (int i = 0; i < count; i++)
        {
            float t = (float)i / count;
            float noiseEnv = MathF.Exp(-t * 10.5f) * MathF.Min(1.0f, t * 40.0f);
            float thudEnv = MathF.Exp(-t * 16.0f);
            float freq = 115.0f - t * 65.0f;
            phase += 2.0f * MathF.PI * freq / SampleRate;
            float thud = MathF.Sin(phase) * thudEnv * 0.42f;

            state = unchecked(state * 1664525u + 1013904223u);
            float white = ((state & 0xFFFF) / 32768.0f) - 1.0f;
            lp += (white - lp) * 0.24f;
            buf[i] = Math.Clamp(thud + lp * noiseEnv * 0.62f, -0.9f, 0.9f);
        }
        return buf;
    }

    private static float[] GenerateChime()
    {
        int count = (int)(SampleRate * 0.85);
        var buf = new float[count];
        (double Start, double Freq, double Amp)[] notes =
        {
            (0.00, 1046.50, 0.24),
            (0.07, 1318.51, 0.22),
            (0.14, 1567.98, 0.22),
            (0.22, 2093.00, 0.20)
        };

        for (int i = 0; i < count; i++)
        {
            double sec = (double)i / SampleRate;
            double sample = 0;
            foreach (var n in notes)
            {
                double dt = sec - n.Start;
                if (dt < 0) continue;
                double env = Math.Min(1.0, dt / 0.012) * Math.Exp(-dt * 6.5);
                double f1 = Math.Sin(2.0 * Math.PI * n.Freq * dt);
                double f2 = Math.Sin(2.0 * Math.PI * n.Freq * 2.0 * dt) * 0.22 * Math.Exp(-dt * 12.0);
                sample += (f1 + f2) * env * n.Amp;
            }
            buf[i] = (float)Math.Clamp(sample, -0.85, 0.85);
        }
        return buf;
    }

    private static float[] GeneratePop()
    {
        int count = (int)(SampleRate * 0.085);
        var buf = new float[count];
        float phase = 0;
        for (int i = 0; i < count; i++)
        {
            float t = (float)i / count;
            float env = MathF.Sin(MathF.Min(1.0f, t * 5.0f) * MathF.PI * 0.5f) * MathF.Exp(-t * 14.0f);
            float freq = 520.0f + t * 340.0f;
            phase += 2.0f * MathF.PI * freq / SampleRate;
            buf[i] = MathF.Sin(phase) * env * 0.38f;
        }
        return buf;
    }

    private static float[] GenerateSplash()
    {
        int count = (int)(SampleRate * 0.14);
        var buf = new float[count];
        float lp1 = 0, lp2 = 0, phase = 0;
        uint state = 71423;

        for (int i = 0; i < count; i++)
        {
            float t = (float)i / count;
            float env = MathF.Min(1.0f, t * 26.0f) * MathF.Exp(-t * 12.5f);
            float freq = 620.0f + t * 880.0f;
            phase += 2.0f * MathF.PI * freq / SampleRate;
            float plip = MathF.Sin(phase) * MathF.Exp(-t * 22.0f) * 0.24f;

            state = unchecked(state * 1664525u + 1013904223u);
            float white = ((state & 0xFFFF) / 32768.0f) - 1.0f;
            lp1 += (white - lp1) * 0.48f;
            lp2 += (lp1 - lp2) * 0.16f;
            buf[i] = Math.Clamp(plip + (lp1 - lp2) * env * 0.52f, -0.85f, 0.85f);
        }
        return buf;
    }

    private static float[] GenerateThunder()
    {
        const float duration = 2.4f;
        int count = (int)(SampleRate * duration);
        var buf = new float[count];
        float lp1 = 0, lp2 = 0;
        uint state = 19483;

        for (int i = 0; i < count; i++)
        {
            float sec = (float)i / SampleRate;
            float t = sec / duration;
            float attack = MathF.Min(1.0f, sec / 0.08f);
            float rumbleMod = 0.65f + 0.35f * MathF.Sin(sec * 5.8f) * MathF.Cos(sec * 2.3f);
            float env = attack * MathF.Exp(-t * 2.6f) * rumbleMod;

            state = unchecked(state * 1664525u + 1013904223u);
            float white = ((state & 0xFFFF) / 32768.0f) - 1.0f;
            lp1 += (white - lp1) * 0.032f;
            lp2 += (lp1 - lp2) * 0.025f;
            float crack = sec < 0.22f ? (white * MathF.Exp(-sec * 16.0f) * 0.14f) : 0f;
            buf[i] = Math.Clamp(lp2 * env * 3.8f + crack, -0.90f, 0.90f);
        }
        return buf;
    }

    private static float[] GenerateRainAmbience()
    {
        int count = (int)(SampleRate * 3.0);
        var raw = new float[count];
        var buf = new float[count];
        float b0 = 0, b1 = 0, b2 = 0;
        uint state = 42197;

        for (int i = 0; i < count; i++)
        {
            state = unchecked(state * 1664525u + 1013904223u);
            float white = ((state & 0xFFFF) / 32768.0f) - 1.0f;
            b0 = 0.992f * b0 + white * 0.045f;
            b1 = 0.945f * b1 + white * 0.090f;
            b2 = 0.720f * b2 + white * 0.140f;
            float sample = (b0 + b1 + b2 * 0.35f) * 0.55f;
            if ((state & 0x3FF) == 0) sample += white * 0.18f;
            raw[i] = sample;
        }

        const int fadeLen = 2200;
        for (int i = 0; i < count; i++)
            buf[i] = Math.Clamp(raw[i], -0.75f, 0.75f);
        for (int i = 0; i < fadeLen; i++)
        {
            float alpha = (float)i / fadeLen;
            int tailIdx = count - fadeLen + i;
            buf[tailIdx] = Math.Clamp(raw[tailIdx] * (1.0f - alpha) + raw[i] * alpha, -0.75f, 0.75f);
        }
        return buf;
    }
}
