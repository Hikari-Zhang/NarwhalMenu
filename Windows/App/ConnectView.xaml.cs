namespace Narwhal;

internal partial class ConnectView : UserControl
{
    readonly PanelWindow app;
    readonly int[] options = [5, 10, 15, 30, 60, 120, 300, 600];
    public ConnectView(PanelWindow host)
    {
        app = host;
        InitializeComponent();
        Scale.ItemsSource = new[] { "字节 ÷ 1024³", "字节 ÷ 1000³", "直接使用 GB" };
        Presets.ItemsSource = options.Select(v => $"{v} 秒").Append("自定义").ToArray();
    }
    public void Clear() { Secret.Clear(); Feedback.Text = ""; }
    public void Open()
    {
        Intro.Visibility = ShowIf(app.Data == null && app.Options.Enabled);
        ScaleRow.Visibility = ShowIf(app.Options.Enabled);
        QQG.Visibility = ShowIf(!app.Live && !app.Multiple && app.Available(QQGPlugin.PluginId)
            && app.Registry.Manifests.Any(x => x.Id == QQGPlugin.PluginId));
        Welcome.Text = app.Live ? "重新验证 API Key" : "连接" + app.Manifest.DisplayName;
        Account.Visibility = ShowIf(!app.IsDemo && app.Options.Enabled);
        Preferences.Visibility = ShowIf(app.Data != null || app.Multiple);
        Try.Visibility = ShowIf(!app.Live);
        Disconnect.Visibility = Retry.Visibility = ShowIf(app.Live);
        Seconds.Text = app.Prefs.Interval.ToString();
        int index = Array.IndexOf(options, app.Prefs.Interval);
        Presets.SelectedIndex = index < 0 ? options.Length : index;
        Scale.SelectedIndex = app.Prefs.Scale;
        Scale.IsEnabled = !app.IsDemo;
        UpdateState();
    }
    public void UpdateState()
    {
        Account.IsEnabled = !app.Busy;
        Retry.IsEnabled = Now >= app.Clock.RetryAt;
        Submit.IsEnabled = Secret.SecurePassword.Length > 0 && Now >= app.Clock.RetryAt;
        Feedback.Text = app.ConnectionError ?? app.Clock.Error ?? (app.Busy ? "正在验证…" : "");
    }
    void Preset(object s, RoutedEventArgs e)
    {
        if (Presets.SelectedIndex >= 0 && Presets.SelectedIndex < options.Length)
            Seconds.Text = options[Presets.SelectedIndex].ToString();
    }
    public void Error(string text) => Feedback.Text = text;
    void Save(object s, RoutedEventArgs e)
    {
        if (!int.TryParse(Seconds.Text, out var interval) || interval is < 5 or > 600)
        { Error("请输入 5 至 600 之间的整数。"); return; }
        try { app.Save(new Settings(interval, Scale.SelectedIndex)); Error("设置已保存。"); }
        catch { Error("设置保存失败，请检查本机存储。"); }
    }
    void Login(object s, RoutedEventArgs e) { app.Hide(); Browse(app.Manifest.Origins["website"] + "/"); }
    void InputChanged(object s, RoutedEventArgs e) { if (Submit != null) Submit.IsEnabled = Secret.SecurePassword.Length > 0 && Now >= app.Clock.RetryAt; }
    void Enter(object s, KeyEventArgs e) { if (e.Key == Key.Enter && Submit.IsEnabled) Connect(s, e); }
    void Connect(object s, RoutedEventArgs e) { var key = Secret.Password; Secret.Clear(); app.Fetch(key); }
    void RetryClick(object s, RoutedEventArgs e) => app.Fetch();
    void QQGClick(object s, RoutedEventArgs e) => app.ShowPluginsForQQG();
    void DemoClick(object s, RoutedEventArgs e) => app.TryDemo();
    void Forget(object s, RoutedEventArgs e)
    {
        if (MessageBox.Show(app, "移除本机 API Key？快捷命令及待核对记录将保留，官网密钥不受影响。",
            "断开账号", MessageBoxButton.OKCancel, MessageBoxImage.Question, MessageBoxResult.Cancel) == MessageBoxResult.OK)
            app.Disconnect();
    }
}
