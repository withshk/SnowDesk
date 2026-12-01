using System;
using System.Threading;
using System.Windows;
using SnowDesk.Models;
using SnowDesk.SystemNative;
using SnowDesk.UI;

namespace SnowDesk;

public partial class App : Application
{
    private Mutex? _singleInstanceMutex;
    private SnowPreferences? _preferences;
    private ScreenOverlayManager? _overlayManager;
    private TrayManager? _trayManager;
    private GlobalHotkeyManager? _hotkeyManager;

    protected override void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);

        _singleInstanceMutex = new Mutex(true, "Global\\SnowDesk_SingleInstance_Mutex", out bool isNew);
        if (!isNew)
        {
            Shutdown();
            return;
        }

        _preferences = new SnowPreferences();
        _overlayManager = new ScreenOverlayManager(_preferences);

        _trayManager = new TrayManager(
            _preferences,
            onSummonSnowball: () => _overlayManager.SummonSnowballOnActiveScreen(),
            onPlaceSnowplow: () => _overlayManager.StartSnowplowPlacement(),
            onTriggerLightning: () => _overlayManager.TriggerLightningOnActiveScreen(),
            onMeltSnow: () => _overlayManager.TriggerMelt(),
            onClearSnow: () => _overlayManager.ClearAllSnow(),
            onQuit: () => Shutdown()
        );

        _hotkeyManager = new GlobalHotkeyManager(action =>
        {
            if (_preferences == null || _overlayManager == null) return;
            switch (action)
            {
                case HotkeyAction.TogglePlayMode:
                    _preferences.IsPlayMode = !_preferences.IsPlayMode;
                    break;
                case HotkeyAction.TogglePause:
                    _preferences.IsPaused = !_preferences.IsPaused;
                    break;
                case HotkeyAction.MeltSnow:
                    _overlayManager.TriggerMelt();
                    break;
                case HotkeyAction.PlaceSnowplow:
                    _overlayManager.StartSnowplowPlacement();
                    break;
            }
        });
    }

    protected override void OnExit(ExitEventArgs e)
    {
        _hotkeyManager?.Dispose();
        _trayManager?.Dispose();
        _overlayManager?.Dispose();
        _singleInstanceMutex?.ReleaseMutex();
        _singleInstanceMutex?.Dispose();
        base.OnExit(e);
    }
}
