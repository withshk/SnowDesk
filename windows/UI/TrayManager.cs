using System;
using System.Drawing;
using System.IO;
using System.Reflection;
using System.Windows.Forms;
using SnowDesk.Models;

namespace SnowDesk.UI;

/// <summary>
/// Manages the Windows System Tray icon (NotifyIcon), right-click quick menu, and floating control panel.
/// </summary>
public sealed class TrayManager : IDisposable
{
    private readonly NotifyIcon _notifyIcon;
    private readonly ControlPanelWindow _panel;
    private readonly SnowPreferences _preferences;
    private readonly Icon _icon;
    private bool _disposed;

    public TrayManager(
        SnowPreferences preferences,
        Action onSummonSnowball,
        Action onPlaceSnowplow,
        Action onTriggerLightning,
        Action onMeltSnow,
        Action onClearSnow,
        Action onQuit)
    {
        _preferences = preferences;
        _panel = new ControlPanelWindow(
            preferences,
            onSummonSnowball,
            onPlaceSnowplow,
            onTriggerLightning,
            onMeltSnow,
            onClearSnow,
            onQuit
        );
        _icon = LoadAppIcon();

        var menu = new ContextMenuStrip();
        menu.Items.Add("SnowDesk 설정 열기", null, (_, _) => TogglePanel());
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add("❄️ 눈 모드로 전환", null, (_, _) => _preferences.WeatherMode = WeatherMode.Snow);
        menu.Items.Add("🌧️ 비 모드로 전환", null, (_, _) => _preferences.WeatherMode = WeatherMode.Rain);
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add("제설차 놓기 (Ctrl+Shift+T)", null, (_, _) => onPlaceSnowplow());
        menu.Items.Add("눈놀이 모드 전환 (Ctrl+Shift+S)", null, (_, _) => _preferences.IsPlayMode = !_preferences.IsPlayMode);
        menu.Items.Add("일시정지 / 재개 (Ctrl+Shift+P)", null, (_, _) => _preferences.IsPaused = !_preferences.IsPaused);
        menu.Items.Add("눈덩이 소환", null, (_, _) => onSummonSnowball());
        menu.Items.Add("녹이기 / 물기 닦기 (Ctrl+Shift+C)", null, (_, _) => onMeltSnow());
        menu.Items.Add("모두 치우기", null, (_, _) => onClearSnow());
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add("SnowDesk 종료", null, (_, _) => onQuit());

        _notifyIcon = new NotifyIcon
        {
            Icon = _icon,
            Text = "SnowDesk — 데스크톱 눈·비 오버레이",
            Visible = true,
            ContextMenuStrip = menu
        };

        _notifyIcon.MouseClick += (_, e) =>
        {
            if (e.Button == MouseButtons.Left)
                TogglePanel();
        };
    }

    public void TogglePanel()
    {
        if (_panel.IsVisible)
            _panel.Hide();
        else
            _panel.ShowNearTray();
    }

    private static Icon LoadAppIcon()
    {
        try
        {
            var asm = Assembly.GetExecutingAssembly();
            using Stream? stream = asm.GetManifestResourceStream("SnowDesk.Resources.AppIcon.ico");
            if (stream != null)
                return new Icon(stream);
        }
        catch { }
        return SystemIcons.Application;
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;

        _notifyIcon.Visible = false;
        _notifyIcon.Dispose();
        _icon.Dispose();
        _panel.Close();
    }
}
