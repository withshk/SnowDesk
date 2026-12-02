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
/// Supports both Snow mode (snowplows, snowballs, snowmen) and Rain mode (glass droplets, reflections, lightning toggle, wipe).
/// </summary>
public sealed class ControlPanelWindow : Window
{
    private readonly SnowPreferences _preferences;
    private readonly Border _headerBadge;
    private readonly TextBlock _headerIcon;
    private readonly TextBlock _statusLabel;
    private readonly Button _pauseBtn;

    private readonly RadioButton _snowModeRadio;
    private readonly RadioButton _rainModeRadio;

    private readonly ToggleButton _playModeToggle;
    private readonly ToggleButton _lightningToggle;
    private readonly RadioButton _overWindowsRadio;
    private readonly RadioButton _behindWindowsRadio;

    private readonly TextBlock _intensityLabel;
    private readonly RadioButton[] _intensityRadios = new RadioButton[4];
    private readonly Slider _windSlider;
    private readonly TextBlock _windValueLabel;

    private readonly StackPanel _snowDepthSection;
    private readonly RadioButton[] _depthRadios = new RadioButton[3];
    private readonly RadioButton[] _dropLimitRadios = new RadioButton[4];

    private readonly StackPanel _snowActionsPanel;
    private readonly Grid _rainActionsPanel;
    private readonly Button _triggerLightningBtn;

    private readonly CheckBox _soundCheck;
    private readonly Slider _volumeSlider;
    private readonly CheckBox _windowBottomSnowCheck;
    private readonly CheckBox _cursorPushSnowballsCheck;
    private readonly CheckBox _autoPauseFsCheck;
    private readonly CheckBox _lowPowerCheck;
    private readonly TextBlock _tipsText;

    private bool _isSyncing;

