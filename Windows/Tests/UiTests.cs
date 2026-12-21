using System.IO;
using System.Net.Http;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using Narwhal;
using Xunit;

public class UiTests
{
    [Fact]
    public async Task OfflinePanelWalkthrough()
    {
        var done = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var thread = new Thread(() =>
        {
            try
            {
                Run();
                done.SetResult();
            }
            catch (Exception e) { done.SetException(e); }
        });
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        await done.Task.WaitAsync(TimeSpan.FromSeconds(25));
    }

    static void Run()
    {
        var root = Path.Combine(Path.GetTempPath(), Guid.NewGuid().ToString());
        var app = new Application { ShutdownMode = ShutdownMode.OnExplicitShutdown };
        SynchronizationContext.SetSynchronizationContext(new DispatcherSynchronizationContext(app.Dispatcher));
        app.Resources = new ResourceDictionary { Source = new Uri("/WhaleDock;component/Styles.xaml", UriKind.Relative) };
        Display.Theme(app.Resources, false);
        bool offline = false;
        var handler = new FakeHandler(req =>
        {
            if (offline) throw new HttpRequestException();
            var route = req.RequestUri!.AbsolutePath;
            var body = route.EndsWith("/user/me") ? """{"available_balance":9.99}""" :
                """{"page":1,"total":1,"vms":[{"id":"c130d669-83c3-498c-97bb-2fa1217b25b5","status":"running","remark":"Simulation"}]}""";
            return new System.Net.Http.HttpResponseMessage(System.Net.HttpStatusCode.OK)
            { Content = new StringContent("{\"code\":0,\"data\":" + body + "}") };
        });
        var vault = new Credentials("WhaleDock-Test/" + Guid.NewGuid());
        var panel = new PanelWindow(new CloudApi(handler), root, vault, new QQGPlugin(new FakeHandler(QQGTests.Serve)))
        {
            ShowActivated = false,
            Topmost = false,
            Left = -10000,
            Top = -10000
        };
        void Render(string name)
        {
            panel.UpdateLayout();
            panel.Dispatcher.Invoke(() => { }, DispatcherPriority.ContextIdle);
            var view = panel.Root;
            Assert.InRange(view.ActualWidth, 397, 399);
            Assert.InRange(view.ActualHeight, panel.MinHeight - 1, panel.MaxHeight + 1);
            if (Environment.GetEnvironmentVariable("NARWHAL_SNAPSHOTS") is not { } dir) return;
            Directory.CreateDirectory(dir);
            var bmp = new RenderTargetBitmap((int)Math.Round(view.ActualWidth * 2), (int)Math.Round(view.ActualHeight * 2), 192, 192, PixelFormats.Pbgra32);
            bmp.Render(view);
            var png = new PngBitmapEncoder();
            png.Frames.Add(BitmapFrame.Create(bmp));
            using var file = File.Create(Path.Combine(dir, name + ".png"));
            png.Save(file);
        }
        static void Click(Button button) => button.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        try
        {
            panel.Home();
            panel.Show();
            panel.Dispatcher.Invoke(() => { }, DispatcherPriority.ContextIdle);
            Display.Theme(app.Resources, false);
            panel.Render();
            Render("start");
            var qqgSettings = new PluginWindow(panel);
            qqgSettings.ManageProvider(panel.Registry[QQGPlugin.PluginId].Manifest);
            Assert.Equal(Visibility.Visible, qqgSettings.QQGFields.Visibility);
            Assert.Equal("API Token", qqgSettings.KeyTitle.Text);
            qqgSettings.Username.Text = "user@example.test";
            qqgSettings.KeyInput.Password = "example-secret";
            qqgSettings.ManageProvider(panel.Manifest);
            Assert.Equal(Visibility.Collapsed, qqgSettings.QQGFields.Visibility);
            Assert.Empty(qqgSettings.Username.Text);
            Assert.Empty(qqgSettings.KeyInput.Password);
            qqgSettings.Close();
            Click(((ConnectView)panel.Page.Content).Try);
            Render("home");
            var list = Assert.IsType<Dashboard>(panel.Page.Content);
            Assert.Equal(2, list.Rows.Items.Count);
            Assert.InRange(panel.ActualHeight, 549, 551);
            Assert.Equal("1", list.Issues.Text);
            list.Filter.SelectedIndex = 1;
            Assert.Single(list.Rows.Items.Cast<CardModel>());
            list.Filter.SelectedIndex = 0;
            list.Rows.UpdateLayout();
            var vm = panel.Data!.Instances[0];
            var row = (ListBoxItem)list.Rows.ItemContainerGenerator.ContainerFromIndex(0);
            static Button? FindButton(DependencyObject parent)
            {
                if (parent is Button { IsVisible: true } b) return b;
                for (var i = 0; i < VisualTreeHelper.GetChildrenCount(parent); i++)
                    if (FindButton(VisualTreeHelper.GetChild(parent, i)) is { } child) return child;
                return null;
            }
            Click(FindButton(row)!);
            Render("detail");
            Assert.InRange(panel.ActualHeight, 552, 826);
            row = (ListBoxItem)list.Rows.ItemContainerGenerator.ContainerFromIndex(0);
            Click(FindButton(row)!);
            Render("collapsed");
            Assert.InRange(panel.ActualHeight, 549, 551);
            panel.Begin(vm, Operation.Renew);
            Render("renew");
            Assert.InRange(panel.ActualHeight, 549, 551);
            var action = Assert.IsType<ActionView>(panel.Page.Content);
            Assert.Contains("0.50", action.Summary.Text);
            panel.Home();
            panel.Terminal(vm);
            var terminal = Assert.IsType<TerminalView>(panel.Page.Content);
            Click(terminal.Connect);
            terminal.Draft.Text = "uptime";
            Render("terminal");
            Click(terminal.Send);
            Assert.Equal(Visibility.Visible, terminal.Editor.Visibility);
            Render("confirm");
            var frame = new DispatcherFrame();
            var wait = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(650) };
            wait.Tick += (_, _) => { wait.Stop(); frame.Continue = false; };
            wait.Start();
            Dispatcher.PushFrame(frame);
            Assert.True(terminal.Accept.IsEnabled);
            Click(terminal.Accept);
            Assert.Contains("模拟发送", terminal.Output.Text);
            Assert.Empty(terminal.Draft.Text);
            terminal.Draft.Text = "free -m";
            Click(terminal.Manage);
            Render("commands");
            panel.Hide();
            Assert.Empty(terminal.Draft.Text);
            Assert.Empty(terminal.Output.Text);
            panel.Show();
            panel.SettingsPage();
            Render("settings");
            panel.Shop();
            var market = Assert.IsType<MarketView>(panel.Page.Content);
            market.InStock.IsChecked = false;
            market.InStock.RaiseEvent(new RoutedEventArgs(CheckBox.ClickEvent));
            Render("allPlans");
            Assert.InRange(panel.ActualHeight, 552, 826);
            market.InStock.IsChecked = true;
            market.InStock.RaiseEvent(new RoutedEventArgs(CheckBox.ClickEvent));
            Assert.Equal(new[] { "全部地区", "JP · 日本", "US · 美国" }, market.Region.Items.Cast<string>());
            market.Region.SelectedIndex = 2;
            Assert.Equal("US · 美国", market.Region.SelectedItem);
            Assert.Equal("US", Assert.Single(market.Rows.Items.Cast<PlanCard>()).Plan.Region);
            Render("region");
            Assert.InRange(panel.ActualHeight, 549, 551);
            market.Region.SelectedIndex = 0;
            market.Budget.Text = "1.50";
            market.Ram.SelectedIndex = 4;
            Display.Theme(app.Resources, true);
            Render("market");
            Assert.Equal(2, market.Rows.Items.Count);
            market.Query.Text = "东京 CN2";
            Assert.Single(market.Rows.Items.Cast<PlanCard>());
            panel.Home();
            Render("dark");
            Assert.Equal(0, handler.Count);
            panel.Disconnect();
            Assert.Null(panel.Data);
            var form = Assert.IsType<ConnectView>(panel.Page.Content);
            form.Secret.Password = "simulated-only";
            Click(form.Submit);
            Render("mock");
            Assert.Equal("simulated-only", vault.Read());
            Assert.True(panel.Live);
            var header = Assert.Single(list.Rows.Items.OfType<AccountHeader>());
            Assert.Equal("https://dash.fuckip.me/", header.Website);
            Assert.Equal("1", header.Count);
            var original = panel.Data!;
            var instances = Enumerable.Range(0, 60).Select(i => original.Instances[0] with
                { Id = Guid.NewGuid(), Remark = $"Test {i}" }).ToArray();
            panel.Data = original with { Instances = instances[..3] };
            panel.Render();
            Render("three");
            Assert.InRange(panel.ActualHeight, 552, 823);
            panel.Data = original with { Instances = instances };
            panel.Render();
            Render("many");
            Assert.InRange(panel.ActualHeight, 824, 826);
            Assert.Null(list.Rows.ItemContainerGenerator.ContainerFromIndex(59));
            panel.SetAvailableHeight(630);
            Render("limited");
            Assert.InRange(panel.ActualHeight, 629, 631);
            panel.SetAvailableHeight(480);
            Render("smallScreen");
            Assert.InRange(panel.ActualHeight, 479, 481);
            panel.SetAvailableHeight(double.PositiveInfinity);
            list.Search.Text = "Test 59";
            Render("filtered");
            Assert.InRange(panel.ActualHeight, 549, 551);
            list.Search.Clear();
            Render("cleared");
            Assert.InRange(panel.ActualHeight, 824, 826);
            panel.ToggleGroup(null);
            panel.Render();
            Render("groupCollapsed");
            Assert.InRange(panel.ActualHeight, 549, 551);
            Assert.True(Assert.Single(list.Rows.Items.OfType<AccountHeader>()).Collapsed);
            Assert.Empty(list.Rows.Items.OfType<CardModel>());
            panel.ToggleGroup(null);
            panel.Render();
            Render("groupExpanded");
            Assert.InRange(panel.ActualHeight, 824, 826);
            panel.Data = original;
            panel.Render();
            Assert.Single(list.Rows.Items.OfType<CardModel>());
            Assert.Equal(1, handler.Count);
            Assert.Null(panel.Data!.Balance);
            Assert.False(panel.Options.Allows(Operation.Renew));
            panel.Configure(o => o.Set(panel.Manifest, "balance.read", true));
            Assert.Equal(3, handler.Count);
            Assert.Equal(9.99m, panel.Data!.Balance);
            panel.Hide();
            panel.Show();
            Assert.Equal(3, handler.Count);
            var previous = panel.Data;
            offline = true;
            panel.RefreshActive();
            Assert.Same(previous, panel.Data);
            Assert.False(panel.Healthy);
            Assert.True(panel.Clock.Dim(Display.Now));
            panel.SettingsPage();
            form.Secret.Password = "wrong";
            Click(form.Submit);
            Assert.Equal("simulated-only", vault.Read());
            offline = false;
            panel.RefreshActive();
            Assert.True(panel.Healthy);
            panel.Configure(o => o.Enabled = false);
            Assert.False(panel.Live);
            Assert.Null(panel.Data);
            Assert.Equal("simulated-only", vault.Read());
            var count = handler.Count;
            panel.Shop();
            panel.RefreshActive();
            Assert.Equal(count, handler.Count);
            panel.Configure(o => o.Enabled = true);
            Assert.True(panel.Live);
            panel.Disconnect();
            Assert.Null(vault.Read());

            var qqg = panel.Registry[QQGPlugin.PluginId].Manifest;
            panel.Configure(o => { o.Enabled = false; o.Add(qqg, qqg.Ui.Tabs.Single()); });
            var adding = panel.AddAccount(qqg.Id, "QQG test", "test-token", default, "u@example.test");
            Render("qqg");
            Assert.True(adding.IsCompletedSuccessfully, adding.Exception?.Message);
            var source = Assert.Single(panel.Accounts);
            panel.SelectTab(panel.VisibleTabs.Single(t => t.Provider == qqg.Id));
            Assert.Equal("1 / 1", list.Running.Text);
            var state = source.Data;
            var vmWithLargeId = Assert.Single(list.Rows.Items.OfType<CardModel>()).Vm with { ExternalId = "4294967295" };
            var qqgCard = new CardModel(vmWithLargeId, panel, Display.Now, null, source);
            Assert.Equal("https://www.qqg.net/productdetail.htm?id=4294967295", qqgCard.QQGUrl);
            Assert.Equal(Visibility.Visible, qqgCard.QQGLink);
            var accountFile = Path.Combine(root, "read-accounts.json");
            using (File.Open(accountFile, FileMode.Open, FileAccess.Read, FileShare.Read))
            {
                var failure = Record.Exception(() => panel.EditAccount(source, null));
                Assert.True(failure is IOException or UnauthorizedAccessException);
            }
            Assert.Equal(source.Account, Assert.Single(LocalFiles.Read<List<ReadAccount>>(accountFile, [])));
            Assert.Same(source, Assert.Single(panel.Accounts));
            Assert.NotNull(source.Account.Vault.Read());
            Assert.Same(state, source.Data);

            Click(panel.Reload);
            Assert.True(source.Busy);
            Assert.Equal("同步中…", Assert.Single(list.Rows.Items.OfType<AccountHeader>()).Stamp);
            Assert.False(panel.Reload.IsEnabled);
            Render("qqgRefreshed");
            Assert.False(source.Busy);
            Assert.True(panel.Reload.IsEnabled);
            Assert.NotSame(state, source.Data);
            Assert.NotEqual("同步中…", Assert.Single(list.Rows.Items.OfType<AccountHeader>()).Stamp);
            panel.EditAccount(source, null);
            Assert.Empty(panel.Accounts);
            Assert.Empty(LocalFiles.Read<List<ReadAccount>>(accountFile, [source.Account]));
            Assert.Null(source.Account.Vault.Read());
            Assert.Null(source.Data);
        }
        finally
        {
            panel.Stop();
            foreach (var source in panel.Accounts) source.Account.Vault.Delete();
            vault.Delete();
            panel.Close();
            app.Shutdown();
        }
    }
}
