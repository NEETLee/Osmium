using System.Runtime.InteropServices;
using System.Runtime.InteropServices.WindowsRuntime;
using Microsoft.UI;
using Microsoft.UI.Input;
using Microsoft.UI.Text;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Osmium.App.Helpers;
using Osmium.App.Services;
using Osmium.Core.Network;
using Windows.ApplicationModel.DataTransfer;
using Windows.Media.Core;
using Windows.Media.Playback;
using Windows.Storage;
using Windows.Storage.Streams;
using Windows.System;
using Windows.UI;
using Windows.UI.Core;
using WinRT.Interop;

namespace Osmium.App.Views;

internal sealed class RemoteChatWindow : Window
{
    private const int SwShow = 5;
    private const int SwRestore = 9;
    private const int DefaultWidth = 520;
    private const int DefaultHeight = 680;
    private const int MinimumWidth = 384;
    private const int MinimumHeight = 400;
    private const uint SwpNoMove = 0x0002;
    private const uint SwpNoSize = 0x0004;
    private const uint SwpShowWindow = 0x0040;
    private static readonly IntPtr HwndTopmost = new(-1);
    private static readonly IntPtr HwndNoTopmost = new(-2);

    private sealed class MessageRowRefs
    {
        public required EphemeralChatMessage Message { get; init; }
        public TextBlock? StatusText { get; set; }
        public ProgressBar? ProgressBar { get; set; }
        public TextBlock? ProgressLabel { get; set; }
        public Button? SaveButton { get; set; }
        public Button? PlayVideoButton { get; set; }
        public Button? CancelButton { get; set; }
        public Button? VoicePlayButton { get; set; }
        public TextBlock? VoiceStateLabel { get; set; }
        public Image? ImageControl { get; set; }
        public bool ImageLoaded { get; set; }
    }

    private readonly RemoteChatService _chat;
    private readonly ChatVoiceRecorder _recorder = new();
    private readonly ChatVoicePlayer _player = new();
    private readonly Dictionary<Guid, MessageRowRefs> _rowRefs = new();

    private readonly Grid _rootGrid;
    private readonly TextBlock _peerAvatarText;
    private readonly TextBlock _peerNameText;
    private readonly TextBlock _peerRoleBadgeText;
    private readonly Border _statusDot;
    private readonly TextBlock _statusText;
    private readonly Button _reconnectBtn;
    private readonly Border _noticeBanner;
    private readonly TextBlock _noticeBannerText;
    private readonly ScrollViewer _messagesScroll;
    private readonly StackPanel _messagesPanel;
    private readonly TextBlock _emptyHintText;

    private readonly Grid _composerNormalGrid;
    private readonly Grid _recordingBarGrid;
    private readonly TextBlock _recordingTimerText;
    private readonly ProgressBar _recordingLevelBar;
    private readonly TextBox _inputBox;
    private readonly Button _sendBtn;
    private readonly Button _btnFile;
    private readonly Button _btnVideo;
    private readonly Button _btnImage;
    private readonly Button _btnVoice;

    private IntPtr _hwnd;
    private bool _isDark;
    private bool _closed;
    private bool _initialBoundsApplied;
    private MediaPlayer? _activeVideoPlayer;
    private ContentDialog? _activePreviewDialog;

