namespace Narwhal;

internal partial class PluginWindow : Window
{
    readonly PanelWindow app;
    bool layout, extra;
    readonly CancellationTokenSource lifetime = new();
    public PluginWindow(PanelWindow host)
    {
        app = host;
        InitializeComponent();
        Filter.ItemsSource = new[] { "7 天内到期", "运行中", "已停止" };
        Filter.SelectedIndex = 0;
        Provider.ItemsSource = app.Registry.Manifests.ToArray();
        Provider.SelectedItem = app.Manifest;
        Closed += (_, _) => { lifetime.Cancel(); KeyInput.Clear(); };
        Render();
    }
    void Apply(Action<PluginOptions> change)
    {
        Feedback.Text = "";
        try { app.Configure(change); }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        { Feedback.Text = "保存失败，请检查本机存储。"; }
        Render();
    }
    void EnableClick(object sender, RoutedEventArgs e) => Apply(o => o.Enabled = Enabled.IsChecked == true);
    void ReadOnlyClick(object sender, RoutedEventArgs e) => Apply(o => o.Grants.ExceptWith(PluginOptions.Writes));
    void FeaturesClick(object sender, RoutedEventArgs e) { extra = layout = false; Render(); }
    void LayoutClick(object sender, RoutedEventArgs e) { extra = false; layout = true; Render(); }
    void MoreAccountsClick(object sender, RoutedEventArgs e) { extra = true; layout = false; Render(); }
    void OpenQQG(object sender, RoutedEventArgs e) => Browse("https://www.qqg.net/security.htm");
    void ProviderChanged(object sender, SelectionChangedEventArgs e)
    {
        if (KeyInput == null) return;
        KeyInput.Clear();
        Username.Clear();
        bool qqg = Provider.SelectedItem is PluginManifest { Id: QQGPlugin.PluginId };
        QQGFields.Visibility = ShowIf(qqg);
        KeyTitle.Text = qqg ? "API Token" : "API Key";
        Feedback.Text = "";
        RenderAccounts();
    }
    async void AddAccountClick(object sender, RoutedEventArgs e)
    {
        if (Provider.SelectedItem is not PluginManifest provider) return;
        var secret = KeyInput.Password;
        KeyInput.Clear();
        IsEnabled = false;
        Feedback.Text = "正在验证…";
        try
        {
            await app.AddAccount(provider.Id, Alias.Text, secret, lifetime.Token, Username.Text);
            Username.Clear();
            Alias.Clear();
            Feedback.Text = "已添加只读监控账号。";
        }
        catch (OperationCanceledException) { }
        catch (Exception ex) { Feedback.Text = ex is CloudError ? ex.Message : "验证或保存账号失败。"; }
        finally { IsEnabled = true; if (!lifetime.IsCancellationRequested) Render(); }
    }

    internal void ManageProvider(PluginManifest provider)
    {
        Provider.SelectedItem = provider;
        extra = true;
        layout = false;
        Render();
    }

    void RenderAccounts()
    {
        var available = Provider.SelectedItem is PluginManifest provider && app.Available(provider.Id);
        Account.IsEnabled = app.Options.Enabled || app.Multiple;
        AddAccount.IsEnabled = !app.IsDemo && app.AccountError == null && available;
        if (!available) Feedback.Text = "请先在「插件与功能」中启用此服务商。";
        if (app.AccountError != null) Feedback.Text = app.AccountError;
        AccountList.Children.Clear();
        foreach (var row in app.Accounts)
        {
            var entry = row.Account;
            void Save(ReadAccount? value)
            {
                try { app.EditAccount(row, value); Feedback.Text = ""; }
                catch { Feedback.Text = "修改失败，请检查本机存储和凭据。"; }
                RenderAccounts();
            }
            var items = new StackPanel();
            items.Children.Add(new TextBlock { Text = row.Label, FontWeight = FontWeights.SemiBold });
            if (row.Clock.Error != null) items.Children.Add(new TextBlock { Text = row.Clock.Error });
            items.Children.Add(Toggle("启用监控", !entry.Paused, value => Save(entry with { Paused = !value })));
            items.Children.Add(Toggle("CPU 与内存", entry.Metrics, value => Save(entry with { Metrics = value })));
            items.Children.Add(Toggle("月流量", entry.Traffic, value => Save(entry with { Traffic = value })));
            items.Children.Add(Tool("断开并删除凭据", () =>
            {
                if (MessageBox.Show(this, "移除此账号的本机密钥和缓存？", "断开账号",
                    MessageBoxButton.OKCancel, MessageBoxImage.Question, MessageBoxResult.Cancel) == MessageBoxResult.OK)
                    Save(null);
            }));
            AccountList.Children.Add(new Border { Child = items, Padding = new Thickness(15), Style = (Style)FindResource("Card") });
        }
    }

