using System;
using System.Windows.Interop;

namespace SnowDesk.SystemNative;

public enum HotkeyAction
{
    TogglePlayMode = 1,
    TogglePause = 2,
    MeltSnow = 3,
    PlaceSnowplow = 4
}

/// <summary>
/// Registers global Windows hotkeys via RegisterHotKey (zero admin permissions needed):
/// Ctrl+Shift+S (Play Mode), Ctrl+Shift+P (Pause/Resume), Ctrl+Shift+C (Melt/Wipe), Ctrl+Shift+T (Snowplow).
/// </summary>
public sealed class GlobalHotkeyManager : IDisposable
{
    private readonly HwndSource _hwndSource;
    private readonly Action<HotkeyAction> _onAction;
    private bool _disposed;

    public GlobalHotkeyManager(Action<HotkeyAction> onAction)
    {
        _onAction = onAction;

        var parameters = new HwndSourceParameters("SnowDeskHotkeyWindow")
        {
            Width = 0,
            Height = 0,
            WindowStyle = 0
        };
        _hwndSource = new HwndSource(parameters);
        _hwndSource.AddHook(WndProc);

        uint mods = NativeMethods.MOD_CONTROL | NativeMethods.MOD_SHIFT | NativeMethods.MOD_NOREPEAT;
        NativeMethods.RegisterHotKey(_hwndSource.Handle, (int)HotkeyAction.TogglePlayMode, mods, (uint)'S');
        NativeMethods.RegisterHotKey(_hwndSource.Handle, (int)HotkeyAction.TogglePause, mods, (uint)'P');
        NativeMethods.RegisterHotKey(_hwndSource.Handle, (int)HotkeyAction.MeltSnow, mods, (uint)'C');
        NativeMethods.RegisterHotKey(_hwndSource.Handle, (int)HotkeyAction.PlaceSnowplow, mods, (uint)'T');
    }

    private IntPtr WndProc(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam, ref bool handled)
    {
        if (msg == NativeMethods.WM_HOTKEY)
        {
            int id = wParam.ToInt32();
            if (Enum.IsDefined(typeof(HotkeyAction), id))
            {
                _onAction((HotkeyAction)id);
                handled = true;
            }
        }
        return IntPtr.Zero;
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;

        NativeMethods.UnregisterHotKey(_hwndSource.Handle, (int)HotkeyAction.TogglePlayMode);
        NativeMethods.UnregisterHotKey(_hwndSource.Handle, (int)HotkeyAction.TogglePause);
        NativeMethods.UnregisterHotKey(_hwndSource.Handle, (int)HotkeyAction.MeltSnow);
        NativeMethods.UnregisterHotKey(_hwndSource.Handle, (int)HotkeyAction.PlaceSnowplow);
        _hwndSource.RemoveHook(WndProc);
        _hwndSource.Dispose();
    }
}