    public ControlPanelWindow(
        SnowPreferences preferences,
        Action onSummonSnowball,
        Action onPlaceSnowplow,
        Action onTriggerLightning,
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
        Width = 336;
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

        _headerIcon = new TextBlock
        {
            Text = "❄",
            FontSize = 17,
            Foreground = Brushes.White,
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center
        };
        _headerBadge = new Border
        {
            Width = 32,
            Height = 32,
            CornerRadius = new CornerRadius(8),
            Margin = new Thickness(0, 0, 10, 0),
            Background = new LinearGradientBrush(Color.FromRgb(64, 143, 235), Color.FromRgb(115, 199, 250), 45),
            Child = _headerIcon
        };
        Grid.SetColumn(_headerBadge, 0);
        header.Children.Add(_headerBadge);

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

        // 1.5 Weather Mode Switcher (Snow / Rain)
        var weatherGrid = new UniformGrid { Columns = 2, Margin = new Thickness(0, 0, 0, 8) };
        _snowModeRadio = MakeChipRadio("❄️ 눈", "WeatherGroup", () => _preferences.WeatherMode = WeatherMode.Snow);
        _rainModeRadio = MakeChipRadio("🌧️ 비", "WeatherGroup", () => _preferences.WeatherMode = WeatherMode.Rain);
        weatherGrid.Children.Add(_snowModeRadio);
        weatherGrid.Children.Add(_rainModeRadio);
        stack.Children.Add(weatherGrid);

        stack.Children.Add(MakeDivider(dividerBrush));

        // 2. Quick Modes (Play Mode / Lightning Toggle + Layer Mode)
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

        _lightningToggle = new ToggleButton
        {
            Content = "⚡ 번개 켜짐",
            Height = 30,
            FontSize = 12,
            FontWeight = FontWeights.Medium,
            Foreground = textPrimary,
            Background = new SolidColorBrush(Color.FromArgb(165, 92, 102, 224)),
            BorderBrush = new SolidColorBrush(Color.FromArgb(110, 165, 175, 255)),
            BorderThickness = new Thickness(1),
            Cursor = System.Windows.Input.Cursors.Hand,
            ToolTip = "비 모드에서 자동 천둥·번개 효과를 켜거나 끕니다"
        };
        _lightningToggle.Click += (_, _) =>
        {
            if (!_isSyncing) _preferences.LightningEnabled = _lightningToggle.IsChecked == true;
        };
        Grid.SetColumn(_lightningToggle, 0);
        modeGrid.Children.Add(_lightningToggle);

        var layerPanel = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        _overWindowsRadio = MakeChipRadio("창 위", "LayerGroup", () => _preferences.BehindWindows = false);
        _behindWindowsRadio = MakeChipRadio("배경만", "LayerGroup", () => _preferences.BehindWindows = true);
        layerPanel.Children.Add(_overWindowsRadio);
        layerPanel.Children.Add(_behindWindowsRadio);
        Grid.SetColumn(layerPanel, 2);
        modeGrid.Children.Add(layerPanel);
        stack.Children.Add(modeGrid);

        stack.Children.Add(MakeDivider(dividerBrush));

        // 3. Weather Sliders
        _intensityLabel = MakeSectionLabel("강설량", textPrimary);
        stack.Children.Add(_intensityLabel);
        var intPanel = new UniformGrid { Columns = 4, Margin = new Thickness(0, 4, 0, 10) };
        SnowIntensity[] intensities = { SnowIntensity.Light, SnowIntensity.Medium, SnowIntensity.Heavy, SnowIntensity.Blizzard };
        for (int i = 0; i < intensities.Length; i++)
        {
            var level = intensities[i];
            var rb = MakeChipRadio(level.Label(WeatherMode.Snow), "IntensityGroup", () => _preferences.Intensity = level);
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

        _snowDepthSection = new StackPanel();
        _snowDepthSection.Children.Add(MakeSectionLabel("최대 적설 높이", textPrimary));
        var depthPanel = new UniformGrid { Columns = 3, Margin = new Thickness(0, 4, 0, 8) };
        SnowDepthPreset[] depths = { SnowDepthPreset.Shallow, SnowDepthPreset.Normal, SnowDepthPreset.Deep };
        for (int i = 0; i < depths.Length; i++)
        {
            var preset = depths[i];
            var rb = MakeChipRadio(preset.Label(), "DepthGroup", () => _preferences.MaxSnowDepth = preset);
            _depthRadios[i] = rb;
            depthPanel.Children.Add(rb);
        }
        _snowDepthSection.Children.Add(depthPanel);

        _snowDepthSection.Children.Add(MakeSectionLabel("창 낙하 눈 개수", textPrimary));
        var dropPanel = new UniformGrid { Columns = 4, Margin = new Thickness(0, 4, 0, 8) };
        WindowDropLimitPreset[] drops = { WindowDropLimitPreset.Low, WindowDropLimitPreset.Normal, WindowDropLimitPreset.High, WindowDropLimitPreset.Unlimited };
        for (int i = 0; i < drops.Length; i++)
        {
            var preset = drops[i];
            var rb = MakeChipRadio(preset.Label(), "DropLimitGroup", () => _preferences.WindowDropLimit = preset);
            _dropLimitRadios[i] = rb;
            dropPanel.Children.Add(rb);
        }
        _snowDepthSection.Children.Add(dropPanel);
        stack.Children.Add(_snowDepthSection);

        stack.Children.Add(MakeDivider(dividerBrush));

        // 4. Quick Action buttons (Snow vs Rain)
        _snowActionsPanel = new StackPanel { Margin = new Thickness(0, 8, 0, 8) };
        var snowRow1 = new UniformGrid { Columns = 2, Margin = new Thickness(0, 0, 0, 6) };
        var plowBtn = MakeActionButton("🚜 제설차 놓기", 0, 29, () => { Hide(); onPlaceSnowplow(); });
        plowBtn.Background = new SolidColorBrush(Color.FromArgb(200, 224, 118, 36));
        plowBtn.BorderBrush = new SolidColorBrush(Color.FromArgb(140, 255, 192, 112));
        plowBtn.Margin = new Thickness(0, 0, 4, 0);
        plowBtn.ToolTip = "제설차를 원하는 창·작업표시줄·바닥 위에 내려놓아 눈을 치웁니다 (Ctrl+Shift+T)";

        var summonBtn = MakeActionButton("⚪ 눈덩이", 0, 29, onSummonSnowball);
        summonBtn.Margin = new Thickness(4, 0, 0, 0);
        snowRow1.Children.Add(plowBtn);
        snowRow1.Children.Add(summonBtn);
        _snowActionsPanel.Children.Add(snowRow1);

        var snowRow2 = new UniformGrid { Columns = 2 };
        var meltBtn = MakeActionButton("☀ 녹이기", 0, 28, onMeltSnow);
        meltBtn.Margin = new Thickness(0, 0, 4, 0);
        var clearBtn = MakeActionButton("🗑 모두 치우기", 0, 28, onClearSnow);
        clearBtn.Margin = new Thickness(4, 0, 0, 0);
        snowRow2.Children.Add(meltBtn);
        snowRow2.Children.Add(clearBtn);
        _snowActionsPanel.Children.Add(snowRow2);
        stack.Children.Add(_snowActionsPanel);

        _rainActionsPanel = new Grid { Margin = new Thickness(0, 8, 0, 8) };
        _rainActionsPanel.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        _rainActionsPanel.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(8) });
        _rainActionsPanel.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