    public RemoteChatWindow(RemoteChatService chat, ElementTheme? theme)
    {
        _chat = chat;
        _isDark = theme == ElementTheme.Dark ||
                  (theme != ElementTheme.Light && Application.Current.RequestedTheme == ApplicationTheme.Dark);

        Title = LocalizationService.GetString("Chat_WindowTitle");

        try
        {
            SystemBackdrop = new MicaBackdrop();
        }
        catch
        {
        }

        // 1. Header Bar
        _peerAvatarText = new TextBlock
        {
            FontSize = 15,
            FontWeight = FontWeights.SemiBold,
            Foreground = new SolidColorBrush(Colors.White),
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center
        };
        var avatarCircle = new Border
        {
            Width = 36,
            Height = 36,
            CornerRadius = new CornerRadius(18),
            Background = new SolidColorBrush(Color.FromArgb(255, 0, 120, 212)),
            Child = _peerAvatarText
        };

        _peerNameText = new TextBlock
        {
            FontSize = 14.5,
            FontWeight = FontWeights.SemiBold,
            TextTrimming = TextTrimming.CharacterEllipsis,
            MaxWidth = 220,
            VerticalAlignment = VerticalAlignment.Center
        };

        _peerRoleBadgeText = new TextBlock
        {
            FontSize = 11,
            FontWeight = FontWeights.Medium,
            Foreground = new SolidColorBrush(_isDark ? Color.FromArgb(255, 130, 200, 255) : Color.FromArgb(255, 0, 95, 184))
        };
        var roleBadge = new Border
        {
            CornerRadius = new CornerRadius(6),
            Padding = new Thickness(6, 2, 6, 2),
            Background = new SolidColorBrush(Color.FromArgb(30, 0, 120, 212)),
            VerticalAlignment = VerticalAlignment.Center,
            Child = _peerRoleBadgeText
        };

        var nameRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        nameRow.Children.Add(_peerNameText);
        nameRow.Children.Add(roleBadge);

        _statusDot = new Border
        {
            Width = 8,
            Height = 8,
            CornerRadius = new CornerRadius(4),
            VerticalAlignment = VerticalAlignment.Center
        };
        _statusText = new TextBlock
        {
            FontSize = 11.5,
            Opacity = 0.78,
            VerticalAlignment = VerticalAlignment.Center
        };
        var statusRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        statusRow.Children.Add(_statusDot);
        statusRow.Children.Add(_statusText);

        var titleStack = new StackPanel { Spacing = 2, VerticalAlignment = VerticalAlignment.Center };
        titleStack.Children.Add(nameRow);
        titleStack.Children.Add(statusRow);

        _reconnectBtn = new Button
        {
            Content = LocalizationService.GetString("Chat_RetryConnect"),
            CornerRadius = new CornerRadius(6),
            Padding = new Thickness(10, 4, 10, 4),
            FontSize = 12,
            VerticalAlignment = VerticalAlignment.Center,
            Visibility = Visibility.Collapsed
        };
        _reconnectBtn.Click += async (_, _) => await _chat.OpenChatAsync(forceReconnect: true);

        var headerGrid = new Grid
        {
            Padding = new Thickness(16, 12, 16, 12),
            ColumnSpacing = 12,
            BorderThickness = new Thickness(0, 0, 0, 1),
            BorderBrush = GetDividerBrush()
        };
        headerGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        headerGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        headerGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        Grid.SetColumn(avatarCircle, 0);
        Grid.SetColumn(titleStack, 1);
        Grid.SetColumn(_reconnectBtn, 2);
        headerGrid.Children.Add(avatarCircle);
        headerGrid.Children.Add(titleStack);
        headerGrid.Children.Add(_reconnectBtn);

        // 2. Ephemeral Privacy Notice Strip
        _noticeBannerText = new TextBlock
        {
            Text = LocalizationService.GetString("Chat_EphemeralNotice"),
            FontSize = 11.5,
            Opacity = 0.85,
            TextWrapping = TextWrapping.Wrap,
            HorizontalAlignment = HorizontalAlignment.Center,
            TextAlignment = TextAlignment.Center
        };
        _noticeBanner = new Border
        {
            Padding = new Thickness(12, 6, 12, 6),
            Background = new SolidColorBrush(_isDark ? Color.FromArgb(30, 255, 255, 255) : Color.FromArgb(14, 0, 0, 0)),
            BorderThickness = new Thickness(0, 0, 0, 1),
            BorderBrush = GetDividerBrush(),
            Child = _noticeBannerText
        };

        // 3. Messages Stream
        _messagesPanel = new StackPanel
        {
            Spacing = 12,
            Padding = new Thickness(16, 14, 16, 14)
        };
        _emptyHintText = new TextBlock
        {
            Text = LocalizationService.GetString("Chat_EmptyHint"),
            FontSize = 13,
            Opacity = 0.55,
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
            TextAlignment = TextAlignment.Center,
            Margin = new Thickness(24, 48, 24, 24),
            TextWrapping = TextWrapping.Wrap
        };
        _messagesPanel.Children.Add(_emptyHintText);

        _messagesScroll = new ScrollViewer
        {
            Content = _messagesPanel,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            Background = new SolidColorBrush(_isDark ? Color.FromArgb(255, 22, 24, 29) : Color.FromArgb(255, 243, 245, 248))
        };

        // 4. Bottom Composer Area (WeChat / QQ Style)
        _btnFile = CreateToolbarButton("\uE8E5", LocalizationService.GetString("Chat_BtnFile"));
        _btnFile.Click += async (_, _) => await PickAndSendFilesAsync(ChatMessageKind.File);

        _btnVideo = CreateToolbarButton("\uE714", LocalizationService.GetString("Chat_BtnVideo"));
        _btnVideo.Click += async (_, _) => await PickAndSendFilesAsync(ChatMessageKind.Video);

        _btnImage = CreateToolbarButton("\uEB9F", LocalizationService.GetString("Chat_BtnImage"));
        _btnImage.Click += async (_, _) => await PickAndSendFilesAsync(ChatMessageKind.Image);

        _btnVoice = CreateToolbarButton("\uE720", LocalizationService.GetString("Chat_BtnVoice"));
        _btnVoice.Click += (_, _) => StartVoiceRecording();

        var toolbarRow = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 4,
            Margin = new Thickness(0, 0, 0, 6)
        };
        toolbarRow.Children.Add(_btnFile);
        toolbarRow.Children.Add(_btnVideo);
        toolbarRow.Children.Add(_btnImage);
        toolbarRow.Children.Add(_btnVoice);

        _inputBox = new TextBox
        {
            PlaceholderText = LocalizationService.GetString("Chat_InputPlaceholder"),
            AcceptsReturn = true,
            TextWrapping = TextWrapping.Wrap,
            MaxHeight = 96,
            MinHeight = 40,
            CornerRadius = new CornerRadius(8),
            FontSize = 13.5
        };
        _inputBox.PreviewKeyDown += InputBox_PreviewKeyDown;
        _inputBox.Paste += InputBox_Paste;

        _sendBtn = new Button
        {
            Content = LocalizationService.GetString("Chat_SendBtn"),
            MinWidth = 76,
            Height = 36,
            CornerRadius = new CornerRadius(8),
            VerticalAlignment = VerticalAlignment.Bottom
        };
        if (Application.Current.Resources.TryGetValue("AccentButtonStyle", out object? accentStyleObj) &&
            accentStyleObj is Style accentStyle)
        {
            _sendBtn.Style = accentStyle;
        }

        _sendBtn.Click += async (_, _) => await SendCurrentTextAsync();

        var inputRow = new Grid { ColumnSpacing = 8 };
        inputRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        inputRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        Grid.SetColumn(_inputBox, 0);
        Grid.SetColumn(_sendBtn, 1);
        inputRow.Children.Add(_inputBox);
        inputRow.Children.Add(_sendBtn);

        _composerNormalGrid = new Grid();
        _composerNormalGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        _composerNormalGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        Grid.SetRow(toolbarRow, 0);
        Grid.SetRow(inputRow, 1);
        _composerNormalGrid.Children.Add(toolbarRow);
        _composerNormalGrid.Children.Add(inputRow);

        // Inline Voice Recording Bar
        var recDot = new Border
        {
            Width = 10,
            Height = 10,
            CornerRadius = new CornerRadius(5),
            Background = new SolidColorBrush(Color.FromArgb(255, 224, 49, 49)),
            VerticalAlignment = VerticalAlignment.Center
        };
        _recordingTimerText = new TextBlock
        {
            Text = "00:00 / 01:00",
            FontSize = 13,
            FontWeight = FontWeights.SemiBold,
            VerticalAlignment = VerticalAlignment.Center,
            MinWidth = 92
        };
        _recordingLevelBar = new ProgressBar
        {
            Minimum = 0,
            Maximum = 100,
            Value = 0,
            Height = 6,
            VerticalAlignment = VerticalAlignment.Center
        };
        var cancelRecBtn = new Button
        {
            Content = LocalizationService.GetString("Chat_CancelBtn"),
            CornerRadius = new CornerRadius(6)
        };
        cancelRecBtn.Click += (_, _) => CancelVoiceRecording();

        var sendRecBtn = new Button
        {
            Content = LocalizationService.GetString("Chat_SendVoiceBtn"),
            CornerRadius = new CornerRadius(6)
        };
        if (accentStyleObj is Style accentStyle2)
        {
            sendRecBtn.Style = accentStyle2;
        }

        sendRecBtn.Click += async (_, _) => await FinishAndSendVoiceAsync();

