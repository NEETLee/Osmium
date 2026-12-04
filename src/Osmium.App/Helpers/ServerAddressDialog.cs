using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Osmium.App.Services;
using Osmium.Core.Models;

namespace Osmium.App.Helpers;

internal static class ServerAddressDialog
{
    public static string CurrentAddress => App.Engine.SettingsService.ActiveServer.IsCustom
        ? App.Engine.SettingsService.ActiveServer.HttpOrigin.GetLeftPart(UriPartial.Authority)
        : LocalizationService.GetString("Acc_OfficialServer");

    public static async Task ShowAsync(XamlRoot root, ElementTheme theme)
    {
        if (App.CurrentApp is not { } app) return;
        var settings = App.Engine.SettingsService;
        var active = settings.ActiveServer;
        var address = new TextBox
        {
            Header = LocalizationService.GetString("Set_SignalingServer"),
            Text = active.IsCustom ? active.HttpOrigin.GetLeftPart(UriPartial.Authority) : string.Empty,
            PlaceholderText = "https://remote.example.com",
            IsSpellCheckEnabled = false
        };
        var help = new TextBlock
        {
            Text = LocalizationService.GetString("Set_SignalingServerDesc"),
            TextWrapping = TextWrapping.Wrap
        };
        var error = new TextBlock
        {
            TextWrapping = TextWrapping.Wrap,
            Foreground = (Brush)Application.Current.Resources["SystemFillColorCriticalBrush"]
        };
        var fields = new StackPanel { Spacing = 10 };
        fields.Children.Add(address);
        fields.Children.Add(help);
        fields.Children.Add(error);
        var dialog = new ContentDialog
        {
            XamlRoot = root,
            RequestedTheme = theme,
            Title = LocalizationService.GetString("Acc_ChangeServer"),
            Content = fields,
            PrimaryButtonText = LocalizationService.GetString("Acc_SaveServerRestart"),
            CloseButtonText = LocalizationService.GetString("Dialog_Cancel"),
            DefaultButton = ContentDialogButton.Primary
        };
        void Validate()
        {
            bool valid = ServerEndpoint.TryParse(address.Text, out var next);
            error.Text = valid ? string.Empty : LocalizationService.GetString("Acc_ServerInvalid");
            error.Visibility = valid ? Visibility.Collapsed : Visibility.Visible;
            dialog.IsPrimaryButtonEnabled = valid && next.HttpOrigin != active.HttpOrigin;
        }
        address.TextChanged += (_, _) => Validate();
        Validate();
        dialog.PrimaryButtonClick += (_, args) =>
        {
            args.Cancel = true;
            if (!ServerEndpoint.TryParse(address.Text, out var next)) return;
            if (app.IsRemoteControlInProgress)
            {
                error.Text = LocalizationService.GetString("Acc_ServerSessionActive");
                error.Visibility = Visibility.Visible;
                return;
            }
            try
            {
                settings.SaveServerForRestart(next);
            }
            catch (Exception ex)
            {
                App.Engine.Logging.Warn($"Cannot save server address ({ex.GetType().Name})");
                error.Text = LocalizationService.GetString("Acc_ServerSaveFailed");
                error.Visibility = Visibility.Visible;
                return;
            }
            args.Cancel = false;
        };
        if (await dialog.ShowAsync() == ContentDialogResult.Primary)
            app.RestartAfterServerChange();
    }
}
