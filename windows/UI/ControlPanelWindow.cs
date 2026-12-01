using System;
using System.ComponentModel;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Media;
using System.Windows.Media.Effects;
using SnowDesk.Models;

namespace SnowDesk.UI;

/// <summary>
/// Clean, modern Windows 11-inspired floating control panel anchored above the System Tray.
/// </summary>
public sealed class ControlPanelWindow : Window
{
    private readonly SnowPreferences _preferences;
    private readonly TextBlock _statusLabel;
    private readonly Button _pauseBtn;
    private readonly ToggleButton _playModeToggle;
    private readonly RadioButton _overWindowsRadio;
    private readonly RadioButton _behindWindowsRadio;
    private readonly RadioButton[] _intensityRadios = new RadioButton[4];
    private readonly Slider _windSlider;
    private readonly TextBlock _windValueLabel;
    private readonly RadioButton[] _depthRadios = new RadioButton[3];
    private readonly CheckBox _soundCheck;
    private readonly Slider _volumeSlider;
    private readonly CheckBox _autoPauseFsCheck;
    private readonly CheckBox _lowPowerCheck;

    private bool _isSyncing;

    public ControlPanelWindow(
        SnowPreferences preferences,
        Action onSummonSnowball,
        Action onMeltSnow,
        Action onClearSnow,
        Action onQuit)
    {
        _preferences = preferences;

        WindowStyle = WindowStyle.None;
        AllowsTransparency = true;
        Background = Brushes.Transparent;
        ResizeMode = ResizeMode.NoResize;
        ShowInTaskbar = false;
        Topmost = true;
        SizeToContent = SizeToContent.Height;
        Width = 330;
        FontFamily = new FontFamily("Segoe UI, Malgun Gothic");

        Deactivated += (_, _) => Hide();

        var cardBg = new SolidColorBrush(Color.FromArgb(246, 28, 34, 46));
        var borderBrush = new SolidColorBrush(Color.FromArgb(110, 145, 192, 240));
        var textPrimary = new SolidColorBrush(Color.FromRgb(242, 246, 252));
        var textSecondary = new SolidColorBrush(Color.FromRgb(166, 180, 202));
        var dividerBrush = new SolidColorBrush(Color.FromArgb(46, 255, 255, 255));

        var rootBorder = new Border
        {
            Margin = new Thickness(10),
            Padding = new Thickness(16),
            CornerRadius = new CornerRadius(14),
            Background = cardBg,
            BorderBrush = borderBrush,
            BorderThickness = new Thickness(1),
            Effect = new DropShadowEffect
            {
                Color = Colors.Black,
                Opacity = 0.42,
                BlurRadius = 18,
                ShadowDepth = 4
            }
        };

        var stack = new StackPanel { Orientation = Orientation.Vertical };

        // 1. Header
        var header = new Grid { Margin = new Thickness(0, 0, 0, 10) };
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var badge = new Border
        {
            Width = 32,
            Height = 32,
            CornerRadius = new CornerRadius(8),
            Margin = new Thickness(0, 0, 10, 0),
            Background = new LinearGradientBrush(
                Color.FromRgb(64, 143, 235),
                Color.FromRgb(115, 199, 250),
                45),
            Child = new TextBlock
            {
                Text = "❄",
                FontSize = 17,
                Foreground = Brushes.White,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center
            }
        };
        Grid.SetColumn(badge, 0);
        header.Children.Add(badge);

        var titleStack = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
        titleStack.Children.Add(new TextBlock
        {
            Text = "SnowDesk",
            FontSize = 14.5,
            FontWeight = FontWeights.SemiBold,
            Foreground = textPrimary
        });
        _statusLabel = new TextBlock
        {
            FontSize = 11.5,
            Foreground = textSecondary,
            Margin = new Thickness(0, 1, 0, 0)
        };
        titleStack.Children.Add(_statusLabel);
        Grid.SetColumn(titleStack, 1);
        header.Children.Add(titleStack);

        _pauseBtn = MakeActionButton("⏸", 34, 28, () => _preferences.IsPaused = !_preferences.IsPaused);
        _pauseBtn.ToolTip = "일시정지 / 재개 (Ctrl+Shift+P)";
        Grid.SetColumn(_pauseBtn, 2);
        header.Children.Add(_pauseBtn);
        stack.Children.Add(header);

        stack.Children.Add(MakeDivider(dividerBrush));

        // 2. Quick Modes (Play Mode + Layer Mode)
        var modeGrid = new Grid { Margin = new Thickness(0, 8, 0, 8) };
        modeGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        modeGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(8) });
        modeGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        _playModeToggle = new ToggleButton
        {
            Content = "✋ 눈놀이 모드",
            Height = 30,
            FontSize = 12,
            FontWeight = FontWeights.Medium,
            Foreground = textPrimary,
            Background = new SolidColorBrush(Color.FromArgb(45, 255, 255, 255)),
            BorderBrush = new SolidColorBrush(Color.FromArgb(80, 150, 200, 250)),
            BorderThickness = new Thickness(1),
            Cursor = System.Windows.Input.Cursors.Hand,
            ToolTip = "클릭을 눈 인터랙션에 전용 할당합니다 (Ctrl+Shift+S)"
        };
        _playModeToggle.Click += (_, _) =>
        {
            if (!_isSyncing) _preferences.IsPlayMode = _playModeToggle.IsChecked == true;
        };
        Grid.SetColumn(_playModeToggle, 0);
        modeGrid.Children.Add(_playModeToggle);

        var layerPanel = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        _overWindowsRadio = MakeChipRadio("창 위", "LayerGroup", () => _preferences.BehindWindows = false);
        _behindWindowsRadio = MakeChipRadio("배경만", "LayerGroup", () => _preferences.BehindWindows = true);
        layerPanel.Children.Add(_overWindowsRadio);
        layerPanel.Children.Add(_behindWindowsRadio);
        Grid.SetColumn(layerPanel, 2);
        modeGrid.Children.Add(layerPanel);
        stack.Children.Add(modeGrid);

        stack.Children.Add(MakeDivider(dividerBrush));

        // 3. Weather controls
        stack.Children.Add(MakeSectionLabel("강설량", textPrimary));
        var intPanel = new UniformGrid { Columns = 4, Margin = new Thickness(0, 4, 0, 10) };
        SnowIntensity[] intensities = { SnowIntensity.Light, SnowIntensity.Medium, SnowIntensity.Heavy, SnowIntensity.Blizzard };
        for (int i = 0; i < intensities.Length; i++)
        {
            var level = intensities[i];
            var rb = MakeChipRadio(level.Label(), "IntensityGroup", () => _preferences.Intensity = level);
            _intensityRadios[i] = rb;
            intPanel.Children.Add(rb);
        }
        stack.Children.Add(intPanel);

        var windHeader = new DockPanel { Margin = new Thickness(0, 0, 0, 2) };
        windHeader.Children.Add(new TextBlock { Text = "바람", FontSize = 12, FontWeight = FontWeights.Medium, Foreground = textPrimary });
        _windValueLabel = new TextBlock { FontSize = 11.5, Foreground = textSecondary, HorizontalAlignment = HorizontalAlignment.Right };
        DockPanel.SetDock(_windValueLabel, Dock.Right);
        windHeader.Children.Add(_windValueLabel);
        stack.Children.Add(windHeader);

        _windSlider = new Slider
        {
            Minimum = -1.0,
            Maximum = 1.0,
            TickFrequency = 0.1,
            Margin = new Thickness(0, 2, 0, 10)
        };
        _windSlider.ValueChanged += (_, e) =>
        {
            if (!_isSyncing) _preferences.WindStrength = e.NewValue;
        };
        stack.Children.Add(_windSlider);

        stack.Children.Add(MakeSectionLabel("최대 적설 높이", textPrimary));
        var depthPanel = new UniformGrid { Columns = 3, Margin = new Thickness(0, 4, 0, 8) };
        SnowDepthPreset[] depths = { SnowDepthPreset.Shallow, SnowDepthPreset.Normal, SnowDepthPreset.Deep };
        for (int i = 0; i < depths.Length; i++)
        {
            var preset = depths[i];
            var rb = MakeChipRadio(preset.Label(), "DepthGroup", () => _preferences.MaxSnowDepth = preset);
            _depthRadios[i] = rb;
            depthPanel.Children.Add(rb);
        }
        stack.Children.Add(depthPanel);

        stack.Children.Add(MakeDivider(dividerBrush));

        // 4. Quick Action buttons
        var actionGrid = new UniformGrid { Columns = 3, Margin = new Thickness(0, 8, 0, 8) };
        var summonBtn = MakeActionButton("⚪ 눈덩이", 0, 28, onSummonSnowball);
        summonBtn.Margin = new Thickness(0, 0, 4, 0);
        var meltBtn = MakeActionButton("☀ 녹이기", 0, 28, onMeltSnow);
        meltBtn.Margin = new Thickness(2, 0, 2, 0);
        var clearBtn = MakeActionButton("🗑 치우기", 0, 28, onClearSnow);
        clearBtn.Margin = new Thickness(4, 0, 0, 0);
        actionGrid.Children.Add(summonBtn);
        actionGrid.Children.Add(meltBtn);
        actionGrid.Children.Add(clearBtn);
        stack.Children.Add(actionGrid);

        stack.Children.Add(MakeDivider(dividerBrush));

        // 5. Sound & System options
        var soundRow = new DockPanel { Margin = new Thickness(0, 8, 0, 6) };
        _soundCheck = new CheckBox
        {
            Content = "효과음",
            Foreground = textPrimary,
            FontSize = 12,
            VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(0, 0, 10, 0)
        };
        _soundCheck.Click += (_, _) =>
        {
            if (!_isSyncing) _preferences.SoundEnabled = _soundCheck.IsChecked == true;
        };
        soundRow.Children.Add(_soundCheck);

        _volumeSlider = new Slider
        {
            Minimum = 0.0,
            Maximum = 1.0,
            VerticalAlignment = VerticalAlignment.Center
        };
        _volumeSlider.ValueChanged += (_, e) =>
        {
            if (!_isSyncing) _preferences.SoundVolume = e.NewValue;
        };
        soundRow.Children.Add(_volumeSlider);
        stack.Children.Add(soundRow);

        _autoPauseFsCheck = new CheckBox
        {
            Content = "전체화면 앱 실행 시 자동 절전",
            Foreground = textPrimary,
            FontSize = 11.5,
            Margin = new Thickness(0, 2, 0, 4)
        };
        _autoPauseFsCheck.Click += (_, _) =>
        {
            if (!_isSyncing) _preferences.AutoPauseFullScreen = _autoPauseFsCheck.IsChecked == true;
        };
        stack.Children.Add(_autoPauseFsCheck);

        _lowPowerCheck = new CheckBox
        {
            Content = "배터리 절약 모드 시 프레임 절감 (30fps)",
            Foreground = textPrimary,
            FontSize = 11.5,
            Margin = new Thickness(0, 2, 0, 8)
        };
        _lowPowerCheck.Click += (_, _) =>
        {
            if (!_isSyncing) _preferences.LowPowerThrottling = _lowPowerCheck.IsChecked == true;
        };
        stack.Children.Add(_lowPowerCheck);

        stack.Children.Add(MakeDivider(dividerBrush));

        // 6. Tips & Quit
        var tips = new TextBlock
        {
            Text = "조작 팁\n• 커서로 쌓인 눈을 쓸면 눈이 밀리고 눈덩이가 굴러요\n• 눈덩이를 잡아 다른 눈덩이 위에 올리면 눈사람 완성!\n• Alt+드래그로 바로 뭉치기 · 눈사람 우클릭 꾸미기\n• 단축키: Ctrl+Shift+S 눈놀이 · P 일시정지 · C 녹이기",
            FontSize = 10.5,
            Foreground = textSecondary,
            TextWrapping = TextWrapping.Wrap,
            Margin = new Thickness(0, 8, 0, 8),
            LineHeight = 16
        };
        stack.Children.Add(tips);

        var quitBtn = new Button
        {
            Content = "SnowDesk 종료",
            HorizontalAlignment = HorizontalAlignment.Right,
            Background = Brushes.Transparent,
            BorderThickness = new Thickness(0),
            Foreground = new SolidColorBrush(Color.FromRgb(255, 118, 118)),
            FontSize = 11.5,
            FontWeight = FontWeights.SemiBold,
            Cursor = System.Windows.Input.Cursors.Hand
        };
        quitBtn.Click += (_, _) => onQuit();
        stack.Children.Add(quitBtn);

        rootBorder.Child = stack;
        Content = rootBorder;

        _preferences.PropertyChanged += OnPrefsChanged;
        SyncFromPreferences();
    }

    public void ShowNearTray()
    {
        SyncFromPreferences();
        var workArea = SystemParameters.WorkArea;
        UpdateLayout();
        Left = Math.Max(workArea.Left + 8, workArea.Right - Width - 8);
        Top = Math.Max(workArea.Top + 8, workArea.Bottom - ActualHeight - 8);
        if (ActualHeight <= 1)
        {
            // Initial estimate before first layout pass
            Top = Math.Max(workArea.Top + 8, workArea.Bottom - 540);
        }
        Show();
        Activate();
        UpdateLayout();
        Top = Math.Max(workArea.Top + 8, workArea.Bottom - ActualHeight - 8);
    }

    private void OnPrefsChanged(object? sender, PropertyChangedEventArgs e)
    {
        Dispatcher.BeginInvoke(SyncFromPreferences);
    }

    private void SyncFromPreferences()
    {
        _isSyncing = true;
        try
        {
            _statusLabel.Text = GetStatusText();
            _pauseBtn.Content = _preferences.IsPaused ? "▶" : "⏸";
            _playModeToggle.IsChecked = _preferences.IsPlayMode;
            _playModeToggle.Background = _preferences.IsPlayMode
                ? new SolidColorBrush(Color.FromArgb(190, 56, 138, 232))
                : new SolidColorBrush(Color.FromArgb(45, 255, 255, 255));

            _overWindowsRadio.IsChecked = !_preferences.BehindWindows;
            _behindWindowsRadio.IsChecked = _preferences.BehindWindows;

            _intensityRadios[(int)_preferences.Intensity].IsChecked = true;
            _windSlider.Value = _preferences.WindStrength;
            _windValueLabel.Text = FormatWind(_preferences.WindStrength);
            _depthRadios[(int)_preferences.MaxSnowDepth].IsChecked = true;

            _soundCheck.IsChecked = _preferences.SoundEnabled;
            _volumeSlider.Value = _preferences.SoundVolume;
            _volumeSlider.IsEnabled = _preferences.SoundEnabled;
            _autoPauseFsCheck.IsChecked = _preferences.AutoPauseFullScreen;
            _lowPowerCheck.IsChecked = _preferences.LowPowerThrottling;
        }
        finally
        {
            _isSyncing = false;
        }
    }

    private string GetStatusText()
    {
        if (_preferences.IsPaused) return "일시정지됨";
        if (_preferences.IsAutoPausedByFullScreen) return "전체화면 앱 감지 — 자동 절전";
        if (_preferences.IsPlayMode) return "눈놀이 모드 활성 중";
        if (_preferences.IsMelting) return "눈이 서서히 녹는 중...";
        return $"눈덩이 {_preferences.ActiveSnowballCount} · 눈사람 {_preferences.ActiveSnowmanCount}";
    }

    private static string FormatWind(double w)
    {
        if (Math.Abs(w) < 0.08) return "고요함";
        int pct = (int)(Math.Abs(w) * 100);
        return w > 0 ? $"우풍 {pct}%" : $"좌풍 {pct}%";
    }

    private static Border MakeDivider(Brush brush) => new()
    {
        Height = 1,
        Background = brush,
        Margin = new Thickness(0, 2, 0, 2)
    };

    private static TextBlock MakeSectionLabel(string text, Brush fg) => new()
    {
        Text = text,
        FontSize = 12,
        FontWeight = FontWeights.Medium,
        Foreground = fg,
        Margin = new Thickness(0, 6, 0, 2)
    };

    private static Button MakeActionButton(string text, double width, double height, Action onClick)
    {
        var btn = new Button
        {
            Content = text,
            Height = height,
            FontSize = 11.5,
            FontWeight = FontWeights.Medium,
            Foreground = Brushes.White,
            Background = new SolidColorBrush(Color.FromArgb(50, 255, 255, 255)),
            BorderBrush = new SolidColorBrush(Color.FromArgb(75, 160, 200, 240)),
            BorderThickness = new Thickness(1),
            Cursor = System.Windows.Input.Cursors.Hand
        };
        if (width > 0) btn.Width = width;
        btn.Click += (_, _) => onClick();
        return btn;
    }

    private RadioButton MakeChipRadio(string label, string group, Action onSelected)
    {
        var rb = new RadioButton
        {
            Content = label,
            GroupName = group,
            Foreground = Brushes.White,
            FontSize = 11.5,
            Margin = new Thickness(2),
            VerticalAlignment = VerticalAlignment.Center,
            Cursor = System.Windows.Input.Cursors.Hand
        };
        rb.Checked += (_, _) =>
        {
            if (!_isSyncing) onSelected();
        };
        return rb;
    }
}