        _recordingBarGrid = new Grid
        {
            ColumnSpacing = 10,
            Padding = new Thickness(6, 12, 6, 12),
            Visibility = Visibility.Collapsed
        };
        _recordingBarGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        _recordingBarGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        _recordingBarGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        _recordingBarGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        _recordingBarGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        Grid.SetColumn(recDot, 0);
        Grid.SetColumn(_recordingTimerText, 1);
        Grid.SetColumn(_recordingLevelBar, 2);
        Grid.SetColumn(cancelRecBtn, 3);
        Grid.SetColumn(sendRecBtn, 4);
        _recordingBarGrid.Children.Add(recDot);
        _recordingBarGrid.Children.Add(_recordingTimerText);
        _recordingBarGrid.Children.Add(_recordingLevelBar);
        _recordingBarGrid.Children.Add(cancelRecBtn);
        _recordingBarGrid.Children.Add(sendRecBtn);

        var composerHost = new Border
        {
            Padding = new Thickness(14, 10, 14, 14),
            BorderThickness = new Thickness(0, 1, 0, 0),
            BorderBrush = GetDividerBrush(),
            Child = new Grid { Children = { _composerNormalGrid, _recordingBarGrid } }
        };

        _rootGrid = new Grid
        {
            RequestedTheme = theme ?? ElementTheme.Default,
            AllowDrop = true
        };
        _rootGrid.DragOver += RootGrid_DragOver;
        _rootGrid.Drop += RootGrid_Drop;
        _rootGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        _rootGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        _rootGrid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        _rootGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        Grid.SetRow(headerGrid, 0);
        Grid.SetRow(_noticeBanner, 1);
        Grid.SetRow(_messagesScroll, 2);
        Grid.SetRow(composerHost, 3);
        _rootGrid.Children.Add(headerGrid);
        _rootGrid.Children.Add(_noticeBanner);
        _rootGrid.Children.Add(_messagesScroll);
        _rootGrid.Children.Add(composerHost);

        Content = _rootGrid;

        _hwnd = WindowNative.GetWindowHandle(this);
        ConfigureWindowChrome();

        // Bind events
        _chat.ConnectionStateChanged += OnChatConnectionStateChanged;
        _chat.MessageAdded += OnChatMessageAdded;
        _chat.MessageUpdated += OnChatMessageUpdated;
        _recorder.ProgressUpdated += OnRecorderProgressUpdated;
        _recorder.MaxDurationReached += OnRecorderMaxDurationReached;
        _player.PlaybackStateChanged += OnVoicePlaybackStateChanged;
        Closed += RemoteChatWindow_Closed;

