using System.Diagnostics;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Osmium.App.Services;
using Osmium.Core.Models;
using Osmium.Core.Network;

namespace Osmium.App.Views;

public sealed partial class RemoteHomePage : Page
{
    private bool _extDisplayBusy;

    private void UpdateExtendedDisplaysCard()
    {
        if (ExtendedDisplaysCard == null) return;

        ExtDisplayCardTitle.Text = LocalizationService.GetString("ExtDisplay_Title");
        ExtDisplayAddBtn.Content = LocalizationService.GetString("ExtDisplay_AddBtn");
        ExtDisplayArrangeBtn.Content = LocalizationService.GetString("ExtDisplay_OpenWinDisplayBtn");
        ExtDisplayInstallDriverBtn.Content = LocalizationService.GetString("ExtDisplay_InstallDriverBtn");

        var activeList = App.Engine.Coordinator.GetActiveExtendedDisplays();
        bool vddReady = App.Engine.Coordinator.IsVirtualDisplayDriverReady(out _, out _);

        ExtDisplayInstallDriverBtn.Visibility = vddReady ? Visibility.Collapsed : Visibility.Visible;
        ExtDisplayInstallDriverBtn.IsEnabled = !_extDisplayBusy;
        ExtDisplayArrangeBtn.Visibility = activeList.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        ExtDisplayAddBtn.IsEnabled = !_extDisplayBusy;

        if (activeList.Count > 0)
        {
            ExtDisplayCountBadge.Visibility = Visibility.Visible;
            ExtDisplayCountBadgeText.Text = LocalizationService.Format("ExtDisplay_ActiveCountFmt", activeList.Count);
            ExtDisplayCardSubtitle.Text = LocalizationService.GetString("ExtDisplay_SubtitleEmpty");
            ExtendedDisplaysListPanel.Visibility = Visibility.Visible;
            RebuildExtendedDisplaysList(activeList);
        }
        else
        {
            ExtDisplayCountBadge.Visibility = Visibility.Collapsed;
            ExtDisplayCardSubtitle.Text = vddReady
                ? LocalizationService.GetString("ExtDisplay_SubtitleEmpty")
                : LocalizationService.GetString("ExtDisplay_DriverMissingHint");
            ExtendedDisplaysListPanel.Children.Clear();
            ExtendedDisplaysListPanel.Visibility = Visibility.Collapsed;
        }
    }

    private void RebuildExtendedDisplaysList(IReadOnlyList<ExtendedDisplaySessionInfo> items)
    {
        ExtendedDisplaysListPanel.Children.Clear();
        string disconnectText = LocalizationService.GetString("ExtDisplay_DisconnectBtn");

        foreach (var item in items)
        {
            var row = new Grid
            {
                ColumnSpacing = 12,
                Padding = new Thickness(12, 8, 12, 8)
            };
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

            var infoStack = new StackPanel { Spacing = 2, VerticalAlignment = VerticalAlignment.Center };
            infoStack.Children.Add(new TextBlock
            {
                Text = item.ClientDeviceName,
                FontSize = 13,
                FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
                TextTrimming = TextTrimming.CharacterEllipsis
            });
            string outputTag = string.IsNullOrWhiteSpace(item.DeviceName)
                ? $"Display #{item.DisplayIndex + 1}"
                : item.DeviceName;
            infoStack.Children.Add(new TextBlock
            {
                Text = $"{item.Width} × {item.Height} · {item.RefreshRate} Hz · {outputTag}",
                FontSize = 12,
                Foreground = (Brush)Application.Current.Resources["TextFillColorSecondaryBrush"]
            });
            Grid.SetColumn(infoStack, 0);
            row.Children.Add(infoStack);

            string sid = item.SessionId;
            var disconnectBtn = new Button
            {
                Content = disconnectText,
                CornerRadius = new CornerRadius(6),
                VerticalAlignment = VerticalAlignment.Center
            };
            disconnectBtn.Click += (_, _) =>
            {
                App.Engine.Coordinator.DisconnectExtendedDisplay(sid);
                UpdateExtendedDisplaysCard();
            };
            Grid.SetColumn(disconnectBtn, 1);
            row.Children.Add(disconnectBtn);

            var itemBorder = new Border
            {
                CornerRadius = new CornerRadius(8),
                BorderThickness = new Thickness(1),
                BorderBrush = (Brush)Application.Current.Resources["OsmiumDividerBrush"],
                Child = row
            };
            ExtendedDisplaysListPanel.Children.Add(itemBorder);
        }
    }

