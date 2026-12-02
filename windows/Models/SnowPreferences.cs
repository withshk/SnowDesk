using System;
using System.ComponentModel;
using System.IO;
using System.Runtime.CompilerServices;
using System.Text.Json;

namespace SnowDesk.Models;

public enum WeatherMode
{
    Snow = 0,
    Rain = 1
}

public enum SnowIntensity
{
    Light = 0,
    Medium = 1,
    Heavy = 2,
    Blizzard = 3
}

public enum SnowDepthPreset
{
    Shallow = 0,
    Normal = 1,
    Deep = 2
}

public enum WindowDropLimitPreset
{
    Low = 0,
    Normal = 1,
    High = 2,
    Unlimited = 3
}

public static class SnowEnumExtensions
{
    public static string Label(this SnowIntensity intensity) => intensity.Label(WeatherMode.Snow);

    public static string Label(this SnowIntensity intensity, WeatherMode mode)
    {
        if (mode == WeatherMode.Rain)
        {
            return intensity switch
            {
                SnowIntensity.Light => "가랑비",
                SnowIntensity.Medium => "보통비",
                SnowIntensity.Heavy => "장대비",
                SnowIntensity.Blizzard => "폭우",
                _ => "보통비"
            };
        }
        return intensity switch
        {
            SnowIntensity.Light => "잔잔함",
            SnowIntensity.Medium => "보통",
            SnowIntensity.Heavy => "함박눈",
            SnowIntensity.Blizzard => "폭설",
            _ => "보통"
        };
    }

    public static double RaindropsPerSecondPer1000Pt(this SnowIntensity intensity) => intensity switch
    {
        SnowIntensity.Light => 65,
        SnowIntensity.Medium => 155,
        SnowIntensity.Heavy => 290,
        SnowIntensity.Blizzard => 460,
        _ => 155
    };

    public static int MaxRaindropsPer1000Pt(this SnowIntensity intensity) => intensity switch
    {
        SnowIntensity.Light => 95,
        SnowIntensity.Medium => 210,
        SnowIntensity.Heavy => 360,
        SnowIntensity.Blizzard => 540,
        _ => 210
    };

    public static double FlakesPerSecondPer1000Pt(this SnowIntensity intensity) => intensity switch
    {
        SnowIntensity.Light => 22,
        SnowIntensity.Medium => 55,
        SnowIntensity.Heavy => 110,
        SnowIntensity.Blizzard => 200,
        _ => 55
    };

    public static int MaxFlakesPer1000Pt(this SnowIntensity intensity) => intensity switch
    {
        SnowIntensity.Light => 110,
        SnowIntensity.Medium => 240,
        SnowIntensity.Heavy => 420,
        SnowIntensity.Blizzard => 680,
        _ => 240
    };

    public static double AccumulationMultiplier(this SnowIntensity intensity) => intensity switch
    {
        SnowIntensity.Light => 0.55,
        SnowIntensity.Medium => 1.0,
        SnowIntensity.Heavy => 1.55,
        SnowIntensity.Blizzard => 2.2,
        _ => 1.0
    };

    public static string Label(this SnowDepthPreset preset) => preset switch
    {
        SnowDepthPreset.Shallow => "얕게",
        SnowDepthPreset.Normal => "보통",
        SnowDepthPreset.Deep => "수북이",
        _ => "보통"
    };

    public static double MaxBottomDepth(this SnowDepthPreset preset) => preset switch
    {
        SnowDepthPreset.Shallow => 34,
        SnowDepthPreset.Normal => 62,
        SnowDepthPreset.Deep => 105,
        _ => 62
    };

    public static double MaxWindowDepth(this SnowDepthPreset preset) => preset switch
    {
        SnowDepthPreset.Shallow => 18,
        SnowDepthPreset.Normal => 32,
        SnowDepthPreset.Deep => 50,
        _ => 32
    };

    public static string Label(this WindowDropLimitPreset preset) => preset switch
    {
        WindowDropLimitPreset.Low => "적게",
        WindowDropLimitPreset.Normal => "보통",
        WindowDropLimitPreset.High => "많이",
        WindowDropLimitPreset.Unlimited => "무제한",
        _ => "보통"
    };

    public static int MaxBurstParticles(this WindowDropLimitPreset preset) => preset switch
    {
        WindowDropLimitPreset.Low => 100,
        WindowDropLimitPreset.Normal => 320,
        WindowDropLimitPreset.High => 900,
        WindowDropLimitPreset.Unlimited => int.MaxValue,
        _ => 320
    };

