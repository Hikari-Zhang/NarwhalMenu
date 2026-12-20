namespace Narwhal;

internal partial class PanelWindow
{
    readonly UserControl inactive = new();
    PluginWindow? settingsWindow;
    internal Action? ShowPanel;

    void InitializePlugins()
    {
        var button = new Button { Content = "管理插件…", Margin = new Thickness(0, 12, 0, 0) };
        button.Click += PluginsClick;
        inactive.Content = new StackPanel
        {
            VerticalAlignment = VerticalAlignment.Center, HorizontalAlignment = HorizontalAlignment.Center,
            Children = { new TextBlock { Text = "未启用服务商插件", FontSize = 16 }, button }
        };
    }

    internal void Configure(Action<PluginOptions> change)
    {
        if (Actions.Sending || validating) return;
        var next = Options.Copy();
        change(next);
        next.Normalize(Manifest, Registry.Manifests);
        LocalFiles.Save(PluginFile, next);
        var old = Options;
        Options = next;
        foreach (var row in accounts.Where(x => !Available(x.Account.Provider))) row.Stop(true);
        if (!next.Allows("catalog.read")) market.Clear();
        if (!next.Enabled || !next.Grants.SetEquals(old.Grants))
        {
            CancelFetch();
            if (Page.Content is TerminalView or ActionView) Home();
            if (!next.Enabled)
            {
                Key = null;
                IsDemo = false;
                Data = null;
                Notice = ConnectionError = null;
                Clock = Clock.WithoutSnapshot();
                dashboard.Reset();
            }
            else
            {
                if (IsDemo) Data = Demo.Snapshot(Now);
                if (Data != null) Data = next.Limit(Data);
                Clock.Force = true;
            }
        }
        if (next.Enabled && !old.Enabled)
        {
            try { Key = credentials.Read(); }
            catch (System.ComponentModel.Win32Exception) { ConnectionError = "无法读取 Windows 凭据管理器。"; }
        }
        if (next.Enabled != old.Enabled || !next.DisabledProviders.SetEquals(old.DisabledProviders) || !VisibleTabs.Any(t => t.Id == Selected.Id)) Home();
        else Schedule();
    }

    internal void SelectTab(PanelTab tab)
    {
        if (validating || Actions.Sending || VisibleTabs.FirstOrDefault(t => t.Id == tab.Id) is not { } target) return;
        if (Selected.Id != target.Id || Page.Content == dashboard && target == PanelTab.Home) dashboard.Reset();
        Selected = target;
        Navigate(target.View == "catalog" ? market : Multiple ? dashboard : !Options.Enabled ? inactive :
            !Live && !IsDemo || Data == null && Clock.Blocked ? connect : dashboard);
    }

    internal string? SiteAddress => Selected.View != "catalog" && (Selected.Provider == QQGPlugin.PluginId ||
        (!Live && Multiple && ActiveAccounts.All(a => a.Account.Provider == QQGPlugin.PluginId)))
        ? Registry[QQGPlugin.PluginId].Manifest.Origins["website"] : Options.Enabled ? Manifest.Origins["website"] + "/" : null;

    internal void OpenSite()
    {
        if (SiteAddress is { } site) Browse(site);
    }

    internal void ShowPlugins()
    {
        if (validating || Actions.Sending) return;
        Hide();
        if (settingsWindow == null)
        {
            settingsWindow = new(this);
            settingsWindow.Closed += (_, _) => settingsWindow = null;
        }
        settingsWindow.Show();
        settingsWindow.Activate();
    }

    internal void ShowPluginsForQQG()
    {
        ShowPlugins();
        settingsWindow?.ManageProvider(Registry[QQGPlugin.PluginId].Manifest);
    }

    internal void ClosePlugins() => settingsWindow?.Close();

    internal void OpenConnection()
    {
        settingsWindow?.Close();
        ShowPanel?.Invoke();
        SettingsPage();
    }

    void PluginsClick(object s, RoutedEventArgs e) => ShowPlugins();
    void ExtraClick(object s, RoutedEventArgs e)
    {
        if (ExtraTab.Tag is PanelTab t) SelectTab(t);
    }
    void MoreClick(object s, RoutedEventArgs e)
    {
        var menu = new ContextMenu { PlacementTarget = MoreTabs };
        foreach (var tab in VisibleTabs)
        {
            var item = new MenuItem
            {
                Header = TabName(tab),
                IsChecked = Selected.Id == tab.Id
            };
            item.Click += (_, _) => SelectTab(tab);
            menu.Items.Add(item);
        }
        menu.Items.Add(new Separator());
        var settings = new MenuItem { Header = "插件与页签管理…" };
        settings.Click += PluginsClick;
        menu.Items.Add(settings);
        menu.IsOpen = true;
    }
}
