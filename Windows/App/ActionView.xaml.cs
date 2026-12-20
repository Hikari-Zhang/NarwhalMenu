namespace Narwhal;

internal partial class ActionView : UserControl
{
    readonly PanelWindow app;
    readonly Instance vm;
    readonly Operation kind;
    readonly CancellationTokenSource check = new();
    readonly Pending? pending;
    Review? review;
    bool unlock, busy;
    string Label => kind == Operation.Renew ? "续费" : "重启";
    public ActionView(PanelWindow host, Instance target, Operation operation)
    {
        app = host;
        vm = target;
        kind = operation;
        pending = app.IsDemo ? null : app.Actions.Find(vm);
        InitializeComponent();
        DataContext = vm;
        Title.Text = (pending == null ? "确认" : "核对") + Label;
        State.Text = $"{vm.Region}  ·  {vm.Power}";
    }
    public void Cancel() { check.Cancel(); }
    public async void Load()
    {
        Warning.Text = "正在核对最新信息…";
        if (pending != null)
        {
            Summary.Text = $"提交时间　{DateText(pending.Created)}\n当前到期　{DateText(vm.Expiry)}";
            Warning.Text = pending.Note;
            Unlock.Visibility = Confirm.Visibility = Visibility.Visible;
            Confirm.Content = "刷新核对";
            return;
        }
        try
        {
            review = app.IsDemo ? new(vm, kind, app.Data!.Balance) : await app.Actions.Inspect(vm, kind, app.Key!, check.Token);
            if (check.IsCancellationRequested) return;
            var renew = kind == Operation.Renew;
            if (renew)
                Summary.Text = $"预估扣款（美元，按月价）　{Money(vm.PriceMonthly)}\n可用余额　{Money(review.Balance)}\n当前到期　{DateText(vm.Expiry)}\n" +
                    (vm.HostExpiry != null ? $"最晚可续至　{DateText(vm.HostExpiry)}\n" : "") + $"自动续费　{ToggleText(vm.AutoRenew)}";
            if (review.Problem() is string reason) { Warning.Text = reason; return; }
            Warning.Text = (renew ? "按平台默认周期续费一次，从余额扣款。实际金额和时长以平台结算为准，自动续费设置不变。" :
                "重启整台 VPS 会中断网络和正在运行的服务，请先保存工作。") + (app.IsDemo ? "\n演示不会发送真实请求。" : "");
            Confirm.Content = app.IsDemo ? "模拟" + Label : renew ? "确认续费并扣款" : "确认重启";
            Confirm.IsEnabled = false;
            Confirm.Visibility = Visibility.Visible;
            await Task.Delay(500, check.Token);
            Confirm.IsEnabled = true;
        }
        catch (Exception e) { Fail(e); }
    }
    void Fail(Exception e)
    {
        if (check.IsCancellationRequested) return;
        if (e is CloudError error && (error.Blocked || error.RetrySeconds > 0)) app.Clock.Fail(error, Now);
        app.Clock.Force = true;
        Warning.Text = e is CloudError ? e.Message : "无法确认请求状态，请先到官网核对。";
        CancelButton.Content = "返回";
        Confirm.Visibility = Visibility.Collapsed;
        if (!app.IsVisible) app.Home();
    }
    async void Proceed(object sender, RoutedEventArgs e)
    {
        if (busy || check.IsCancellationRequested) return;
        busy = true;
        Confirm.IsEnabled = false;
        try
        {
            if (pending != null)
            {
                if (unlock) app.Actions.Acknowledge(pending);
            }
            else if (review != null)
            {
                if (!app.Options.Allows(kind) || !app.Healthy) { Fail(new CloudError("数据已过期，请返回刷新后重新确认。")); return; }
                Warning.Text = "正在再次核对…";
                var note = app.IsDemo ? $"演示完成，未实际{Label}或扣款。" :
                    await app.Actions.Confirm(review, app.Key!, check.Token, () =>
                    {
                        CancelButton.IsEnabled = false;
                        Warning.Text = "等待平台响应，请勿重复操作…";
                    });
                app.Notice = $"{vm.Name} · {note}";
            }
            if (!app.IsDemo) app.Clock.Force = true;
            app.Home();
        }
        catch (Exception ex) { CancelButton.IsEnabled = true; Fail(ex); }
    }
    void Acknowledge(object s, RoutedEventArgs e)
    {
        unlock = true;
        Unlock.Visibility = Visibility.Collapsed;
        Confirm.Content = "确认解除限制";
        Warning.Text = "请确认已在官网核实结果。此操作只清除本机记录，解除后可再次提交。";
    }
    void Leave(object s, RoutedEventArgs e) => app.Home();
    void Website(object s, RoutedEventArgs e) => app.OpenPrimarySite();
}
