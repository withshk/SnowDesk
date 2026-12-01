using System;
using System.IO;
using System.Windows.Media;
using SnowDesk.Models;
using SnowDesk.Physics;

namespace SnowDesk.Audio;

/// <summary>
/// Pure-C# procedural winter sound synthesizer using WAV generation + WPF MediaPlayer pool
/// (supports polyphonic playback and real volume control with zero external NuGet dependencies).
/// </summary>
public sealed class SnowSoundEngine : ISnowWorldAudio, IDisposable
{
    private const int SampleRate = 44100;
    private readonly SnowPreferences _preferences;
    private readonly MediaPlayer[] _players;
    private int _nextPlayer;
    private readonly Random _rng = new();

    private readonly Uri?[] _crunchUris = new Uri?[3];
    private readonly Uri? _whooshUri;
    private readonly Uri? _poofUri;
    private readonly Uri? _chimeUri;
    private readonly Uri? _popUri;

    public SnowSoundEngine(SnowPreferences preferences)
    {
        _preferences = preferences;
        _players = new MediaPlayer[6];
        for (int i = 0; i < _players.Length; i++)
            _players[i] = new MediaPlayer();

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
        catch
        {
            // Ignore transient audio hardware issues
        }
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

    public void Dispose()
    {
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
        bw.Write((short)1); // PCM
        bw.Write((short)1); // Mono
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
}
