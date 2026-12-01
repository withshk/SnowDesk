using System;
using System.Windows;
using System.Windows.Forms;
using System.Windows.Interop;
using System.Windows.Media;
using SnowDesk.Models;
using SnowDesk.Physics;
using SnowDesk.Rendering;
using SnowDesk.SystemNative;

namespace SnowDesk.UI;

/// <summary>
/// Full-monitor transparent, borderless, non-activating WPF overlay window.
/// Dynamically toggles WS_EX_TRANSPARENT for Smart Hybrid click-through interaction.
/// </summary>
public sealed class SnowOverlayWindow : Window
{
    public Screen TargetScreen { get; }
    public SnowWorld World { get; }
    public SnowCanvasElement Canvas { get; }

    private IntPtr _hwnd;
    private bool _clickThrough = true;
    private bool _behindWindows;

    public double DpiScaleX { get; private set; } = 1.0;
    public double DpiScaleY { get; private set; } = 1.0;

    public SnowOverlayWindow(Screen screen, SnowPreferences preferences, bool isPrimaryScreen, ISnowWorldAudio audio)
    {
        TargetScreen = screen;

        WindowStyle = WindowStyle.None;
        AllowsTransparency = true;
        Background = Brushes.Transparent;
        ResizeMode = ResizeMode.NoResize;
        ShowInTaskbar = false;
        ShowActivated = false;
        Topmost = !preferences.BehindWindows;
        _behindWindows = preferences.BehindWindows;

        World = new SnowWorld(new Size(screen.Bounds.Width, screen.Bounds.Height))
        {
            Audio = audio
        };
        Canvas = new SnowCanvasElement(World, preferences, isPrimaryScreen);
        Content = Canvas;

        SourceInitialized += OnSourceInitialized;
    }

    private void OnSourceInitialized(object? sender, EventArgs e)
    {
        _hwnd = new WindowInteropHelper(this).Handle;
        ApplyExtendedStyles();
        AlignToPhysicalMonitor();
    }

    public void AlignToPhysicalMonitor()
    {
        if (_hwnd == IntPtr.Zero) return;

        var b = TargetScreen.Bounds;
        IntPtr zOrder = _behindWindows ? NativeMethods.HWND_BOTTOM : NativeMethods.HWND_TOPMOST;
        NativeMethods.SetWindowPos(
            _hwnd,
            zOrder,
            b.Left,
            b.Top,
            b.Width,
            b.Height,
            NativeMethods.SWP_NOACTIVATE | NativeMethods.SWP_SHOWWINDOW
        );

        var dpi = VisualTreeHelper.GetDpi(this);
        DpiScaleX = Math.Max(0.5, dpi.DpiScaleX);
        DpiScaleY = Math.Max(0.5, dpi.DpiScaleY);
        World.Resize(new Size(b.Width / DpiScaleX, b.Height / DpiScaleY));
    }

    public void SetLayerMode(bool behindWindows)
    {
        _behindWindows = behindWindows;
        Topmost = !behindWindows;
        if (_hwnd == IntPtr.Zero) return;

        IntPtr zOrder = behindWindows ? NativeMethods.HWND_BOTTOM : NativeMethods.HWND_TOPMOST;
        NativeMethods.SetWindowPos(
            _hwnd,
            zOrder,
            0, 0, 0, 0,
            NativeMethods.SWP_NOMOVE | NativeMethods.SWP_NOSIZE | NativeMethods.SWP_NOACTIVATE
        );
    }

    public void SetClickThrough(bool clickThrough)
    {
        if (_clickThrough == clickThrough || _hwnd == IntPtr.Zero) return;
        _clickThrough = clickThrough;
        ApplyExtendedStyles();
    }

    private void ApplyExtendedStyles()
    {
        if (_hwnd == IntPtr.Zero) return;
        long style = NativeMethods.GetWindowLongPtr(_hwnd, NativeMethods.GWL_EXSTYLE).ToInt64();
        style |= NativeMethods.WS_EX_TOOLWINDOW | NativeMethods.WS_EX_NOACTIVATE;
        if (_clickThrough)
            style |= NativeMethods.WS_EX_TRANSPARENT;
        else
            style &= ~NativeMethods.WS_EX_TRANSPARENT;

        NativeMethods.SetWindowLongPtr(_hwnd, NativeMethods.GWL_EXSTYLE, new IntPtr(style));
    }
}
