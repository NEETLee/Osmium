using System.Text.Json;
using Microsoft.UI.Xaml;
using Osmium.App.Services;
using Osmium.App.Views;
using Osmium.Core.Models;

namespace Osmium.App;

public partial class App
{
    private readonly CancellationTokenSource _announcementLifetime = new();
    private readonly Queue<ServerAnnouncement> _pendingAnnouncements = new();
    private readonly HashSet<string> _queuedAnnouncementIds = new(StringComparer.Ordinal);
    private ServerAnnouncementWindow? _activeAnnouncementWindow;
    private ServerAnnouncement? _activeAnnouncement;
    private bool _fetchingAnnouncements;

    private void InitializeServerAnnouncements()
    {
        Engine.Signaling.AnnouncementsPushed += OnServerAnnouncementsPushed;
        _ = FetchStartupAnnouncementsAsync();
    }

    private async Task FetchStartupAnnouncementsAsync()
    {
        if (_fetchingAnnouncements || _announcementLifetime.IsCancellationRequested) return;
        _fetchingAnnouncements = true;
        try
        {
            var endpoint = new Uri(Engine.AccountService.GetServiceBaseUri(), "/api/announcements/active");
            var list = await AnnouncementService.FetchActiveAsync(endpoint, _announcementLifetime.Token);
            if (list.Count > 0)
            {
                EnqueueServerAnnouncements(list);
            }
        }
        catch (OperationCanceledException)
        {
        }
        catch (Exception ex) when (ex is HttpRequestException or JsonException)
        {
            Engine.Logging.Info($"Startup announcement fetch failed: {ex.GetType().Name}");
        }
        finally
        {
            _fetchingAnnouncements = false;
        }
    }

    private void OnServerAnnouncementsPushed(IReadOnlyList<ServerAnnouncement> announcements)
    {
        if (_announcementLifetime.IsCancellationRequested || announcements.Count == 0) return;
        EnqueueServerAnnouncements(announcements);
    }

    private void EnqueueServerAnnouncements(IReadOnlyList<ServerAnnouncement> announcements)
    {
        var queue = MainWindowInstance?.DispatcherQueue;
        if (queue == null) return;
        queue.TryEnqueue(() =>
        {
            if (_announcementLifetime.IsCancellationRequested) return;
            var dismissed = Engine.SettingsService.Settings.DismissedAnnouncementIds ?? [];
            foreach (var ann in announcements)
            {
                if (string.IsNullOrWhiteSpace(ann.Id)) continue;
                if (dismissed.Contains(ann.Id, StringComparer.Ordinal)) continue;
                if (_activeAnnouncement?.Id == ann.Id) continue;
                if (!_queuedAnnouncementIds.Add(ann.Id)) continue;
                _pendingAnnouncements.Enqueue(ann);
            }

            TryShowNextServerAnnouncement();
        });
    }

    private void TryShowNextServerAnnouncement()
    {
        if (_announcementLifetime.IsCancellationRequested ||
            _activeAnnouncementWindow != null ||
            _pendingAnnouncements.Count == 0 ||
            IsRemoteControlInProgress ||
            RestartRequested ||
            Volatile.Read(ref _executingRestart) != 0)
        {
            return;
        }

        var next = _pendingAnnouncements.Dequeue();
        _queuedAnnouncementIds.Remove(next.Id);

        var dismissed = Engine.SettingsService.Settings.DismissedAnnouncementIds ?? [];
        if (dismissed.Contains(next.Id, StringComparer.Ordinal))
        {
            TryShowNextServerAnnouncement();
            return;
        }

        try
        {
            var theme = (MainWindowInstance?.Content as FrameworkElement)?.ActualTheme;
            var window = new ServerAnnouncementWindow(next, theme);
            _activeAnnouncementWindow = window;
            _activeAnnouncement = next;
            window.Closed += (_, _) =>
            {
                bool completed = window.CompletedByUser;
                if (ReferenceEquals(_activeAnnouncementWindow, window))
                {
                    _activeAnnouncementWindow = null;
                    _activeAnnouncement = null;
                }

                if (completed)
                {
                    MarkAnnouncementDismissed(next.Id);
                    TryShowNextServerAnnouncement();
                }
            };
            window.Activate();
        }
        catch (Exception ex)
        {
            _activeAnnouncementWindow = null;
            _activeAnnouncement = null;
            Engine.Logging.Warn($"Failed to display server announcement window: {ex.GetType().Name}");
        }
    }

    private void MarkAnnouncementDismissed(string announcementId)
    {
        if (string.IsNullOrWhiteSpace(announcementId)) return;
        var list = Engine.SettingsService.Settings.DismissedAnnouncementIds ??= [];
        if (!list.Contains(announcementId, StringComparer.Ordinal))
        {
            list.Add(announcementId);
            if (list.Count > 100)
            {
                list.RemoveRange(0, list.Count - 100);
            }

            Engine.SettingsService.SaveSettings();
        }
    }

    private void StopServerAnnouncements()
    {
        Engine.Signaling.AnnouncementsPushed -= OnServerAnnouncementsPushed;
        _announcementLifetime.Cancel();
        var window = _activeAnnouncementWindow;
        _activeAnnouncementWindow = null;
        _activeAnnouncement = null;
        _pendingAnnouncements.Clear();
        _queuedAnnouncementIds.Clear();
        window?.ForceClose();
        _announcementLifetime.Dispose();
    }
}