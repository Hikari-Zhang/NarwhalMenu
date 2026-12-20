using System.Text;

namespace Narwhal;

internal partial class TerminalView : UserControl
{
    enum Mode { Main, Manager, Edit, Delete, Confirm }
    readonly PanelWindow app;
    internal Instance Vm { get; }
    readonly CommandStore store;
    readonly Transcript transcript = new();
    readonly DispatcherTimer paint = new() { Interval = TimeSpan.FromMilliseconds(75) };
    List<Shortcut> items = [];
    CancellationTokenSource? connection;
    ConsoleChannel? channel;
    bool connected, sending, unreadable, ended;
    Mode mode;
    Shortcut? selected;
    int revision;
    public TerminalView(PanelWindow host, Instance vm)
    {
        app = host;
        Vm = vm;
        InitializeComponent();
        Title.Text = vm.Name + " · 命令";
        Target.Text = $"{vm.Region}  {vm.Id}";
        Info.Text = "未连接";
        store = new(app.Folder, vm, app.IsDemo);
        try { items = store.Read(); }
        catch { unreadable = true; Add.IsEnabled = false; Info.Text = "无法读取快捷命令，已保留原始数据。"; }
        paint.Tick += (_, _) => Paint();
        DataObject.AddPastingHandler(Draft, ValidatePaste);
        DataObject.AddPastingHandler(Line, ValidatePaste);
        Render();
    }

    void ValidatePaste(object sender, DataObjectPastingEventArgs e)
    {
        if (e.DataObject.GetData(DataFormats.UnicodeText) is not string text || !Shortcut.Valid(text))
        {
            e.CancelCommand();
            Info.Text = "请粘贴有效的单行命令。";
        }
    }
    void Paint()
    {
        if (transcript.Take() is not { } text) return;
        Output.Text = text;
        Output.ScrollToEnd();
    }

    async void Toggle(object sender, RoutedEventArgs e)
    {
        if (connection != null) { Stop("已断开，已发送的命令可能仍在运行。"); return; }
        if (!app.CanConnect(Vm) || ended) return;
        Clear(sender, e);
        var session = connection = new CancellationTokenSource();
        var ct = session.Token;
        Info.Text = "正在核对实例并连接…";
        Render();
        if (app.IsDemo)
        {
            connected = true;
            Info.Text = "离线演示";
            Output.Text = "模拟终端 · 不连接服务器\n$ ";
            Render();
            return;
        }
        try
        {
            var latest = await app.Api.Detail(Vm.Id, app.Key!, ct);
            if (connection != session) return;
            if (!app.CanConnect(Vm) || !Vm.SameTarget(latest)) { Stop("实例状态变化，请刷新后重试。"); return; }
            var socket = channel = app.Api.CreateChannel();
            await socket.Connect(Vm.Id, app.Key!, ct);
            if (connection != session) return;
            connected = true;
            Info.Text = "已连接";
            Render();
            paint.Start();
            await socket.Read(transcript, ct);
        }
        catch (Exception) { /* Never surface a WebSocket URL containing the token. */ }
        if (connection == session) Stop(connected ? "连接已断开，请先核对命令执行结果。" : "无法连接，请核对实例状态和控制台权限。");
    }

    void Stop(string reason)
    {
        var old = connection;
        connection = null;
        connected = sending = false;
        old?.Cancel();
        channel?.Dispose();
        channel = null;
        old?.Dispose();
        paint.Stop();
        Paint();
        Info.Text = reason;
        if (mode == Mode.Confirm) mode = Mode.Main;
        Render();
    }
    public void End()
    {
        ended = true;
        Stop("");
        transcript.Clear();
        Output.Clear();
        Draft.Clear();
        Line.Clear();
    }

    void Render()
    {
        revision++;
        Main.Visibility = ShowIf(mode == Mode.Main);
        Manager.Visibility = ShowIf(mode == Mode.Manager);
        Editor.Visibility = ShowIf(mode is Mode.Edit or Mode.Delete or Mode.Confirm);
        Connect.Content = connection == null ? "连接" : "断开";
        Manage.IsEnabled = !sending;
        Quick.Children.Clear();
        foreach (var item in items.Take(2))
        {
            var button = MakeButton(item.Name, () => Preview(item));
            button.IsEnabled = app.Options.Allows("console.send") && connected && !sending;
            button.ToolTip = item.Line;
            button.MaxWidth = 114;
            Quick.Children.Add(button);
        }
        More.Visibility = ShowIf(items.Count > 2);
        More.IsEnabled = app.Options.Allows("console.send") && connected && !sending;
        UpdateSend();
        if (mode != Mode.Manager) return;
        Entries.Children.Clear();
        foreach (var item in items)
        {
            var row = new DockPanel();
            var tools = new StackPanel { Orientation = Orientation.Horizontal };
            tools.Children.Add(MakeButton("置顶", () => Save([item, .. items.Where(i => i.Id != item.Id)])));
            tools.Children.Add(MakeButton("编辑", () => Edit(item, Mode.Edit)));
            tools.Children.Add(MakeButton("删除", () => Edit(item, Mode.Delete)));
            DockPanel.SetDock(tools, Dock.Right);
            row.Children.Add(tools);
            row.Children.Add(new TextBlock { Text = item.Name, FontWeight = FontWeights.SemiBold });
            var stack = new StackPanel();
            stack.Children.Add(row);
            stack.Children.Add(new TextBlock { Text = item.Line, ToolTip = item.Line, Style = (Style)FindResource("Muted") });
            Entries.Children.Add(new Border { Child = stack, Style = (Style)FindResource("Card") });
        }
    }