    public static int MaxEmitPerEvent(this WindowDropLimitPreset preset) => preset switch
    {
        WindowDropLimitPreset.Low => 5,
        WindowDropLimitPreset.Normal => 12,
        WindowDropLimitPreset.High => 28,
        WindowDropLimitPreset.Unlimited => 120,
        _ => 12
    };

    public static int ClosedWindowMaxParticles(this WindowDropLimitPreset preset) => preset switch
    {
        WindowDropLimitPreset.Low => 10,
        WindowDropLimitPreset.Normal => 24,
        WindowDropLimitPreset.High => 60,
        WindowDropLimitPreset.Unlimited => 400,
        _ => 24
    };
}

public sealed class SnowPreferences : INotifyPropertyChanged
{
    private sealed class PersistedData
    {
        public WeatherMode WeatherMode { get; set; } = WeatherMode.Snow;
        public bool LightningEnabled { get; set; } = true;
        public bool BehindWindows { get; set; }
        public bool AccumulateOnWindowBottoms { get; set; } = true;
        public bool CursorPushSnowballs { get; set; } = false;
        public SnowIntensity Intensity { get; set; } = SnowIntensity.Medium;
        public double WindStrength { get; set; } = 0.12;
        public SnowDepthPreset MaxSnowDepth { get; set; } = SnowDepthPreset.Normal;
        public WindowDropLimitPreset WindowDropLimit { get; set; } = WindowDropLimitPreset.Normal;
        public bool SoundEnabled { get; set; } = true;
        public double SoundVolume { get; set; } = 0.25;
        public bool AutoPauseFullScreen { get; set; } = true;
        public bool LowPowerThrottling { get; set; } = true;
    }