        RefreshHeaderIdentity();
        ApplyConnectionState(_chat.ConnectionState, _chat.ConnectedRoute, _chat.StatusDetail);
        LoadExistingMessages();
    }

    private void ConfigureWindowChrome()
    {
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
            presenter.IsResizable = true;
            presenter.IsMinimizable = true;
            presenter.IsMaximizable = true;
        }

        try
        {
            ImmersiveWindowHelper.ApplyDialogFrame(this, _isDark);
        }
        catch
        {
        }
    }

    public void RefreshHeaderIdentity()
    {
        string peer = string.IsNullOrWhiteSpace(_chat.PeerName)
            ? LocalizationService.GetString("Chat_DefaultPeerName")
            : _chat.PeerName;
        _peerNameText.Text = peer;
        _peerAvatarText.Text = peer.Trim()[..1].ToUpperInvariant();
        _peerRoleBadgeText.Text = LocalizationService.GetString(
            _chat.IsLocalHost ? "Chat_PeerRoleController" : "Chat_PeerRoleHost");
        Title = $"{LocalizationService.GetString("Chat_WindowTitle")} - {peer}";
    }

    public void BringToForeground()
    {
        if (_closed) return;
        try
        {
            Activate();
            if (AppWindow.Presenter is OverlappedPresenter op && op.State == OverlappedPresenterState.Minimized)
            {
                op.Restore();
            }

            if (AppWindow.Presenter is OverlappedPresenter presenter &&
                presenter.State == OverlappedPresenterState.Restored &&
                (!_initialBoundsApplied || AppWindow.Size.Width < presenter.PreferredMinimumWidth ||
                    AppWindow.Size.Height < presenter.PreferredMinimumHeight))
            {
                ApplyInitialBounds(presenter);
            }

            if (_hwnd != IntPtr.Zero)
            {
                ShowWindow(_hwnd, IsIconic(_hwnd) ? SwRestore : SwShow);
                SetWindowPos(_hwnd, HwndTopmost, 0, 0, 0, 0, SwpNoMove | SwpNoSize | SwpShowWindow);
                SetWindowPos(_hwnd, HwndNoTopmost, 0, 0, 0, 0, SwpNoMove | SwpNoSize | SwpShowWindow);
                SetForegroundWindow(_hwnd);
            }
        }
        catch
        {
            try
            {
                Activate();
            }
            catch
            {
            }
        }
    }

    private void ApplyInitialBounds(OverlappedPresenter presenter)
    {
        var area = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Primary)?.WorkArea;
        uint dpi = _hwnd != IntPtr.Zero ? GetDpiForWindow(_hwnd) : 96;
        double scale = dpi > 0 ? dpi / 96.0 : 1.0;
        int Physical(int logical) => (int)Math.Round(logical * scale);
        int width = Math.Min(Physical(DefaultWidth), area?.Width ?? int.MaxValue);
        int height = Math.Min(Physical(DefaultHeight), area?.Height ?? int.MaxValue);
        presenter.PreferredMinimumWidth = Math.Min(Physical(MinimumWidth), width);
        presenter.PreferredMinimumHeight = Math.Min(Physical(MinimumHeight), height);
        AppWindow.Resize(new Windows.Graphics.SizeInt32(width, height));
        WindowManagerHelper.CenterWindowOnScreen(AppWindow, width, height);
        _initialBoundsApplied = true;
    }

    public void ForceDestroyAndClose()
    {
        if (_closed) return;
        _closed = true;
        CleanupLocalMediaAndAudio();
        try
        {
            _messagesPanel.Children.Clear();
            _rowRefs.Clear();
        }
        catch
        {
        }

        try
        {
            Close();
        }
        catch
        {
        }
    }

    private void RemoteChatWindow_Closed(object sender, WindowEventArgs args)
    {
        _closed = true;
        _chat.ConnectionStateChanged -= OnChatConnectionStateChanged;
        _chat.MessageAdded -= OnChatMessageAdded;
        _chat.MessageUpdated -= OnChatMessageUpdated;
        _recorder.ProgressUpdated -= OnRecorderProgressUpdated;
        _recorder.MaxDurationReached -= OnRecorderMaxDurationReached;
        _player.PlaybackStateChanged -= OnVoicePlaybackStateChanged;
        CleanupLocalMediaAndAudio();
    }

    private void CleanupLocalMediaAndAudio()
    {
        try
        {
            _recorder.Cancel();
        }
        catch
        {
        }

        try
        {
            _player.Stop();
        }
        catch
        {
        }

        try
        {
            _activePreviewDialog?.Hide();
            _activePreviewDialog = null;
        }
        catch
        {
        }

        try
        {
            if (_activeVideoPlayer != null)
            {
                _activeVideoPlayer.Pause();
                _activeVideoPlayer.Source = null;
                _activeVideoPlayer.Dispose();
                _activeVideoPlayer = null;
            }
        }
        catch
        {
        }
    }

    private void OnChatConnectionStateChanged(RemoteChatConnectionState state, int route, string detail)
    {
        if (_closed) return;
        DispatcherQueue.TryEnqueue(() =>
        {
            if (_closed) return;
            ApplyConnectionState(state, route, detail);
        });
    }

    private void ApplyConnectionState(RemoteChatConnectionState state, int route, string detail)
    {
        bool connected = state == RemoteChatConnectionState.Connected;
        _inputBox.IsEnabled = connected;
        _sendBtn.IsEnabled = connected;
        _btnFile.IsEnabled = connected;
        _btnVideo.IsEnabled = connected;
        _btnImage.IsEnabled = connected;
        _btnVoice.IsEnabled = connected;

        switch (state)
        {
            case RemoteChatConnectionState.Connected:
            {
                _statusDot.Background = new SolidColorBrush(Color.FromArgb(255, 22, 163, 74));
                string routeName = route switch
                {
                    1 => LocalizationService.GetString("Session_RouteLan"),
                    2 => LocalizationService.GetString("Session_RouteIpv6"),
                    _ => LocalizationService.GetString("Session_RouteDirect")
                };
                _statusText.Text = LocalizationService.Format("Chat_StatusConnectedFmt", routeName);
                _reconnectBtn.Visibility = Visibility.Collapsed;
                break;
            }
            case RemoteChatConnectionState.Connecting:
            {
                _statusDot.Background = new SolidColorBrush(Color.FromArgb(255, 245, 158, 11));
                _statusText.Text = LocalizationService.GetString("Chat_StatusConnecting");
                _reconnectBtn.Visibility = Visibility.Collapsed;
                break;
            }
            case RemoteChatConnectionState.PeerDisabled:
            {
                _statusDot.Background = new SolidColorBrush(Color.FromArgb(255, 220, 38, 38));
                _statusText.Text = LocalizationService.GetString("Chat_StatusPeerDisabled");
                _reconnectBtn.Visibility = Visibility.Visible;
                break;
            }
            case RemoteChatConnectionState.Unsupported:
            {
                _statusDot.Background = new SolidColorBrush(Color.FromArgb(255, 220, 38, 38));
                _statusText.Text = LocalizationService.GetString("Chat_StatusUnsupported");
                _reconnectBtn.Visibility = Visibility.Collapsed;
                break;
            }
            case RemoteChatConnectionState.Failed:
            {
                _statusDot.Background = new SolidColorBrush(Color.FromArgb(255, 220, 38, 38));
                _statusText.Text = LocalizationService.GetString("Chat_StatusFailed");
                _reconnectBtn.Visibility = Visibility.Visible;
                break;
            }
            default:
            {
                _statusDot.Background = new SolidColorBrush(Color.FromArgb(255, 148, 163, 184));
                _statusText.Text = LocalizationService.GetString("Chat_StatusIdle");
                _reconnectBtn.Visibility = Visibility.Visible;
                break;
            }
        }
    }

    private void LoadExistingMessages()
    {
        foreach (var msg in _chat.GetMessagesSnapshot())
        {
            AppendMessageBubble(msg);
        }

        ScrollToBottom();
    }

    private void OnChatMessageAdded(EphemeralChatMessage msg)
    {
        if (_closed) return;
        DispatcherQueue.TryEnqueue(() =>
        {
            if (_closed) return;
            AppendMessageBubble(msg);
            ScrollToBottom();
        });
    }

    private void OnChatMessageUpdated(EphemeralChatMessage msg)
    {
        if (_closed) return;
        DispatcherQueue.TryEnqueue(() =>
        {
            if (_closed) return;
            if (_rowRefs.TryGetValue(msg.Id, out var refs))
            {
                UpdateMessageRow(refs);
            }
        });
    }

    private void AppendMessageBubble(EphemeralChatMessage msg)
    {
        if (_rowRefs.ContainsKey(msg.Id)) return;
        _emptyHintText.Visibility = Visibility.Collapsed;

        var refs = new MessageRowRefs { Message = msg };
        _rowRefs[msg.Id] = refs;

        bool outgoing = msg.IsOutgoing;
        var bubbleBg = outgoing
            ? new SolidColorBrush(_isDark ? Color.FromArgb(255, 36, 125, 72) : Color.FromArgb(255, 149, 236, 105))
            : new SolidColorBrush(_isDark ? Color.FromArgb(255, 42, 46, 54) : Color.FromArgb(255, 255, 255, 255));
        var bubbleFg = outgoing
            ? new SolidColorBrush(_isDark ? Colors.White : Color.FromArgb(255, 17, 24, 39))
            : new SolidColorBrush(_isDark ? Color.FromArgb(255, 241, 245, 249) : Color.FromArgb(255, 17, 24, 39));

        UIElement bodyContent = msg.Kind switch
        {
            ChatMessageKind.Text => BuildTextContent(msg, bubbleFg),
            ChatMessageKind.Voice => BuildVoiceContent(refs, bubbleFg),
            ChatMessageKind.Image => BuildImageContent(refs, bubbleFg),
            ChatMessageKind.Video => BuildMediaCardContent(refs, isVideo: true, bubbleFg),
            _ => BuildMediaCardContent(refs, isVideo: false, bubbleFg)
        };

        var bubble = new Border
        {
            Background = bubbleBg,
            BorderBrush = new SolidColorBrush(_isDark ? Color.FromArgb(25, 255, 255, 255) : Color.FromArgb(18, 0, 0, 0)),
            BorderThickness = new Thickness(1),
            CornerRadius = outgoing ? new CornerRadius(12, 4, 12, 12) : new CornerRadius(4, 12, 12, 12),
            Padding = msg.Kind == ChatMessageKind.Image ? new Thickness(6) : new Thickness(12, 9, 12, 9),
            MaxWidth = 340,
            HorizontalAlignment = outgoing ? HorizontalAlignment.Right : HorizontalAlignment.Left,
            Child = bodyContent
        };

        refs.StatusText = new TextBlock
        {
            FontSize = 10.5,
            Opacity = 0.62,
            HorizontalAlignment = outgoing ? HorizontalAlignment.Right : HorizontalAlignment.Left
        };

        var contentCol = new StackPanel
        {
            Spacing = 3,
            HorizontalAlignment = outgoing ? HorizontalAlignment.Right : HorizontalAlignment.Left
        };
        contentCol.Children.Add(bubble);
        contentCol.Children.Add(refs.StatusText);

        var row = new Grid
        {
            HorizontalAlignment = HorizontalAlignment.Stretch,
            ColumnSpacing = 8
        };
        if (outgoing)
        {
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            Grid.SetColumn(contentCol, 0);
            var selfBadge = CreateSmallAvatar(LocalizationService.GetString("Chat_MeShort"), Color.FromArgb(255, 22, 163, 74));
            Grid.SetColumn(selfBadge, 1);
            row.Children.Add(contentCol);
            row.Children.Add(selfBadge);
        }
        else
        {
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            string initial = string.IsNullOrWhiteSpace(msg.SenderName) ? "P" : msg.SenderName.Trim()[..1].ToUpperInvariant();
            var peerBadge = CreateSmallAvatar(initial, Color.FromArgb(255, 0, 120, 212));
            Grid.SetColumn(peerBadge, 0);
            Grid.SetColumn(contentCol, 1);
            row.Children.Add(peerBadge);
            row.Children.Add(contentCol);
        }

        _messagesPanel.Children.Add(row);
        UpdateMessageRow(refs);
    }

    private static UIElement BuildTextContent(EphemeralChatMessage msg, Brush fg) => new TextBlock
    {
        Text = msg.Text,
        Foreground = fg,
        FontSize = 13.5,
        LineHeight = 20,
        TextWrapping = TextWrapping.Wrap,
        IsTextSelectionEnabled = true
    };

    private UIElement BuildVoiceContent(MessageRowRefs refs, Brush fg)
    {
        var msg = refs.Message;
        int seconds = Math.Max(1, (int)Math.Round(msg.DurationMs / 1000.0));
        double width = Math.Clamp(112 + seconds * 3.5, 112, 225);

        var icon = new FontIcon
        {
            Glyph = "\uE767",
            FontSize = 15,
            Foreground = fg,
            VerticalAlignment = VerticalAlignment.Center
        };
        refs.VoiceStateLabel = new TextBlock
        {
            Text = $"{seconds}\"",
            Foreground = fg,
            FontSize = 13,
            FontWeight = FontWeights.SemiBold,
            VerticalAlignment = VerticalAlignment.Center
        };
        var panel = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 8,
            MinWidth = width
        };
        panel.Children.Add(icon);
        panel.Children.Add(refs.VoiceStateLabel);

        var playBtn = new Button
        {
            Background = new SolidColorBrush(Colors.Transparent),
            BorderThickness = new Thickness(0),
            Padding = new Thickness(2),
            Content = panel
        };
        playBtn.Click += (_, _) =>
        {
            if (msg.MemoryData is { Length: >= 44 } wav)
            {
                _player.TogglePlay(msg.Id, wav);
            }
        };
        refs.VoicePlayButton = playBtn;
        return playBtn;
    }

    private UIElement BuildImageContent(MessageRowRefs refs, Brush fg)
    {
        var msg = refs.Message;
        var img = new Image
        {
            MaxWidth = 240,
            MaxHeight = 220,
            Stretch = Stretch.Uniform
        };
        refs.ImageControl = img;

        var imgBorder = new Border
        {
            CornerRadius = new CornerRadius(8),
            Child = img
        };
        imgBorder.Tapped += async (_, _) => await ShowImagePreviewAsync(msg);

        refs.ProgressBar = new ProgressBar
        {
            Minimum = 0,
            Maximum = 100,
            Height = 4,
            Visibility = Visibility.Collapsed
        };

        var saveBtn = new Button
        {
            Content = LocalizationService.GetString("Chat_SaveAsBtn"),
            FontSize = 11.5,
            Padding = new Thickness(8, 3, 8, 3),
            CornerRadius = new CornerRadius(6),
            HorizontalAlignment = HorizontalAlignment.Right,
            Visibility = Visibility.Collapsed
        };
        saveBtn.Click += async (_, _) => await SaveMessageAttachmentAsync(msg);
        refs.SaveButton = saveBtn;

        var stack = new StackPanel { Spacing = 6 };
        stack.Children.Add(imgBorder);
        stack.Children.Add(refs.ProgressBar);
        stack.Children.Add(saveBtn);
        return stack;
    }

    private UIElement BuildMediaCardContent(MessageRowRefs refs, bool isVideo, Brush fg)
    {
        var msg = refs.Message;
        var iconBox = new Border
        {
            Width = 38,
            Height = 38,
            CornerRadius = new CornerRadius(8),
            Background = new SolidColorBrush(isVideo
                ? Color.FromArgb(40, 124, 58, 237)
                : Color.FromArgb(35, 0, 120, 212)),
            Child = new FontIcon
            {
                Glyph = isVideo ? "\uE714" : "\uE8A5",
                FontSize = 18,
                Foreground = new SolidColorBrush(isVideo
                    ? Color.FromArgb(255, 139, 92, 246)
                    : Color.FromArgb(255, 0, 120, 212)),
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center
            }
        };

        var nameText = new TextBlock
        {
            Text = msg.FileName,
            Foreground = fg,
            FontSize = 13,
            FontWeight = FontWeights.SemiBold,
            MaxWidth = 210,
            TextTrimming = TextTrimming.CharacterEllipsis
        };
        refs.ProgressLabel = new TextBlock
        {
            Text = FormatFileSize(msg.TotalBytes),
            Foreground = fg,
            Opacity = 0.72,
            FontSize = 11.5
        };

        var infoStack = new StackPanel { Spacing = 2, VerticalAlignment = VerticalAlignment.Center };
        infoStack.Children.Add(nameText);
        infoStack.Children.Add(refs.ProgressLabel);

        var topRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10 };
        topRow.Children.Add(iconBox);
        topRow.Children.Add(infoStack);

        refs.ProgressBar = new ProgressBar
        {
            Minimum = 0,
            Maximum = 100,
            Height = 4,
            Visibility = Visibility.Collapsed
        };

        var actionsRow = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 6,
            HorizontalAlignment = HorizontalAlignment.Right
        };

        if (isVideo)
        {
            var playBtn = new Button
            {
                Content = LocalizationService.GetString("Chat_PlayVideoBtn"),
                FontSize = 11.5,
                Padding = new Thickness(9, 3, 9, 3),
                CornerRadius = new CornerRadius(6),
                Visibility = Visibility.Collapsed
            };
            playBtn.Click += async (_, _) => await ShowVideoPlayerDialogAsync(msg);
            refs.PlayVideoButton = playBtn;
            actionsRow.Children.Add(playBtn);
        }

        var saveBtn = new Button
        {
            Content = LocalizationService.GetString("Chat_SaveAsBtn"),
            FontSize = 11.5,
            Padding = new Thickness(9, 3, 9, 3),
            CornerRadius = new CornerRadius(6),
            Visibility = Visibility.Collapsed
        };
        saveBtn.Click += async (_, _) => await SaveMessageAttachmentAsync(msg);
        refs.SaveButton = saveBtn;
        actionsRow.Children.Add(saveBtn);

        if (msg.IsOutgoing)
        {
            var cancelBtn = new Button
            {
                Content = LocalizationService.GetString("Chat_CancelBtn"),
                FontSize = 11.5,
                Padding = new Thickness(9, 3, 9, 3),
                CornerRadius = new CornerRadius(6),
                Visibility = Visibility.Collapsed
            };
            cancelBtn.Click += (_, _) => _chat.CancelOutgoingTransfer(msg.Id);
            refs.CancelButton = cancelBtn;
            actionsRow.Children.Add(cancelBtn);
        }

        var stack = new StackPanel { Spacing = 6, MinWidth = 220 };
        stack.Children.Add(topRow);
        stack.Children.Add(refs.ProgressBar);
        stack.Children.Add(actionsRow);
        return stack;
    }

    private void UpdateMessageRow(MessageRowRefs refs)
    {
        var msg = refs.Message;
        string timeStr = msg.TimestampUtc.ToLocalTime().ToString("HH:mm");
        string stateLabel = msg.State switch
        {
            ChatMessageTransferState.Sending => LocalizationService.GetString("Chat_StateSending"),
            ChatMessageTransferState.Receiving => LocalizationService.GetString("Chat_StateReceiving"),
            ChatMessageTransferState.Delivered => LocalizationService.GetString("Chat_StateDelivered"),
            ChatMessageTransferState.Failed => LocalizationService.GetString("Chat_StateFailed"),
            ChatMessageTransferState.Canceled => LocalizationService.GetString("Chat_StateCanceled"),
            _ => msg.IsOutgoing ? LocalizationService.GetString("Chat_StateSent") : string.Empty
        };

        if (refs.StatusText != null)
        {
            refs.StatusText.Text = string.IsNullOrEmpty(stateLabel) ? timeStr : $"{timeStr} · {stateLabel}";
        }

        bool inFlight = msg.State is ChatMessageTransferState.Sending or ChatMessageTransferState.Receiving;
        bool ready = msg.State is ChatMessageTransferState.Completed or ChatMessageTransferState.Delivered;

        if (refs.ProgressBar != null)
        {
            refs.ProgressBar.Visibility = inFlight ? Visibility.Visible : Visibility.Collapsed;
            refs.ProgressBar.Value = msg.ProgressFraction * 100.0;
        }

        if (refs.ProgressLabel != null)
        {
            refs.ProgressLabel.Text = inFlight
                ? $"{FormatFileSize(msg.TransferredBytes)} / {FormatFileSize(msg.TotalBytes)} ({msg.ProgressFraction * 100.0:F0}%)"
                : FormatFileSize(msg.TotalBytes);
        }

        if (refs.CancelButton != null)
        {
            refs.CancelButton.Visibility = msg.IsOutgoing && msg.State == ChatMessageTransferState.Sending
                ? Visibility.Visible
                : Visibility.Collapsed;
        }

        if (refs.SaveButton != null)
        {
            bool hasPayload = (msg.MemoryData is { Length: > 0 }) ||
                              (!string.IsNullOrWhiteSpace(msg.EphemeralFilePath) && File.Exists(msg.EphemeralFilePath));
            refs.SaveButton.Visibility = ready && hasPayload ? Visibility.Visible : Visibility.Collapsed;
        }

        if (refs.PlayVideoButton != null)
        {
            bool hasVideoFile = !string.IsNullOrWhiteSpace(msg.EphemeralFilePath) && File.Exists(msg.EphemeralFilePath);
            refs.PlayVideoButton.Visibility = ready && hasVideoFile ? Visibility.Visible : Visibility.Collapsed;
        }

        if (refs.VoicePlayButton != null)
        {
            refs.VoicePlayButton.IsEnabled = ready && msg.MemoryData is { Length: >= 44 };
        }

        if (msg.Kind == ChatMessageKind.Image && ready && !refs.ImageLoaded &&
            refs.ImageControl != null && msg.MemoryData is { Length: > 0 } imgBytes)
        {
            refs.ImageLoaded = true;
            _ = LoadImageFromMemoryAsync(refs.ImageControl, imgBytes);
        }
    }

    private static async Task LoadImageFromMemoryAsync(Image target, byte[] bytes)
    {
        try
        {
            using var stream = new InMemoryRandomAccessStream();
            await stream.WriteAsync(bytes.AsBuffer());
            stream.Seek(0);
            var bmp = new BitmapImage();
            await bmp.SetSourceAsync(stream);
            target.Source = bmp;
        }
        catch
        {
        }
    }

    private void OnVoicePlaybackStateChanged(Guid? playingId, bool isPlaying)
    {
        if (_closed) return;
        DispatcherQueue.TryEnqueue(() =>
        {
            if (_closed) return;
            foreach (var refs in _rowRefs.Values)
            {
                if (refs.Message.Kind != ChatMessageKind.Voice || refs.VoiceStateLabel == null) continue;
                int seconds = Math.Max(1, (int)Math.Round(refs.Message.DurationMs / 1000.0));
                bool active = isPlaying && playingId == refs.Message.Id;
                refs.VoiceStateLabel.Text = active
                    ? $"{seconds}\"  {LocalizationService.GetString("Chat_VoicePlaying")}"
                    : $"{seconds}\"";
            }
        });
    }

    private void StartVoiceRecording()
    {
        if (_chat.ConnectionState != RemoteChatConnectionState.Connected) return;
        _player.Stop();
        if (!_recorder.Start(out _))
        {
            _statusText.Text = LocalizationService.GetString("Chat_MicFailed");
            return;
        }

        _recordingTimerText.Text = "00:00 / 01:00";
        _recordingLevelBar.Value = 0;
        _composerNormalGrid.Visibility = Visibility.Collapsed;
        _recordingBarGrid.Visibility = Visibility.Visible;
    }

    private void OnRecorderProgressUpdated(double level, int elapsedMs)
    {
        if (_closed) return;
        DispatcherQueue.TryEnqueue(() =>
        {
            if (_closed) return;
            var ts = TimeSpan.FromMilliseconds(elapsedMs);
            _recordingTimerText.Text = $"{ts.Minutes:D2}:{ts.Seconds:D2} / 01:00";
            _recordingLevelBar.Value = level * 100.0;
        });
    }

    private void OnRecorderMaxDurationReached()
    {
        if (_closed) return;
        DispatcherQueue.TryEnqueue(async () =>
        {
            if (_closed) return;
            await FinishAndSendVoiceAsync();
        });
    }

    private void CancelVoiceRecording()
    {
        _recorder.Cancel();
        _recordingBarGrid.Visibility = Visibility.Collapsed;
        _composerNormalGrid.Visibility = Visibility.Visible;
    }

    private async Task FinishAndSendVoiceAsync()
    {
        _recordingBarGrid.Visibility = Visibility.Collapsed;
        _composerNormalGrid.Visibility = Visibility.Visible;
        var (wavBytes, durationMs) = _recorder.StopAndBuildWav();
        if (wavBytes == null) return;
        await _chat.SendVoiceAsync(wavBytes, durationMs);
    }

    private async void InputBox_PreviewKeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key == VirtualKey.Enter)
        {
            var shiftState = InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.Shift);
            bool shiftHeld = (shiftState & CoreVirtualKeyStates.Down) == CoreVirtualKeyStates.Down;
            if (!shiftHeld)
            {
                e.Handled = true;
                await SendCurrentTextAsync();
            }
        }
    }

    private async void InputBox_Paste(object sender, TextControlPasteEventArgs e)
    {
        if (_chat.ConnectionState != RemoteChatConnectionState.Connected) return;
        try
        {
            var content = Clipboard.GetContent();
            if (content.Contains(StandardDataFormats.Bitmap) && !content.Contains(StandardDataFormats.Text))
            {
                e.Handled = true;
                var streamRef = await content.GetBitmapAsync();
                using var ras = await streamRef.OpenReadAsync();
                byte[] buf = new byte[ras.Size];
                await ras.ReadAsync(buf.AsBuffer(), (uint)buf.Length, InputStreamOptions.None);
                await _chat.SendImageBytesAsync(buf, $"paste_{DateTime.Now:HHmmss}.png", "image/png");
            }
            else if (content.Contains(StandardDataFormats.StorageItems))
            {
                e.Handled = true;
                var items = await content.GetStorageItemsAsync();
                foreach (var item in items)
                {
                    if (item is StorageFile sf)
                    {
                        await _chat.SendLocalFileAsync(sf.Path);
                    }
                }
            }
        }
        catch
        {
        }
    }

    private async Task SendCurrentTextAsync()
    {
        string text = _inputBox.Text;
        if (string.IsNullOrWhiteSpace(text)) return;
        if (_chat.ConnectionState != RemoteChatConnectionState.Connected) return;
        _inputBox.Text = string.Empty;
        await _chat.SendTextAsync(text);
    }

    private async Task PickAndSendFilesAsync(ChatMessageKind targetKind)
    {
        if (_chat.ConnectionState != RemoteChatConnectionState.Connected) return;
        try
        {
            var picker = new Microsoft.Windows.Storage.Pickers.FileOpenPicker(AppWindow.Id);
            if (targetKind == ChatMessageKind.Video)
            {
                foreach (string ext in new[] { ".mp4", ".mov", ".webm", ".mkv", ".avi", ".wmv", ".m4v" })
                {
                    picker.FileTypeFilter.Add(ext);
                }
            }
            else if (targetKind == ChatMessageKind.Image)
            {
                foreach (string ext in new[] { ".png", ".jpg", ".jpeg", ".webp", ".gif", ".bmp" })
                {
                    picker.FileTypeFilter.Add(ext);
                }
            }
            else
            {
                picker.FileTypeFilter.Add("*");
            }

            var picked = await picker.PickSingleFileAsync();
            if (picked == null || _closed) return;

            ChatMessageKind? forced = targetKind == ChatMessageKind.Video ? ChatMessageKind.Video : null;
            var (ok, err) = await _chat.SendLocalFileAsync(picked.Path, forced);
            if (!ok && err == "FILE_TOO_LARGE" && _rootGrid.XamlRoot != null)
            {
                var dlg = new ContentDialog
                {
                    XamlRoot = _rootGrid.XamlRoot,
                    RequestedTheme = _rootGrid.ActualTheme,
                    Title = LocalizationService.GetString("Chat_WindowTitle"),
                    Content = LocalizationService.GetString("Chat_FileTooLarge"),
                    CloseButtonText = LocalizationService.GetString("Dialog_Ok")
                };
                await dlg.ShowAsync();
            }
        }
        catch
        {
        }
    }

    private void RootGrid_DragOver(object sender, DragEventArgs e)
    {
        if (_chat.ConnectionState == RemoteChatConnectionState.Connected &&
            e.DataView.Contains(StandardDataFormats.StorageItems))
        {
            e.AcceptedOperation = DataPackageOperation.Copy;
        }
    }

    private async void RootGrid_Drop(object sender, DragEventArgs e)
    {
        if (_chat.ConnectionState != RemoteChatConnectionState.Connected) return;
        try
        {
            if (e.DataView.Contains(StandardDataFormats.StorageItems))
            {
                var items = await e.DataView.GetStorageItemsAsync();
                foreach (var item in items)
                {
                    if (item is StorageFile sf)
                    {
                        await _chat.SendLocalFileAsync(sf.Path);
                    }
                }
            }
        }
        catch
        {
        }
    }

    private async Task ShowImagePreviewAsync(EphemeralChatMessage msg)
    {
        if (_closed || _rootGrid.XamlRoot == null || msg.MemoryData is not { Length: > 0 } bytes) return;
        try
        {
            var img = new Image { MaxWidth = 640, MaxHeight = 460, Stretch = Stretch.Uniform };
            await LoadImageFromMemoryAsync(img, bytes);
            var dlg = new ContentDialog
            {
                XamlRoot = _rootGrid.XamlRoot,
                RequestedTheme = _rootGrid.ActualTheme,
                Title = msg.FileName,
                Content = img,
                PrimaryButtonText = LocalizationService.GetString("Chat_SaveAsBtn"),
                CloseButtonText = LocalizationService.GetString("Dialog_Close")
            };
            _activePreviewDialog = dlg;
            var res = await dlg.ShowAsync();
            if (ReferenceEquals(_activePreviewDialog, dlg)) _activePreviewDialog = null;
            if (res == ContentDialogResult.Primary)
            {
                await SaveMessageAttachmentAsync(msg);
            }
        }
        catch
        {
        }
    }

    private async Task ShowVideoPlayerDialogAsync(EphemeralChatMessage msg)
    {
        if (_closed || _rootGrid.XamlRoot == null ||
            string.IsNullOrWhiteSpace(msg.EphemeralFilePath) || !File.Exists(msg.EphemeralFilePath))
        {
            return;
        }

        _player.Stop();
        MediaPlayer? mp = null;
        try
        {
            mp = new MediaPlayer
            {
                Source = MediaSource.CreateFromUri(new Uri(msg.EphemeralFilePath)),
                AutoPlay = true
            };
            _activeVideoPlayer = mp;

            var playerEl = new MediaPlayerElement
            {
                AreTransportControlsEnabled = true,
                Width = 440,
                Height = 280,
                Stretch = Stretch.Uniform
            };
            playerEl.SetMediaPlayer(mp);

            var dlg = new ContentDialog
            {
                XamlRoot = _rootGrid.XamlRoot,
                RequestedTheme = _rootGrid.ActualTheme,
                Title = msg.FileName,
                Content = playerEl,
                PrimaryButtonText = LocalizationService.GetString("Chat_SaveAsBtn"),
                CloseButtonText = LocalizationService.GetString("Dialog_Close")
            };
            _activePreviewDialog = dlg;
            var res = await dlg.ShowAsync();
            if (ReferenceEquals(_activePreviewDialog, dlg)) _activePreviewDialog = null;

            playerEl.SetMediaPlayer(null);
            mp.Pause();
            mp.Source = null;
            mp.Dispose();
            if (ReferenceEquals(_activeVideoPlayer, mp)) _activeVideoPlayer = null;
            mp = null;

            if (res == ContentDialogResult.Primary)
            {
                await SaveMessageAttachmentAsync(msg);
            }
        }
        catch
        {
            if (mp != null)
            {
                try
                {
                    mp.Pause();
                    mp.Source = null;
                    mp.Dispose();
                }
                catch
                {
                }

                if (ReferenceEquals(_activeVideoPlayer, mp)) _activeVideoPlayer = null;
            }
        }
    }

    private async Task SaveMessageAttachmentAsync(EphemeralChatMessage msg)
    {
        try
        {
            var picker = new Microsoft.Windows.Storage.Pickers.FileSavePicker(AppWindow.Id)
            {
                SuggestedFileName = Path.GetFileNameWithoutExtension(msg.FileName)
            };
            string ext = Path.GetExtension(msg.FileName);
            if (string.IsNullOrWhiteSpace(ext)) ext = ".bin";
            picker.FileTypeChoices.Add(ext.TrimStart('.').ToUpperInvariant(), [ext]);

            var picked = await picker.PickSaveFileAsync();
            if (picked == null || _closed) return;

            if (msg.MemoryData is { Length: > 0 } mem)
            {
                await File.WriteAllBytesAsync(picked.Path, mem);
            }
            else if (!string.IsNullOrWhiteSpace(msg.EphemeralFilePath) && File.Exists(msg.EphemeralFilePath))
            {
                File.Copy(msg.EphemeralFilePath, picked.Path, overwrite: true);
            }
        }
        catch
        {
        }
    }

    private void ScrollToBottom()
    {
        DispatcherQueue.TryEnqueue(() =>
        {
            if (_closed) return;
            _messagesScroll.ChangeView(null, _messagesScroll.ScrollableHeight, null, disableAnimation: false);
        });
    }

    private Button CreateToolbarButton(string glyph, string label)
    {
        var panel = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 5 };
        panel.Children.Add(new FontIcon { Glyph = glyph, FontSize = 14, VerticalAlignment = VerticalAlignment.Center });
        panel.Children.Add(new TextBlock { Text = label, FontSize = 12, VerticalAlignment = VerticalAlignment.Center });
        return new Button
        {
            Content = panel,
            Background = new SolidColorBrush(Colors.Transparent),
            BorderThickness = new Thickness(0),
            CornerRadius = new CornerRadius(6),
            Padding = new Thickness(8, 4, 8, 4)
        };
    }

    private static Border CreateSmallAvatar(string initial, Color color) => new()
    {
        Width = 30,
        Height = 30,
        CornerRadius = new CornerRadius(15),
        Background = new SolidColorBrush(color),
        VerticalAlignment = VerticalAlignment.Top,
        Child = new TextBlock
        {
            Text = initial,
            FontSize = 12,
            FontWeight = FontWeights.SemiBold,
            Foreground = new SolidColorBrush(Colors.White),
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center
        }
    };

    private SolidColorBrush GetDividerBrush() =>
        new(_isDark ? Color.FromArgb(30, 255, 255, 255) : Color.FromArgb(24, 0, 0, 0));

    private static string FormatFileSize(long bytes)
    {
        if (bytes < 1024) return $"{bytes} B";
        if (bytes < 1024 * 1024) return $"{bytes / 1024.0:F1} KB";
        if (bytes < 1024L * 1024 * 1024) return $"{bytes / (1024.0 * 1024.0):F1} MB";
        return $"{bytes / (1024.0 * 1024.0 * 1024.0):F2} GB";
    }

    [DllImport("user32.dll")]
    private static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);

    [DllImport("user32.dll")]
    private static extern bool IsIconic(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern bool SetForegroundWindow(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern uint GetDpiForWindow(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int x, int y, int cx, int cy,
        uint uFlags);
}
