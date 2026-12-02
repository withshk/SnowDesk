using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Linq;
using System.Windows;
using System.Windows.Forms;
using System.Windows.Media;
using Microsoft.Win32;
using SnowDesk.Audio;
using SnowDesk.Models;
using SnowDesk.SystemNative;

namespace SnowDesk.UI;

/// <summary>
/// Coordinates multi-monitor WPF overlay windows, CompositionTarget.Rendering simulation ticks,
/// zero-lag window-drag polling, full-screen auto-pause, and Battery Saver frame throttling.
/// </summary>
public sealed class ScreenOverlayManager : IDisposable
{
    private sealed class ScreenRig
    {
        public SnowOverlayWindow Window { get; }
        public bool IsHiddenForFullScreen { get; set; }
        public double BottomTaskbarHeight { get; set; }

        public ScreenRig(SnowOverlayWindow window) => Window = window;
    }

    private readonly SnowPreferences _preferences;
    private readonly Win32WindowTracker _windowTracker = new();
    private readonly SnowSoundEngine _soundEngine;
    private readonly List<ScreenRig> _rigs = new();

    private readonly Stopwatch _clock = Stopwatch.StartNew();
    private double _lastTickSec;
    private double _frameBudgetAccum;
    private double _windowPollAccum;
    private double _activeWindowMotionTimer;
    private double _statsSyncAccum;
    private double _powerPollAccum;
    private bool _disposed;

    public ScreenOverlayManager(SnowPreferences preferences)
    {
        _preferences = preferences;
        _soundEngine = new SnowSoundEngine(preferences);
        _preferences.IsLowPowerActive = NativeMethods.IsBatterySaverActive();

        RebuildRigs();

        _preferences.PropertyChanged += OnPreferencesChanged;
        SystemEvents.DisplaySettingsChanged += OnDisplaySettingsChanged;
        CompositionTarget.Rendering += OnRendering;
        _lastTickSec = _clock.Elapsed.TotalSeconds;
        SyncRainAmbience();
    }

    public void SummonSnowballOnActiveScreen()
    {
        if (_rigs.Count == 0) return;
        NativeMethods.GetCursorPos(out var cur);
        var active = _rigs.FirstOrDefault(r => r.Window.TargetScreen.Bounds.Contains(cur.X, cur.Y)) ?? _rigs[0];
        active.Window.World.SummonSnowball();
    }

    public void StartSnowplowPlacement()
    {
        _preferences.IsPaused = false;
        _preferences.WeatherMode = WeatherMode.Snow;
        _preferences.IsPlacingSnowplow = true;
    }

    public void TriggerLightningOnActiveScreen()
    {
        if (_rigs.Count == 0 || !_preferences.LightningEnabled) return;
        _preferences.IsPaused = false;
        NativeMethods.GetCursorPos(out var cur);
        var active = _rigs.FirstOrDefault(r => r.Window.TargetScreen.Bounds.Contains(cur.X, cur.Y)) ?? _rigs[0];
        active.Window.World.TriggerLightning();
    }

    public void TriggerMelt()
    {
        if (_preferences.WeatherMode == WeatherMode.Rain)
            ClearAllSnow();
        else
            _preferences.IsMelting = true;
    }

    public void ClearAllSnow()
    {
        _preferences.IsMelting = false;
        _preferences.IsPlacingSnowplow = false;
        if (_preferences.WeatherMode == WeatherMode.Rain)
        {
            foreach (var rig in _rigs)
            {
                rig.Window.World.TriggerWipeMoisture();
                rig.Window.Canvas.InvalidateVisual();
            }
        }
        else
        {
            foreach (var rig in _rigs)
            {
                rig.Window.World.ClearAllSnow();
                rig.Window.Canvas.InvalidateVisual();
            }
        }
        SyncStats();
    }

    private void SyncRainAmbience()
    {
        _soundEngine.UpdateRainAmbience(
            _preferences.WeatherMode == WeatherMode.Rain,
            _preferences.Intensity
        );
    }