        _triggerLightningBtn = MakeActionButton("⚡ 번개 치기", 0, 30, onTriggerLightning);
        _triggerLightningBtn.Background = new SolidColorBrush(Color.FromArgb(200, 88, 98, 220));
        _triggerLightningBtn.BorderBrush = new SolidColorBrush(Color.FromArgb(140, 165, 175, 255));
        Grid.SetColumn(_triggerLightningBtn, 0);
        _rainActionsPanel.Children.Add(_triggerLightningBtn);

        var wipeBtn = MakeActionButton("💧 물기 닦기", 0, 30, onClearSnow);
        wipeBtn.ToolTip = "창 위의 물방울과 습기 반사를 깨끗이 닦아냅니다 (Ctrl+Shift+C)";
        Grid.SetColumn(wipeBtn, 2);
        _rainActionsPanel.Children.Add(wipeBtn);
        stack.Children.Add(_rainActionsPanel);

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

        _windowBottomSnowCheck = new CheckBox
        {
            Content = "창 아래 테두리에도 눈 쌓기",
            Foreground = textPrimary,
            FontSize = 11.5,
            Margin = new Thickness(0, 2, 0, 4),
            ToolTip = "열린 창 하단 테두리에도 눈이 쌓이고 양 끝에서 자연스럽게 흘러내립니다"
        };
        _windowBottomSnowCheck.Click += (_, _) =>
        {
            if (!_isSyncing) _preferences.AccumulateOnWindowBottoms = _windowBottomSnowCheck.IsChecked == true;
        };
        stack.Children.Add(_windowBottomSnowCheck);

        _cursorPushSnowballsCheck = new CheckBox
        {
            Content = "커서로 눈덩이 밀어 굴리기",
            Foreground = textPrimary,
            FontSize = 11.5,
            Margin = new Thickness(0, 2, 0, 4),
            ToolTip = "켜면 커서만 스쳐도 눈덩이가 굴러가고, 끄면 커서를 올릴 때 멈춰서 클릭으로 잡기 쉬워집니다"
        };
        _cursorPushSnowballsCheck.Click += (_, _) =>
        {
            if (!_isSyncing) _preferences.CursorPushSnowballs = _cursorPushSnowballsCheck.IsChecked == true;
        };
        stack.Children.Add(_cursorPushSnowballsCheck);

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
        _tipsText = new TextBlock
        {
            FontSize = 10.5,
            Foreground = textSecondary,
            TextWrapping = TextWrapping.Wrap,
            Margin = new Thickness(0, 8, 0, 8),
            LineHeight = 16
        };
        stack.Children.Add(_tipsText);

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
            Top = Math.Max(workArea.Top + 8, workArea.Bottom - 560);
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
            bool isRain = _preferences.WeatherMode == WeatherMode.Rain;

            _headerIcon.Text = isRain ? "🌧" : "❄";
            _headerBadge.Background = isRain
                ? new LinearGradientBrush(Color.FromRgb(61, 87, 148), Color.FromRgb(92, 143, 204), 45)
                : new LinearGradientBrush(Color.FromRgb(64, 143, 235), Color.FromRgb(115, 199, 250), 45);

            _statusLabel.Text = GetStatusText();
            _pauseBtn.Content = _preferences.IsPaused ? "▶" : "⏸";

            _snowModeRadio.IsChecked = !isRain;
            _rainModeRadio.IsChecked = isRain;

            _playModeToggle.Visibility = isRain ? Visibility.Collapsed : Visibility.Visible;
            _lightningToggle.Visibility = isRain ? Visibility.Visible : Visibility.Collapsed;

            _playModeToggle.IsChecked = _preferences.IsPlayMode;
            _playModeToggle.Background = _preferences.IsPlayMode
                ? new SolidColorBrush(Color.FromArgb(190, 56, 138, 232))
                : new SolidColorBrush(Color.FromArgb(45, 255, 255, 255));

