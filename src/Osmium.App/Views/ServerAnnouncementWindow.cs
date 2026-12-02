using Microsoft.UI;
using Microsoft.UI.Text;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Osmium.App.Helpers;
using Osmium.Core.Models;
using Windows.UI;

namespace Osmium.App.Views;

internal sealed class ServerAnnouncementWindow : Window
{
    private readonly DispatcherTimer? _countdownTimer;
    private readonly Button _closeButton;
    private readonly TextBlock? _countdownHint;
    private int _remainingSeconds;
    private bool _forceClosing;

    public bool CompletedByUser
    {
        get;
        private set;
    }

    public ServerAnnouncementWindow(ServerAnnouncement announcement, ElementTheme? theme)
    {
        bool isImportant = announcement.Important && announcement.CloseDelaySec > 0;
        _remainingSeconds = isImportant ? Math.Clamp(announcement.CloseDelaySec, 1, 60) : 0;

        Title = isImportant ? "Osmium - 重要公告" : "Osmium - 系统公告";

        bool isDark = theme == ElementTheme.Dark ||
                      (theme != ElementTheme.Light &&
                       Application.Current.RequestedTheme == ApplicationTheme.Dark);

        var badgeBg = isImportant
            ? new SolidColorBrush(Color.FromArgb(40, 232, 65, 66))
            : new SolidColorBrush(Color.FromArgb(36, 0, 120, 212));
        var badgeFg = isImportant
            ? new SolidColorBrush(isDark ? Color.FromArgb(255, 255, 138, 128) : Color.FromArgb(255, 198, 40, 40))
            : new SolidColorBrush(isDark ? Color.FromArgb(255, 118, 199, 255) : Color.FromArgb(255, 0, 95, 184));

        var badge = new Border
        {
            Background = badgeBg,
            CornerRadius = new CornerRadius(999),
            Padding = new Thickness(10, 3, 10, 3),
            HorizontalAlignment = HorizontalAlignment.Left,
            Child = new TextBlock
            {
                Text = isImportant ? "重要公告" : "系统公告",
                FontSize = 12,
                FontWeight = FontWeights.SemiBold,
                Foreground = badgeFg
            }
        };

        var heading = new TextBlock
        {
            Text = announcement.Title,
            FontSize = 21,
            FontWeight = FontWeights.SemiBold,
            TextWrapping = TextWrapping.Wrap
        };

        var headerStack = new StackPanel { Spacing = 8 };
        headerStack.Children.Add(badge);
        headerStack.Children.Add(heading);

        var contentText = new TextBlock
        {
            Text = announcement.Content,
            FontSize = 14,
            LineHeight = 22,
            TextWrapping = TextWrapping.Wrap,
            IsTextSelectionEnabled = true
        };
        var scroll = new ScrollViewer
        {
            Content = contentText,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto
        };

        _closeButton = new Button
        {
            MinWidth = 120,
            HorizontalAlignment = HorizontalAlignment.Right,
            IsEnabled = _remainingSeconds <= 0,
            Content = FormatCloseLabel(_remainingSeconds)
        };
        if (Application.Current.Resources.TryGetValue("AccentButtonStyle", out object? accentStyleObj) &&
            accentStyleObj is Style accentStyle)
        {
            _closeButton.Style = accentStyle;
        }

        _closeButton.Click += (_, _) =>
        {
            if (_remainingSeconds > 0) return;
            CompletedByUser = true;
            Close();
        };

        var footer = new Grid
        {
            ColumnDefinitions =
            {
                new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) },
                new ColumnDefinition { Width = GridLength.Auto }
            }
        };
        if (isImportant)
        {
            _countdownHint = new TextBlock
            {
                Text = $"请先阅读此重要公告，{_remainingSeconds} 秒后可关闭",
                FontSize = 12,
                Opacity = 0.72,
                VerticalAlignment = VerticalAlignment.Center,
                TextWrapping = TextWrapping.Wrap
            };
            footer.Children.Add(_countdownHint);
        }

        Grid.SetColumn(_closeButton, 1);
        footer.Children.Add(_closeButton);

        var body = new Grid
        {
            RequestedTheme = theme ?? ElementTheme.Default,
            Padding = new Thickness(24),
            RowSpacing = 14,
            RowDefinitions =
            {
                new RowDefinition { Height = GridLength.Auto },
                new RowDefinition { Height = new GridLength(1, GridUnitType.Star) },
                new RowDefinition { Height = GridLength.Auto }
            }
        };
        Grid.SetRow(headerStack, 0);
        Grid.SetRow(scroll, 1);
        Grid.SetRow(footer, 2);
        body.Children.Add(headerStack);
        body.Children.Add(scroll);
        body.Children.Add(footer);
        Content = body;

        try
        {
            string iconPath = Path.Combine(AppContext.BaseDirectory, "Assets", "osmium.ico");
            if (File.Exists(iconPath))
            {
                AppWindow.SetIcon(iconPath);
            }
        }
        catch
        {
        }

        if (AppWindow.Presenter is OverlappedPresenter presenter)
        {
            presenter.IsMaximizable = false;
            presenter.IsMinimizable = !isImportant;
            presenter.IsResizable = false;
            if (isImportant)
            {
                presenter.IsAlwaysOnTop = true;
            }
        }

        WindowManagerHelper.ResizeWithDpi(AppWindow, this, 500, 400);
        WindowManagerHelper.CenterWindowOnScreen(AppWindow, 500, 400);

        try
        {
            ImmersiveWindowHelper.ApplyDialogFrame(this, isDark);
        }
        catch
        {
        }

        AppWindow.Closing += (_, args) =>
        {
            if (_remainingSeconds > 0 && !_forceClosing)
            {
                args.Cancel = true;
                return;
            }

            if (!_forceClosing)
            {
                CompletedByUser = true;
            }
        };

        Closed += (_, _) =>
        {
            _countdownTimer?.Stop();
        };

        if (_remainingSeconds > 0)
        {
            _countdownTimer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(1) };
            _countdownTimer.Tick += (_, _) =>
            {
                _remainingSeconds = Math.Max(0, _remainingSeconds - 1);
                _closeButton.Content = FormatCloseLabel(_remainingSeconds);
                if (_remainingSeconds <= 0)
                {
                    _countdownTimer.Stop();
                    _closeButton.IsEnabled = true;
                    if (_countdownHint != null)
                    {
                        _countdownHint.Text = "阅读倒计时已结束，现在可以关闭公告";
                    }
                }
                else if (_countdownHint != null)
                {
                    _countdownHint.Text = $"请先阅读此重要公告，{_remainingSeconds} 秒后可关闭";
                }
            };
            _countdownTimer.Start();
        }
    }

    public void ForceClose()
    {
        _forceClosing = true;
        _countdownTimer?.Stop();
        try
        {
            Close();
        }
        catch
        {
        }
    }

    private static string FormatCloseLabel(int remainingSeconds) =>
        remainingSeconds > 0 ? $"关闭 ({remainingSeconds}s)" : "我知道了";
}