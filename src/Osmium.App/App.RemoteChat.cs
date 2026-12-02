using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Osmium.App.Services;
using Osmium.App.Views;
using Osmium.Core.Network;

namespace Osmium.App;

public partial class App
{
    private RemoteChatWindow? _remoteChatWindow;

    private void InitializeRemoteChat()
    {
        Engine.RemoteChat.WindowPopupRequested += OnRemoteChatWindowPopupRequested;
        Engine.RemoteChat.SessionDestroyed += OnRemoteChatSessionDestroyed;
    }

    private void ShutdownRemoteChat()
    {
        Engine.RemoteChat.WindowPopupRequested -= OnRemoteChatWindowPopupRequested;
        Engine.RemoteChat.SessionDestroyed -= OnRemoteChatSessionDestroyed;
        CloseAndDestroyRemoteChatWindowOnUi();
    }

    private void OnRemoteChatWindowPopupRequested(ChatWindowPopupEventArgs args)
    {
        var queue = MainWindowInstance?.DispatcherQueue;
        if (queue == null) return;
        queue.TryEnqueue(() => ShowOrActivateRemoteChatWindow());
    }

    private void OnRemoteChatSessionDestroyed()
    {
        var queue = MainWindowInstance?.DispatcherQueue;
        if (queue == null)
        {
            CloseAndDestroyRemoteChatWindowOnUi();
            return;
        }

        queue.TryEnqueue(CloseAndDestroyRemoteChatWindowOnUi);
    }

    private void ShowOrActivateRemoteChatWindow()
    {
        if (!Engine.RemoteChat.IsSessionActive || !Engine.RemoteChat.IsChatSupportedByPeer)
        {
            return;
        }

        if (_remoteChatWindow != null)
        {
            try
            {
                _remoteChatWindow.RefreshHeaderIdentity();
                _remoteChatWindow.BringToForeground();
                return;
            }
            catch
            {
                _remoteChatWindow = null;
            }
        }

        try
        {
            var theme = (MainWindowInstance?.Content as FrameworkElement)?.ActualTheme;
            var win = new RemoteChatWindow(Engine.RemoteChat, theme);
            _remoteChatWindow = win;
            win.Closed += (_, _) =>
            {
                if (ReferenceEquals(_remoteChatWindow, win))
                {
                    _remoteChatWindow = null;
                }
            };
            win.BringToForeground();
        }
        catch (Exception ex)
        {
            Engine.Logging.Warn($"Failed to open remote chat window: {ex.GetType().Name}");
            _remoteChatWindow = null;
        }
    }

    internal void CloseAndDestroyRemoteChatWindowOnUi()
    {
        var win = _remoteChatWindow;
        _remoteChatWindow = null;
        if (win == null) return;
        try
        {
            win.ForceDestroyAndClose();
        }
        catch
        {
        }
    }

    internal async Task OpenRemoteChatFromControlMenuAsync(Action<string>? showToast = null, XamlRoot? fallbackDialogRoot = null)
    {
        var (ok, reason) = await Engine.RemoteChat.OpenChatAsync();
        if (ok) return;

        string message = reason switch
        {
            "LOCAL_DISABLED" => LocalizationService.GetString("Chat_ErrLocalDisabled"),
            "UNSUPPORTED_PLATFORM" => LocalizationService.GetString("Chat_ErrUnsupportedPlatform"),
            _ => LocalizationService.GetString("Chat_ErrNoSession")
        };

        if (showToast != null)
        {
            showToast(message);
            return;
        }

        if (fallbackDialogRoot != null)
        {
            try
            {
                var dlg = new ContentDialog
                {
                    XamlRoot = fallbackDialogRoot,
                    RequestedTheme = (MainWindowInstance?.Content as FrameworkElement)?.ActualTheme ?? ElementTheme.Default,
                    Title = LocalizationService.GetString("Chat_WindowTitle"),
                    Content = message,
                    CloseButtonText = LocalizationService.GetString("Dialog_Ok")
                };
                await dlg.ShowAsync();
            }
            catch
            {
            }
        }
    }
}