            _lightningToggle.IsChecked = _preferences.LightningEnabled;
            _lightningToggle.Content = _preferences.LightningEnabled ? "⚡ 번개 켜짐" : "⚡ 번개 꺼짐";
            _lightningToggle.Background = _preferences.LightningEnabled
                ? new SolidColorBrush(Color.FromArgb(180, 92, 102, 224))
                : new SolidColorBrush(Color.FromArgb(45, 255, 255, 255));

            _triggerLightningBtn.IsEnabled = _preferences.LightningEnabled;
            _triggerLightningBtn.Opacity = _preferences.LightningEnabled ? 1.0 : 0.45;
            _triggerLightningBtn.ToolTip = _preferences.LightningEnabled
                ? "지금 바로 하늘에 번개와 천둥 소리를 울립니다"
                : "번개가 꺼져 있습니다 (위에서 '번개 켜짐'으로 전환하세요)";

            _overWindowsRadio.IsChecked = !_preferences.BehindWindows;
            _behindWindowsRadio.IsChecked = _preferences.BehindWindows;

            _intensityLabel.Text = isRain ? "강수량" : "강설량";
            SnowIntensity[] intensities = { SnowIntensity.Light, SnowIntensity.Medium, SnowIntensity.Heavy, SnowIntensity.Blizzard };
            for (int i = 0; i < intensities.Length; i++)
                _intensityRadios[i].Content = intensities[i].Label(_preferences.WeatherMode);
            _intensityRadios[(int)_preferences.Intensity].IsChecked = true;

            _windSlider.Value = _preferences.WindStrength;
            _windValueLabel.Text = FormatWind(_preferences.WindStrength);

            _snowDepthSection.Visibility = isRain ? Visibility.Collapsed : Visibility.Visible;
            _depthRadios[(int)_preferences.MaxSnowDepth].IsChecked = true;
            _dropLimitRadios[(int)_preferences.WindowDropLimit].IsChecked = true;

            _snowActionsPanel.Visibility = isRain ? Visibility.Collapsed : Visibility.Visible;
            _rainActionsPanel.Visibility = isRain ? Visibility.Visible : Visibility.Collapsed;

            _soundCheck.Content = isRain ? "빗소리·효과음" : "효과음";
            _soundCheck.IsChecked = _preferences.SoundEnabled;
            _volumeSlider.Value = _preferences.SoundVolume;
            _volumeSlider.IsEnabled = _preferences.SoundEnabled;
            _windowBottomSnowCheck.Visibility = isRain ? Visibility.Collapsed : Visibility.Visible;
            _windowBottomSnowCheck.IsChecked = _preferences.AccumulateOnWindowBottoms;
            _windowBottomSnowCheck.IsEnabled = !_preferences.BehindWindows;
            _windowBottomSnowCheck.Opacity = _preferences.BehindWindows ? 0.5 : 1.0;
            _cursorPushSnowballsCheck.Visibility = isRain ? Visibility.Collapsed : Visibility.Visible;
            _cursorPushSnowballsCheck.IsChecked = _preferences.CursorPushSnowballs;
            _autoPauseFsCheck.IsChecked = _preferences.AutoPauseFullScreen;
            _lowPowerCheck.IsChecked = _preferences.LowPowerThrottling;

            _tipsText.Text = isRain
                ? "조작 팁\n• 창에 빗방울과 유리 광택 반사가 맺히고 줄줄 흘러내려요\n• 창 위 물방울을 커서로 쓱 닦아내거나 빗속을 휘저을 수 있어요\n• '물기 닦기'(Ctrl+Shift+C)로 화면 전체 물기를 한 번에 닦습니다"
                : "조작 팁\n• 커서로 쌓인 눈을 쓸면 눈이 밀리고 눈덩이가 굴러요\n• 제설차 놓기(Ctrl+Shift+T) 후 클릭해 배치 · 우클릭 방향 전환\n• 눈덩이 쌓아 눈사람 완성 · Alt+드래그 뭉치기 · 우클릭 꾸미기";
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
        if (_preferences.WeatherMode == WeatherMode.Rain)
            return $"비 내리는 중 · {_preferences.Intensity.Label(WeatherMode.Rain)}";
        if (_preferences.IsPlacingSnowplow) return "제설차 놓을 위치를 클릭하세요";
        if (_preferences.IsPlayMode) return "눈놀이 모드 활성 중";
        if (_preferences.IsMelting) return "눈이 서서히 녹는 중...";
        return $"눈덩이 {_preferences.ActiveSnowballCount} · 눈사람 {_preferences.ActiveSnowmanCount} · 제설차 {_preferences.ActiveSnowplowCount}";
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