    private async void ExtDisplayInstallDriver_Click(object sender, RoutedEventArgs e)
    {
        if (_extDisplayBusy) return;
        _extDisplayBusy = true;
        UpdateExtendedDisplaysCard();
        try
        {
            bool ok = await App.Engine.Coordinator.EnsureVirtualDisplayDriverInstalledAsync();
            if (!ok && XamlRoot != null)
            {
                var errDlg = new ContentDialog
                {
                    XamlRoot = XamlRoot,
                    RequestedTheme = ActualTheme,
                    Title = LocalizationService.GetString("Assist_ErrorTitle"),
                    Content = LocalizationService.GetString("ExtDisplay_ErrDriver"),
                    CloseButtonText = LocalizationService.GetString("Assist_OkBtn"),
                    DefaultButton = ContentDialogButton.Close
                };
                await errDlg.ShowAsync();
            }
        }
        finally
        {
            _extDisplayBusy = false;
            UpdateExtendedDisplaysCard();
        }
    }

    private void ExtDisplayArrange_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            Process.Start(new ProcessStartInfo("ms-settings:display") { UseShellExecute = true });
        }
        catch
        {
        }
    }

    private async void ExtDisplayAdd_Click(object sender, RoutedEventArgs e)
    {
        if (_extDisplayBusy || XamlRoot == null) return;

        var candidates = App.Engine.AccountService.SameAccountDevices
            .Where(d => d.IsOnline &&
                        (!d.IsComputerDevice ||
                         (!string.IsNullOrWhiteSpace(d.OsVersion) &&
                          d.OsVersion.Contains("mac", StringComparison.OrdinalIgnoreCase))) &&
                        !App.Engine.Coordinator.IsDeviceExtendedDisplayActive(d.DeviceId))
            .ToList();

        if (candidates.Count == 0)
        {
            var emptyDlg = new ContentDialog
            {
                XamlRoot = XamlRoot,
                RequestedTheme = ActualTheme,
                Title = LocalizationService.GetString("ExtDisplay_PickerTitle"),
                Content = new TextBlock
                {
                    Text = LocalizationService.GetString("ExtDisplay_PickerEmpty"),
                    TextWrapping = TextWrapping.Wrap,
                    MaxWidth = 380
                },
                CloseButtonText = LocalizationService.GetString("Assist_OkBtn"),
                DefaultButton = ContentDialogButton.Close
            };
            await emptyDlg.ShowAsync();
            return;
        }

        var listView = new ListView
        {
            SelectionMode = ListViewSelectionMode.Single,
            MaxHeight = 260,
            MinWidth = 320
        };
        foreach (var dev in candidates)
        {
            var itemPanel = new StackPanel { Spacing = 2, Padding = new Thickness(4, 6, 4, 6) };
            itemPanel.Children.Add(new TextBlock
            {
                Text = dev.DeviceName,
                FontSize = 14,
                FontWeight = Microsoft.UI.Text.FontWeights.SemiBold
            });
            itemPanel.Children.Add(new TextBlock
            {
                Text = $"{dev.OsVersion} · {dev.FormattedDeviceId}",
                FontSize = 12,
                Foreground = (Brush)Application.Current.Resources["TextFillColorSecondaryBrush"]
            });
            listView.Items.Add(new ListViewItem { Content = itemPanel, Tag = dev });
        }

        listView.SelectedIndex = 0;

        var pickerDlg = new ContentDialog
        {
            XamlRoot = XamlRoot,
            RequestedTheme = ActualTheme,
            Title = LocalizationService.GetString("ExtDisplay_PickerTitle"),
            Content = listView,
            PrimaryButtonText = LocalizationService.GetString("ExtDisplay_PickerConfirmBtn"),
            CloseButtonText = LocalizationService.GetString("Assist_CancelBtn"),
            DefaultButton = ContentDialogButton.Primary
        };

        var result = await pickerDlg.ShowAsync();
        if (result != ContentDialogResult.Primary ||
            listView.SelectedItem is not ListViewItem selectedItem ||
            selectedItem.Tag is not AccountDeviceDto targetDev)
        {
            return;
        }

        await InviteMobileDeviceAsExtendedDisplayAsync(targetDev);
    }

    private async Task InviteMobileDeviceAsExtendedDisplayAsync(AccountDeviceDto targetDev)
    {
        if (XamlRoot == null) return;

        _extDisplayBusy = true;
        UpdateExtendedDisplaysCard();
        using var cts = new CancellationTokenSource();
        try
        {
            var inviteTask = App.Engine.Coordinator.InviteDeviceAsExtendedDisplayAsync(targetDev.DeviceId, cts.Token);

            var ring = new ProgressRing { IsActive = true, Width = 22, Height = 22, VerticalAlignment = VerticalAlignment.Center };
            var msg = new TextBlock
            {
                Text = LocalizationService.Format("ExtDisplay_InvitingMsgFmt", targetDev.DeviceName),
                FontSize = 13,
                TextWrapping = TextWrapping.Wrap,
                VerticalAlignment = VerticalAlignment.Center
            };
            var row = new Grid { ColumnSpacing = 12, MinWidth = 300, MaxWidth = 420 };
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            Grid.SetColumn(ring, 0);
            Grid.SetColumn(msg, 1);
            row.Children.Add(ring);
            row.Children.Add(msg);

            var dlg = new ContentDialog
            {
                XamlRoot = XamlRoot,
                RequestedTheme = ActualTheme,
                Title = LocalizationService.GetString("ExtDisplay_InvitingTitle"),
                Content = row,
                CloseButtonText = LocalizationService.GetString("Assist_CancelBtn"),
                DefaultButton = ContentDialogButton.Close
            };

            bool cancelled = false;
            bool closedAuto = false;
            dlg.Closing += (_, _) =>
            {
                if (!closedAuto)
                {
                    cancelled = true;
                    cts.Cancel();
                }
            };

            var dlgTask = dlg.ShowAsync().AsTask();
            var first = await Task.WhenAny(inviteTask, dlgTask);
            if (first == inviteTask)
            {
                var (ok, code, fallback) = await inviteTask;
                closedAuto = true;
                dlg.Hide();
                await dlgTask;
                if (!ok && !cancelled)
                {
                    await ShowExtendedDisplayErrorAsync(PeerDevicePage.FormatExtendedDisplayError(code, fallback));
                }
            }
            else
            {
                await dlgTask;
                var (ok, code, fallback) = await inviteTask;
                if (!ok && !cancelled)
                {
                    await ShowExtendedDisplayErrorAsync(PeerDevicePage.FormatExtendedDisplayError(code, fallback));
                }
            }
        }
        finally
        {
            _extDisplayBusy = false;
            UpdateExtendedDisplaysCard();
        }
    }

    private async Task ShowExtendedDisplayErrorAsync(string message)
    {
        if (XamlRoot == null) return;
        var dlg = new ContentDialog
        {
            XamlRoot = XamlRoot,
            RequestedTheme = ActualTheme,
            Title = LocalizationService.GetString("Assist_ErrorTitle"),
            Content = new TextBlock { Text = message, TextWrapping = TextWrapping.Wrap, MaxWidth = 380 },
            CloseButtonText = LocalizationService.GetString("Assist_OkBtn"),
            DefaultButton = ContentDialogButton.Close
        };
        await dlg.ShowAsync();
    }
}