    private static readonly string ConfigPath = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData),
        "SnowDesk",
        "preferences.json"
    );

    public event PropertyChangedEventHandler? PropertyChanged;

    private bool _isPaused;
    private bool _isPlayMode;
    private bool _isMelting;
    private bool _isPlacingSnowplow;
    private bool _snowplowPlacementFacingRight = true;
    private WeatherMode _weatherMode = WeatherMode.Snow;
    private bool _lightningEnabled = true;
    private bool _behindWindows;
    private bool _accumulateOnWindowBottoms = true;
    private bool _cursorPushSnowballs = false;
    private SnowIntensity _intensity = SnowIntensity.Medium;
    private double _windStrength = 0.12;
    private SnowDepthPreset _maxSnowDepth = SnowDepthPreset.Normal;
    private WindowDropLimitPreset _windowDropLimit = WindowDropLimitPreset.Normal;
    private bool _soundEnabled = true;
    private double _soundVolume = 0.25;
    private bool _autoPauseFullScreen = true;
    private bool _lowPowerThrottling = true;

    private bool _isAutoPausedByFullScreen;
    private bool _isLowPowerActive;
    private int _activeSnowballCount;
    private int _activeSnowmanCount;
    private int _activeSnowplowCount;

    public bool IsPaused
    {
        get => _isPaused;
        set => SetField(ref _isPaused, value, persist: false);
    }

    public bool IsPlayMode
    {
        get => _isPlayMode;
        set => SetField(ref _isPlayMode, value, persist: false);
    }

    public bool IsMelting
    {
        get => _isMelting;
        set => SetField(ref _isMelting, value, persist: false);
    }

    public bool IsPlacingSnowplow
    {
        get => _isPlacingSnowplow;
        set => SetField(ref _isPlacingSnowplow, value, persist: false);
    }

    public bool SnowplowPlacementFacingRight
    {
        get => _snowplowPlacementFacingRight;
        set => SetField(ref _snowplowPlacementFacingRight, value, persist: false);
    }

    public WeatherMode WeatherMode
    {
        get => _weatherMode;
        set => SetField(ref _weatherMode, value, persist: true);
    }

    public bool LightningEnabled
    {
        get => _lightningEnabled;
        set => SetField(ref _lightningEnabled, value, persist: true);
    }

    public bool BehindWindows
    {
        get => _behindWindows;
        set => SetField(ref _behindWindows, value, persist: true);
    }

    public bool AccumulateOnWindowBottoms
    {
        get => _accumulateOnWindowBottoms;
        set => SetField(ref _accumulateOnWindowBottoms, value, persist: true);
    }

    public bool CursorPushSnowballs
    {
        get => _cursorPushSnowballs;
        set => SetField(ref _cursorPushSnowballs, value, persist: true);
    }

    public SnowIntensity Intensity
    {
        get => _intensity;
        set => SetField(ref _intensity, value, persist: true);
    }

    public double WindStrength
    {
        get => _windStrength;
        set => SetField(ref _windStrength, Math.Clamp(value, -1.0, 1.0), persist: true);
    }

    public SnowDepthPreset MaxSnowDepth
    {
        get => _maxSnowDepth;
        set => SetField(ref _maxSnowDepth, value, persist: true);
    }

    public WindowDropLimitPreset WindowDropLimit
    {
        get => _windowDropLimit;
        set => SetField(ref _windowDropLimit, value, persist: true);
    }

    public bool SoundEnabled
    {
        get => _soundEnabled;
        set => SetField(ref _soundEnabled, value, persist: true);
    }

    public double SoundVolume
    {
        get => _soundVolume;
        set => SetField(ref _soundVolume, Math.Clamp(value, 0.0, 1.0), persist: true);
    }

    public bool AutoPauseFullScreen
    {
        get => _autoPauseFullScreen;
        set => SetField(ref _autoPauseFullScreen, value, persist: true);
    }

    public bool LowPowerThrottling
    {
        get => _lowPowerThrottling;
        set => SetField(ref _lowPowerThrottling, value, persist: true);
    }

    public bool IsAutoPausedByFullScreen
    {
        get => _isAutoPausedByFullScreen;
        set => SetField(ref _isAutoPausedByFullScreen, value, persist: false);
    }

    public bool IsLowPowerActive
    {
        get => _isLowPowerActive;
        set => SetField(ref _isLowPowerActive, value, persist: false);
    }

    public int ActiveSnowballCount
    {
        get => _activeSnowballCount;
        set => SetField(ref _activeSnowballCount, value, persist: false);
    }

    public int ActiveSnowmanCount
    {
        get => _activeSnowmanCount;
        set => SetField(ref _activeSnowmanCount, value, persist: false);
    }

    public int ActiveSnowplowCount
    {
        get => _activeSnowplowCount;
        set => SetField(ref _activeSnowplowCount, value, persist: false);
    }

    public SnowPreferences()
    {
        Load();
    }

    private void SetField<T>(ref T field, T value, bool persist, [CallerMemberName] string? name = null)
    {
        if (Equals(field, value)) return;
        field = value;
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(name));
        if (persist) Save();
    }

    private void Load()
    {
        try
        {
            if (!File.Exists(ConfigPath)) return;
            string json = File.ReadAllText(ConfigPath);
            PersistedData? data = JsonSerializer.Deserialize<PersistedData>(json);
            if (data == null) return;
            _weatherMode = data.WeatherMode;
            _lightningEnabled = data.LightningEnabled;
            _behindWindows = data.BehindWindows;
            _accumulateOnWindowBottoms = data.AccumulateOnWindowBottoms;
            _cursorPushSnowballs = data.CursorPushSnowballs;
            _intensity = data.Intensity;
            _windStrength = Math.Clamp(data.WindStrength, -1.0, 1.0);
            _maxSnowDepth = data.MaxSnowDepth;
            _windowDropLimit = data.WindowDropLimit;
            _soundEnabled = data.SoundEnabled;
            _soundVolume = Math.Clamp(data.SoundVolume, 0.0, 1.0);
            _autoPauseFullScreen = data.AutoPauseFullScreen;
            _lowPowerThrottling = data.LowPowerThrottling;
        }
        catch
        {
            // Ignore malformed user config and keep defaults
        }
    }

    private void Save()
    {
        try
        {
            string? dir = Path.GetDirectoryName(ConfigPath);
            if (!string.IsNullOrEmpty(dir)) Directory.CreateDirectory(dir);
            var data = new PersistedData
            {
                WeatherMode = _weatherMode,
                LightningEnabled = _lightningEnabled,
                BehindWindows = _behindWindows,
                AccumulateOnWindowBottoms = _accumulateOnWindowBottoms,
                CursorPushSnowballs = _cursorPushSnowballs,
                Intensity = _intensity,
                WindStrength = _windStrength,
                MaxSnowDepth = _maxSnowDepth,
                WindowDropLimit = _windowDropLimit,
                SoundEnabled = _soundEnabled,
                SoundVolume = _soundVolume,
                AutoPauseFullScreen = _autoPauseFullScreen,
                LowPowerThrottling = _lowPowerThrottling
            };
            string json = JsonSerializer.Serialize(data, new JsonSerializerOptions { WriteIndented = true });
            File.WriteAllText(ConfigPath, json);
        }
        catch
        {
            // Ignore disk errors
        }
    }
}