    void AccountClick(object sender, RoutedEventArgs e) => app.OpenConnection();
    void AddClick(object sender, RoutedEventArgs e)
    {
        Apply(o =>
        {
            if (o.AddFilter(app.Manifest, TabName.Text, PluginOptions.Filters[Filter.SelectedIndex])) TabName.Clear();
            else Feedback.Text = "请输入 1–16 个字符的名称，请勿重名。";
        });
    }
    static CheckBox Toggle(string text, bool value, Action<bool> changed)
    {
        var control = new CheckBox { Content = new TextBlock { Text = text }, IsChecked = value,
            VerticalContentAlignment = VerticalAlignment.Center, Margin = new Thickness(0, 6, 0, 6) };
        control.SetResourceReference(ForegroundProperty, "Ink");
        control.Click += (_, _) => changed(control.IsChecked == true);
        return control;
    }
    static Button Tool(string text, Action click, bool enabled = true)
    {
        var button = new Button { Content = text, IsEnabled = enabled, Margin = new Thickness(3, 1, 0, 1) };
        button.Click += (_, _) => click();
        return button;
    }
    void Render()
    {
        var o = app.Options;
        var spec = app.Manifest;
        Permissions.Visibility = ShowIf(!layout && !extra);
        ReadPage.Visibility = ShowIf(extra);
        MoreAccounts.SetResourceReference(BackgroundProperty, extra ? "CardFill" : "Field");
        if (extra) RenderAccounts(); else { KeyInput.Clear(); Username.Clear(); }
        LayoutPage.Visibility = ShowIf(layout);
        Features.SetResourceReference(BackgroundProperty, layout || extra ? "Field" : "CardFill");
        LayoutButton.SetResourceReference(BackgroundProperty, layout ? "CardFill" : "Field");
        Account.IsEnabled = o.Enabled || app.Multiple;
        Enabled.Content = spec.DisplayName;
        Enabled.IsChecked = o.Enabled;
        Status.Text = $"内置 · v{spec.Version} · " + (!o.Enabled ? "已停用" :
            app.IsDemo ? "演示" : app.Live ? "已连接" : "未连接");
        OtherProviders.Children.Clear();
        foreach (var other in app.Registry.Manifests.Where(m => m.Id != spec.Id))
        {
            bool on = app.Available(other.Id);
            var panel = new StackPanel();
            panel.Children.Add(Toggle($"{other.DisplayName} · 内置 v{other.Version} · 只读监控", on, enabled => Apply(x =>
            {
                if (enabled) x.DisabledProviders.Remove(other.Id);
                else x.DisabledProviders.Add(other.Id);
            })));
            panel.Children.Add(Tool($"管理 {other.DisplayName} 账号…", () => ManageProvider(other), on));
            OtherProviders.Children.Add(new Border { Child = panel, Padding = new Thickness(15), Style = (Style)FindResource("Card") });
        }
        Capabilities.Children.Clear();
        foreach (var cap in spec.Capabilities.Where(c => c.Id != "instances.read"))
        {
            var dependency = spec.Capabilities.FirstOrDefault(c => (cap.Requires ?? []).Contains(c.Id) && !o.Grants.Contains(c.Id));
            var check = Toggle(cap.Title + (dependency == null ? "" : " · 需先开启" + dependency.Title),
                o.Grants.Contains(cap.Id), on => Apply(x => x.Set(spec, cap.Id, on)));
            check.IsEnabled = dependency == null && o.Enabled && (cap.Scope == "plugin" || app.Live || app.IsDemo);
            Capabilities.Children.Add(check);
        }
        ReadOnlyButton.IsEnabled = o.Enabled && o.Grants.Overlaps(PluginOptions.Writes);
        Entries.Children.Clear();
        foreach (var t in o.Tabs)
        {
            var i = o.Tabs.IndexOf(t);
            void Move(int to) => Apply(x => (x.Tabs[i], x.Tabs[to]) = (x.Tabs[to], x.Tabs[i]));
            var tools = new StackPanel { Orientation = Orientation.Horizontal };
            tools.Children.Add(Tool("↑", () => Move(i - 1), i > 0));
            tools.Children.Add(Tool("↓", () => Move(i + 1), i + 1 < o.Tabs.Count));
            tools.Children.Add(Tool("移除", () => Apply(x => x.Tabs.RemoveAt(i))));
            DockPanel.SetDock(tools, Dock.Right);
            var source = t.Provider == null ? "自定义" : app.Registry[t.Provider].Manifest.DisplayName
                + (t.Hidden || app.VisibleTabs.Contains(t) ? "" : " · 暂不可用");
            var check = Toggle(t.Title + " · " + source, !t.Hidden, on => Apply(x => x.Tabs[i] = t with { Hidden = !on }));
            Entries.Children.Add(new DockPanel { Children = { tools, check } });
        }
        foreach (var plugin in app.Registry.Manifests)
            foreach (var t in plugin.Ui.Tabs.Where(t => o.Tabs.All(x => x.Id != plugin.Id + "/" + t.Id)))
                Entries.Children.Add(Tool("添加「" + t.Title + "」 · " + plugin.DisplayName, () => Apply(x => x.Add(plugin, t))));
        Fields.Children.Clear();
        foreach (var field in new[] { "CPU 与内存", "月流量", "到期日", "价格" })
            Fields.Children.Add(Toggle(field, !o.HiddenFields.Contains(field), on => Apply(x =>
            {
                if (on) x.HiddenFields.Remove(field);
                else x.HiddenFields.Add(field);
            })));
    }
}