    private void RebuildRigs()
    {
        foreach (var rig in _rigs)
        {
            rig.Window.Close();
        }
        _rigs.Clear();

        var screens = Screen.AllScreens;
        foreach (var screen in screens)
        {
            var win = new SnowOverlayWindow(screen, _preferences, screen.Primary, _soundEngine);
            win.Show();
            win.AlignToPhysicalMonitor();
            _rigs.Add(new ScreenRig(win));
        }

        PollWindows(1.0 / 60.0);
    }

    private void OnDisplaySettingsChanged(object? sender, EventArgs e)
    {
        System.Windows.Application.Current?.Dispatcher.BeginInvoke(RebuildRigs);
    }

    private void OnPreferencesChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName == nameof(SnowPreferences.BehindWindows))
        {
            foreach (var rig in _rigs)
                rig.Window.SetLayerMode(_preferences.BehindWindows);
            PollWindows(1.0 / 60.0);
        }
        else if (e.PropertyName == nameof(SnowPreferences.IsPlayMode) ||
                 e.PropertyName == nameof(SnowPreferences.IsPlacingSnowplow))
        {
            foreach (var rig in _rigs)
                rig.Window.Canvas.InvalidateVisual();
        }
        else if (e.PropertyName == nameof(SnowPreferences.WeatherMode) ||
                 e.PropertyName == nameof(SnowPreferences.Intensity) ||
                 e.PropertyName == nameof(SnowPreferences.SoundEnabled) ||
                 e.PropertyName == nameof(SnowPreferences.SoundVolume) ||
                 e.PropertyName == nameof(SnowPreferences.IsPaused) ||
                 e.PropertyName == nameof(SnowPreferences.IsAutoPausedByFullScreen))
        {
            if (_preferences.WeatherMode == WeatherMode.Rain)
                _preferences.IsPlacingSnowplow = false;
            SyncRainAmbience();
        }
    }

    private void OnRendering(object? sender, EventArgs e)
    {
        if (_disposed) return;

        double now = _clock.Elapsed.TotalSeconds;
        double rawDt = now - _lastTickSec;
        if (rawDt <= 0.001) return;

        // Battery Saver 30fps throttling when enabled
        _powerPollAccum += rawDt;
        if (_powerPollAccum >= 2.0)
        {
            _powerPollAccum = 0;
            _preferences.IsLowPowerActive = NativeMethods.IsBatterySaverActive();
        }

        double minInterval = (_preferences.LowPowerThrottling && _preferences.IsLowPowerActive)
            ? (1.0 / 30.0)
            : (1.0 / 62.0);

        _frameBudgetAccum += rawDt;
        if (_frameBudgetAccum < minInterval) return;

        double dt = Math.Clamp(_frameBudgetAccum, 1.0 / 240.0, 1.0 / 24.0);
        _frameBudgetAccum = 0;
        _lastTickSec = now;

        // Zero-lag adaptive window polling: 60Hz whenever left mouse button is down or windows are moving!
        _activeWindowMotionTimer = Math.Max(0, _activeWindowMotionTimer - dt);
        bool leftButtonDown = NativeMethods.IsKeyDown(NativeMethods.VK_LBUTTON);
        double pollInterval = (leftButtonDown || _activeWindowMotionTimer > 0) ? (1.0 / 60.0) : (1.0 / 15.0);
        _windowPollAccum += dt;
        if (_windowPollAccum >= pollInterval)
        {
            double pollDt = _windowPollAccum;
            _windowPollAccum = 0;
            PollWindows(pollDt);
        }

        if (_preferences.IsPaused)
        {
            foreach (var rig in _rigs)
                rig.Window.SetClickThrough(true);
            return;
        }

        bool gotCursor = NativeMethods.GetCursorPos(out var physCursor);
        bool altPressed = NativeMethods.IsKeyDown(NativeMethods.VK_MENU);

        if (_preferences.IsPlacingSnowplow && NativeMethods.IsKeyDown(NativeMethods.VK_ESCAPE))
        {
            _preferences.IsPlacingSnowplow = false;
        }

        foreach (var rig in _rigs)
        {
            if (rig.IsHiddenForFullScreen)
            {
                rig.Window.SetClickThrough(true);
                continue;
            }

            var bounds = rig.Window.TargetScreen.Bounds;
            Point? localSimCursor = null;

            if (gotCursor && bounds.Contains(physCursor.X, physCursor.Y))
            {
                double lx = (physCursor.X - bounds.Left) / rig.Window.DpiScaleX;
                double lyTop = (physCursor.Y - bounds.Top) / rig.Window.DpiScaleY;
                double simY = Math.Max(0, rig.Window.World.Bounds.Height - lyTop);
                localSimCursor = new Point(lx, simY);
            }

            rig.Window.World.Step(dt, _preferences, localSimCursor, altPressed);

            // Smart Hybrid Click-Through: keep Taskbar zone always click-through unless actively dragging
            bool shouldCapture = false;
            if (rig.Window.World.IsActivelyDragging)
            {
                shouldCapture = true;
            }
            else if (localSimCursor.HasValue)
            {
                Point lp = localSimCursor.Value;
                bool inTaskbarStrip = rig.BottomTaskbarHeight > 0 && lp.Y < rig.BottomTaskbarHeight;
                if (!inTaskbarStrip)
                {
                    if (_preferences.IsPlacingSnowplow || _preferences.IsPlayMode)
                        shouldCapture = true;
                    else if (rig.Window.World.HoveredTarget.HasValue)
                        shouldCapture = true;
                    else if (altPressed && rig.Window.World.IsPointNearSnow(lp, 34))
                        shouldCapture = true;
                }
            }

            rig.Window.SetClickThrough(!shouldCapture);
            if (shouldCapture) rig.Window.Canvas.UpdateCursorShape();
            rig.Window.Canvas.InvalidateVisual();
        }

        _statsSyncAccum += dt;
        if (_statsSyncAccum >= 0.25)
        {
            _statsSyncAccum = 0;
            SyncStats();
        }
    }

    private void PollWindows(double dt)
    {
        bool anyFullScreen = false;
        bool includeWindows = !_preferences.BehindWindows;
        bool includeWindowBottoms = includeWindows && _preferences.AccumulateOnWindowBottoms;

        foreach (var rig in _rigs)
        {
            var snap = _windowTracker.CaptureSnapshot(
                rig.Window.TargetScreen,
                rig.Window.DpiScaleX,
                rig.Window.DpiScaleY,
                includeWindows,
                includeWindowBottoms
            );
            rig.BottomTaskbarHeight = snap.BottomTaskbarHeight;

            bool hideForFs = _preferences.AutoPauseFullScreen && snap.HasFullScreenApp;
            if (hideForFs) anyFullScreen = true;

            if (rig.IsHiddenForFullScreen != hideForFs)
            {
                rig.IsHiddenForFullScreen = hideForFs;
                rig.Window.Visibility = hideForFs ? Visibility.Hidden : Visibility.Visible;
            }

            if (!hideForFs)
            {
                rig.Window.World.SyncSurfaces(snap.Ledges, dt, _preferences);
                foreach (var surf in rig.Window.World.Surfaces.Values)
                {
                    if (surf.IsWindow && (Math.Abs(surf.Vx) > 5 || Math.Abs(surf.Vy) > 5))
                    {
                        _activeWindowMotionTimer = 0.6;
                        break;
                    }
                }
            }
        }

        _preferences.IsAutoPausedByFullScreen = anyFullScreen;
    }

    private void SyncStats()
    {
        int balls = 0, men = 0, plows = 0;
        foreach (var rig in _rigs)
        {
            balls += rig.Window.World.Snowballs.Count;
            men += rig.Window.World.Snowmen.Count;
            plows += rig.Window.World.Snowplows.Count;
        }
        _preferences.ActiveSnowballCount = balls;
        _preferences.ActiveSnowmanCount = men;
        _preferences.ActiveSnowplowCount = plows;
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;

        CompositionTarget.Rendering -= OnRendering;
        SystemEvents.DisplaySettingsChanged -= OnDisplaySettingsChanged;
        _preferences.PropertyChanged -= OnPreferencesChanged;

        foreach (var rig in _rigs)
            rig.Window.Close();
        _rigs.Clear();
        _soundEngine.Dispose();
    }
}