    static Button MakeButton(string title, Action click)
    {
        var b = new Button { Content = new TextBlock { Text = title }, Margin = new Thickness(0, 0, 4, 0) };
        b.Click += (_, _) => click();
        return b;
    }
    void MoreClick(object s, RoutedEventArgs e)
    {
        var menu = new ContextMenu { PlacementTarget = More };
        foreach (var item in items.Skip(2))
        {
            var entry = new MenuItem { Header = item.Name, ToolTip = item.Line };
            entry.Click += (_, _) => Preview(item);
            menu.Items.Add(entry);
        }
        menu.IsOpen = true;
    }
    void UpdateSend()
    {
        if (Send == null || Draft == null || Help == null) return;
        bool valid = Shortcut.Valid(Draft.Text);
        Send.IsEnabled = app.Options.Allows("console.send") && connected && !sending && valid;
        Help.Text = !valid && Draft.Text.Length > 0 ? "仅支持 4096 字节以内的单行命令。" : "请先查看终端提示，确认可以输入命令。";
    }
    void Changed(object s, RoutedEventArgs e) => UpdateSend();
    void Enter(object s, KeyEventArgs e) { if (e.Key == Key.Enter) Preview(null); }
    void Preview(object s, RoutedEventArgs e) => Preview(null);
    void Preview(Shortcut? item)
    {
        if (!connected || sending || mode != Mode.Main || !app.Options.Allows("console.send") || !app.CanConnect(Vm) || !Shortcut.Valid(item?.Line ?? Draft.Text)) return;
        Edit(item, Mode.Confirm);
    }
    async void Edit(Shortcut? item, Mode next)
    {
        selected = item;
        mode = next;
        bool edit = next == Mode.Edit;
        Heading.Text = edit ? (item == null ? "新增快捷命令" : "编辑快捷命令") : next == Mode.Delete ? "删除快捷命令？" : "核对目标与命令";
        Label.Text = item?.Name ?? "";
        Label.Visibility = ShowIf(edit || item != null);
        Line.Text = item?.Line ?? Draft.Text;
        Label.IsReadOnly = Line.IsReadOnly = !edit;
        Caution.Text = edit ? "仅在本机明文保存，请勿保存密码、密钥或令牌。" :
            next == Mode.Delete ? "只删除此 VPS 在本机保存的快捷命令。" : "发送后无法撤回，请核对上方实例 ID 及完整命令。";
        Accept.Content = edit ? "保存" : next == Mode.Delete ? "确认删除" : "确认发送";
        Render();
        int id = revision;
        Accept.IsEnabled = edit;
        if (!edit) { await Task.Delay(500); if (id == revision) Accept.IsEnabled = true; }
    }
    void Save(List<Shortcut> next)
    {
        if (unreadable) return;
        try { store.Save(next); }
        catch { Info.Text = "无法保存，请检查本机存储。"; return; }
        items = next;
        mode = Mode.Manager;
        Render();
    }
    async void Confirm(object sender, RoutedEventArgs e)
    {
        if (ended || !Accept.IsEnabled) return;
        if (mode == Mode.Delete) { Save(items.Where(i => i.Id != selected?.Id).ToList()); return; }
        if (mode == Mode.Edit)
        {
            var item = new Shortcut(selected?.Id ?? Guid.NewGuid(), Label.Text.Trim(), Line.Text);
            if (!item.Allowed(items)) { Caution.Text = "请填写不重复的名称和有效的单行命令（最多 4096 字节）。"; return; }
            var list = items.ToList();
            if (selected == null) list.Insert(0, item); else list[list.IndexOf(selected)] = item;
            Save(list);
            return;
        }
        if (mode != Mode.Confirm || !connected || sending || !app.Options.Allows("console.send") || !app.CanConnect(Vm)) return;
        if (selected != null && !items.Contains(selected)) return;
        string line = selected?.Line ?? Draft.Text;
        if (Line.Text != line || !Shortcut.Valid(line)) return;
        if (selected == null) Draft.Clear();
        mode = Mode.Main;
        sending = true;
        Render();
        var session = connection!;
        try
        {
            if (app.IsDemo) { transcript.Append(Encoding.UTF8.GetBytes(line + "\n[模拟发送，未执行]\n$ ")); Paint(); }
            else await channel!.Write(line, session.Token);
            if (session != connection) return;
            Info.Text = app.IsDemo ? "模拟发送，未执行。" : "已发送，请查看终端输出。";
            sending = false;
            Render();
        }
        catch { if (session == connection) Stop("发送结果未知，请到官网核对，不会自动重发。"); }
    }
    public void Back()
    {
        if (mode == Mode.Main) { app.Home(); return; }
        mode = mode is Mode.Edit or Mode.Delete ? Mode.Manager : Mode.Main;
        Render();
    }
    void Clear(object s, RoutedEventArgs e) { transcript.Clear(); Paint(); }
    void ManageClick(object s, RoutedEventArgs e) { mode = Mode.Manager; Render(); }
    void New(object s, RoutedEventArgs e) => Edit(null, Mode.Edit);
    void BackClick(object s, RoutedEventArgs e) => Back();
    void Leave(object s, RoutedEventArgs e) => app.Home();
}
