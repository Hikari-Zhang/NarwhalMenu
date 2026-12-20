import SwiftUI
import NarwhalCore

struct Panel: View {
    @ObservedObject var model: Monitor
    let size: NSSize
    @FocusState private var find: Bool

    static func prepare(_ popover: NSPopover, model: Monitor, visibleHeight: CGFloat) {
        let size = NSSize(width: 398, height: max(350, min(550, visibleHeight - 32)))
        if popover.contentViewController == nil || popover.contentSize != size {
            popover.contentViewController = NSHostingController(rootView: Panel(model: model, size: size))
        }
        // AppKit positions the popover before SwiftUI lays out its fixed-size view.
        // Without an explicit size it can anchor a 320 x 320 placeholder instead.
        popover.contentSize = size
    }

    var body: some View {
        Group {
            if let flow = model.operation {
                ActionPage(model: model, flow: flow)
            } else if let session = model.console {
                CommandPage(model: model, session: session)
            } else {
                home
            }
        }
        .frame(width: size.width, height: size.height)
        .background(LinearGradient(colors: [ocean.opacity(0.075), .clear], startPoint: .top, endPoint: .center))
        .background(Color(nsColor: .windowBackgroundColor))
        .tint(ocean)
    }

    private var home: some View {
        VStack(spacing: 0) {
            HStack(spacing: 5) {
                Image(nsImage: Mark.image(33)).help("WhaleDock（鲸港）")
                if model.settings {
                    Text("连接与设置").font(.system(size: 16, weight: .bold))
                } else {
                    PanelTabs(model: model)
                }
                if model.mode == .demo {
                    Text("演示").font(.caption.bold()).padding(.horizontal, 7).padding(.vertical, 3)
                        .background(.orange.opacity(0.14), in: Capsule()).foregroundStyle(.orange)
                }
                Spacer()
                if model.settings {
                    Button("返回") { model.closeSettings() }.disabled(model.busy)
                } else {
                    if !model.shopping && (model.mode != .disconnected || model.hasOthers) {
                        IconButton(symbol: "magnifyingglass", title: "搜索实例") {
                            model.showSearch.toggle()
                            if !model.showSearch { model.search = "" }
                            find = model.showSearch
                        }
                        if model.busy { ProgressView().controlSize(.small).frame(width: 27) }
                        else {
                            IconButton(symbol: "arrow.clockwise", title: "立即刷新") { model.reloadAll() }
                                .disabled(!model.canRefresh && !model.hasOthers).keyboardShortcut("r")
                        }
                    }
                    IconButton(symbol: "gearshape", title: "插件与设置") { model.showPlugins?() }
                }
            }.padding(.horizontal, 14).padding(.vertical, 10)
            if !model.options.enabled && !model.hasOthers {
                Spacer()
                Image(systemName: "puzzlepiece.extension").font(.largeTitle).foregroundStyle(.secondary)
                Text("未启用服务商插件").font(.headline).padding(.vertical, 8)
                Button("管理插件…") { model.showPlugins?() }.buttonStyle(.borderedProminent)
                Spacer()
            } else if model.shopping && !model.settings {
                MarketPage(market: model.market, demo: model.mode == .demo)
            } else if model.hasOthers && !model.settings {
                dashboard
            } else if model.mode == .disconnected || model.settings {
                ConnectionView(model: model).id(model.draftsID)
            } else if model.needsKey && model.snapshot == nil {
                ConnectionView(model: model, recovery: true).id(model.draftsID)
            } else {
                dashboard
            }
            Divider()
            HStack(spacing: 7) {
                if model.shopping && !model.settings && model.mode != .demo {
                    MarketTimestamp(market: model.market)
                } else if model.hasOthers && !model.settings {
                    let failed = model.connections.filter { !$0.current }.count + (model.mode == .live && !model.primaryFresh ? 1 : 0)
                    Text(failed == 0 ? "所有账号已同步" : "\(failed) 个账号未同步")
                        .foregroundStyle(failed == 0 ? mintInk : Color.orange)
                } else if model.needsKey || model.failure == .forbidden {
                    Label(model.connectionStatus, systemImage: "lock.trianglebadge.exclamationmark")
                        .foregroundStyle(.orange)
                    if let snapshot = model.snapshot {
                        Text("上次 " + snapshot.fetched.formatted(date: .omitted, time: .standard))
                            .help(snapshot.fetched.formatted())
                    }
                } else if model.mode == .live, let snapshot = model.snapshot {
                    Circle().fill(model.stale || model.failure != nil ? .orange : mintInk).frame(width: 6, height: 6)
                    Text(model.stale ? "数据已过期" : "更新于")
                    Text(snapshot.fetched.formatted(date: .omitted, time: .standard)).monospacedDigit().help(snapshot.fetched.formatted(date: .abbreviated, time: .standard))
                } else if model.mode == .demo {
                    Button("退出演示") { model.disconnect() }.buttonStyle(.link)
                } else {
                    Image(systemName: "lock.shield")
                    Text(model.connectionStatus)
                }
                Spacer()
                IconButton(symbol: "power", title: "退出 WhaleDock") { NSApp.terminate(nil) }.keyboardShortcut("q")
            }.font(.system(size: 11.5)).foregroundStyle(.secondary).padding(.leading, 18).padding(.trailing, 12).padding(.vertical, 6)
        }
    }

    @ViewBuilder var dashboard: some View {
        if model.hasOthers {
            HStack {
                stat("运行中", "\(model.aggregateRunning) / \(model.aggregateCount)", tint: mintInk, filter: .online)
                stat("待处理", String(model.aggregateIssues), tint: .orange, filter: .issues)
                stat("已同步账号", "\(model.connections.filter(\.current).count + (model.primaryFresh ? 1 : 0)) / \(model.connections.count + (model.mode == .live ? 1 : 0))", tint: .primary, filter: nil)
            }.padding(.vertical, 6)
        } else if let snapshot = model.snapshot {
            HStack(spacing: 0) {
                stat("运行中", "\(model.running) / \(model.all.count)", tint: mintInk, filter: .online)
                Divider().frame(height: 32)
                stat("待处理", String(model.issues), tint: model.issues > 0 ? .orange : .primary, filter: .issues)
                if model.options.allows("balance.read") {
                    Divider().frame(height: 32)
                    stat("可用余额", usd(snapshot.balance), tint: .primary, filter: nil)
                        .help(snapshot.balance == nil ? "未能读取余额" : "可用余额（美元）")
                }
            }.padding(.vertical, 6)
        }
        if let notice = model.logError ?? model.actionNotice {
            HStack(spacing: 8) {
                Image(systemName: "info.circle").foregroundStyle(ocean)
                Text(notice).lineLimit(3).help(notice)
                Spacer(minLength: 0)
                if model.logError == nil {
                    IconButton(symbol: "xmark", title: "关闭提示") { model.actionNotice = nil }
                }
            }.font(.caption).padding(8).background(ocean.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                .padding(.horizontal, 15).padding(.top, 6)
        }
        if model.needsKeychainRetry && model.options.enabled && model.mode == .disconnected {
            Button("重试读取独角鲸云主账号的钥匙串凭据") { model.restore() }
                .buttonStyle(.link).font(.caption).disabled(model.busy)
        }
        if let failure = model.failure {
            HStack {
                Image(systemName: "exclamationmark.triangle")
                Text(failure.message).fixedSize(horizontal: false, vertical: true)
                Spacer()
                if failure.requiresCredentials || failure == .forbidden {
                    Button("设置") { model.settings = true }
                }
            }.font(.caption).padding(9).background(.orange.opacity(0.13), in: RoundedRectangle(cornerRadius: 8))
                .padding(.horizontal, 15).padding(.top, 6)
        }
        if model.snapshot != nil || model.hasOthers {
            HStack {
                if model.showSearch {
                    TextField("名称、地区、ID 或主机", text: $model.search).focused($find)
                        .textFieldStyle(.roundedBorder).controlSize(.small).onAppear { find = true }
                } else {
                    Text(model.selectedTab.title).lineLimit(1).font(.system(size: 12, weight: .semibold))
                    Spacer()
                }
                Menu {
                    Picker("筛选", selection: $model.filter) {
                        ForEach(Monitor.Filter.allCases) { f in Text(f.rawValue).tag(f) }
                    }.pickerStyle(.inline)
                } label: {
                    HStack(spacing: 4) {
                        Text(model.filter.rawValue)
                        Image(systemName: "chevron.down").font(.system(size: 9, weight: .bold))
                    }.font(.system(size: 12))
                }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("筛选实例")
            }.foregroundStyle(.secondary).padding(.horizontal, 19).frame(height: 38)
        }
        let primaryRows = model.filtered
        let collapsed = model.mode == .live && model.options.isCollapsed(nil)
        if model.mode == .live && !model.hasOthers {
            AccountHeading(model: model, matches: primaryRows.count)
                .padding(.horizontal, 14).padding(.bottom, 6)
        }
        if collapsed && !model.hasOthers && model.snapshot != nil {
            Spacer()
        } else if model.snapshot == nil && !model.hasOthers {
            Spacer()
            if model.busy { ProgressView("正在同步实例…").controlSize(.small) }
            else { Button("重新加载") { model.refresh() }.disabled(!model.canRefresh) }
            Spacer()
        } else if primaryRows.isEmpty && !model.hasOthers {
            Spacer()
            Image(systemName: "server.rack").font(.system(size: 30)).foregroundStyle(.tertiary)
            Text(model.all.isEmpty ? "暂无 VPS" : "没有符合条件的实例").foregroundStyle(.secondary).padding(.vertical, 10)
            if !model.all.isEmpty { Button("显示全部") { model.select(.home) } }
            Spacer()
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 10) {
                        if model.showsPrimary && model.mode == .live && model.hasOthers {
                            AccountHeading(model: model, matches: primaryRows.count)
                            if !collapsed && primaryRows.isEmpty && model.primaryFresh {
                                Text("没有符合条件的实例").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        if !collapsed {
                            ForEach(primaryRows) { vm in
                                ServerCard(model: model, vm: vm).id(vm.id)
                            }
                        }
                        ForEach(model.shownConnections) { account in
                            AccountRows(model: model, account: account)
                        }
                    }.padding(.horizontal, 14).padding(.top, 1).padding(.bottom, 12)
                }.onChange(of: model.expanded) { _, new in
                    if let new {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                            withAnimation { proxy.scrollTo(new, anchor: .top) }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder func stat(_ name: String, _ value: String, tint: Color, filter: Monitor.Filter?) -> some View {
        let stack = VStack(spacing: 4) {
            Text(value).font(.system(size: 20, weight: .semibold, design: .rounded)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.65).foregroundStyle(tint)
            Text(name).font(.system(size: 11)).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity).contentShape(Rectangle())
        if let filter {
            Button { model.filter = model.filter == filter ? .all : filter } label: { stack }.buttonStyle(.plain)
        } else { stack }
    }
}

struct ConnectionView: View {
    @ObservedObject var model: Monitor
    var recovery = false
    @State private var draft = ""
    @State private var confirm = false
    @AppStorage("monthlyScale") var scale = TrafficScale.binary
    private var first: Bool { model.mode == .disconnected }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 15) {
                if (!first || model.hasOthers) && !recovery {
                    RefreshPreference(model: model)
                    Picker("独角鲸云月流量换算", selection: $scale) {
                        ForEach(TrafficScale.allCases) { item in Text(item.rawValue).tag(item) }
                    }.disabled(model.mode == .demo)
                    Divider()
                }
                if recovery {
                    VStack(spacing: 9) {
                        Image(systemName: "key.fill").font(.system(size: 28)).foregroundStyle(ocean)
                        Text("重新验证 API Key").font(.system(size: 19, weight: .bold))
                        Text(model.failure?.message ?? "请重新验证密钥。")
                            .font(.system(size: 12)).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                    }.frame(maxWidth: .infinity).padding(.top, 8)
                } else if first {
                    VStack(spacing: 8) {
                        Image(nsImage: Mark.image(76))
                        Text("连接" + model.manifest.displayName).font(.system(size: 21, weight: .bold))
                        Text("在菜单栏查看所有 VPS 的状态和用量。").foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity).padding(.bottom, 3)
                }
                if model.mode != .demo {
                    Button {
                        draft = ""
                        model.openBrowser?()
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: "safari")
                            Text(recovery ? "打开官网查看账号设置" : "打开浏览器，使用 Google 等方式登录")
                            Image(systemName: "arrow.up.right").font(.caption)
                        }.frame(maxWidth: .infinity, minHeight: 27)
                    }.controlSize(.large)

                    Text(recovery ? "从官网「账号设置」复制完整密钥。验证成功前，钥匙串中原有的密钥会保留。" :
                            "首次连接需粘贴官网「账号设置」中的 API 密钥。已有密钥可直接使用，重新生成会使旧密钥失效。")
                        .font(.system(size: 12)).foregroundStyle(.secondary).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                    VStack(alignment: .leading, spacing: 9) {
                        SecureField(model.mode == .live && !model.needsKey ? "输入新 API Key 以更换账号" : "粘贴完整 API Key", text: $draft)
                            .textFieldStyle(.roundedBorder).controlSize(.large).disabled(model.busy).onSubmit { submit() }
                        if first && model.needsKeychainRetry {
                            Button("重试读取已保存的钥匙串凭据") { model.restore() }
                                .buttonStyle(.link).disabled(model.busy)
                        }
                        if let error = model.connectionError {
                            Text(error).foregroundStyle(.red).font(.caption).fixedSize(horizontal: false, vertical: true)
                        }
                        Button(action: submit) {
                            HStack {
                                if model.busy { ProgressView().controlSize(.small) }
                                Text(model.busy ? "正在验证…" : "验证并连接").fontWeight(.semibold)
                            }.frame(maxWidth: .infinity, minHeight: 28)
                        }.controlSize(.large).buttonStyle(.borderedProminent)
                            .disabled(model.busy || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        Label("验证通过后，密钥只保存在本机钥匙串。", systemImage: "lock")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if recovery {
                    Button("重试已保存的密钥") { draft = ""; model.refresh() }
                        .buttonStyle(.link).frame(maxWidth: .infinity).disabled(!model.canRefresh)
                } else if first {
                    if !model.hasOthers && model.accounts.available(QQGPlugin.pluginID) {
                        Button("连接 QQG.NET…") { model.showQQG?() }.buttonStyle(.link).frame(maxWidth: .infinity)
                    }
                    Button("先用示例数据体验") { model.demo() }.buttonStyle(.link)
                        .frame(maxWidth: .infinity).disabled(model.busy).padding(.top, 5)
                } else if model.mode == .live {
                    Divider()
                    Button("断开账号并移除本机密钥", role: .destructive) { confirm = true }
                        .disabled(model.busy)
                        .alert("断开" + model.manifest.displayName + "？", isPresented: $confirm) {
                            Button("取消", role: .cancel) {}
                            Button("断开", role: .destructive) { model.disconnect() }
                        } message: { Text("清除本机密钥和监控缓存，保留待核对操作记录。官网密钥仍然有效。") }
                }
            }.padding(.horizontal, 26).padding(.vertical, 12)
        }
    }

    private func submit() {
        guard !model.busy else { return }
        model.connect(draft)
        draft = ""
    }
}

struct RefreshPreference: View {
    @ObservedObject var model: Monitor
    @State private var editing = false
    @State private var input = ""
    @FocusState private var inputFocused: Bool
    private var valid: Bool { Monitor.allowedSeconds.contains(Int(input) ?? 0) }

    private func save() {
        guard valid, let seconds = Int(input) else { return }
        model.setInterval(seconds)
        editing = false
    }

    private func duration(_ seconds: Int) -> String {
        seconds % 60 == 0 ? "\(seconds / 60) 分钟" : "\(seconds) 秒"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("刷新间隔")
                Spacer()
                Menu {
                    ForEach(Monitor.intervals, id: \.self) { seconds in
                        Button {
                            editing = false
                            model.setInterval(seconds)
                        } label: {
                            if model.interval == seconds {
                                Label(duration(seconds), systemImage: "checkmark")
                            } else { Text(duration(seconds)) }
                        }
                    }
                    Divider()
                    Button("自定义…") {
                        input = String(model.interval)
                        editing = true
                    }
                } label: {
                    Text(duration(model.interval))
                }.frame(width: 132)
            }
            if editing {
                HStack {
                    TextField("5–600", text: $input)
                        .textFieldStyle(.roundedBorder).frame(width: 72)
                        .focused($inputFocused).onSubmit { save() }
                        .onAppear { inputFocused = true }
                    Text("秒")
                    Spacer()
                    Button("取消") { editing = false }
                    Button("保存") { save() }.disabled(!valid).buttonStyle(.borderedProminent)
                }
                Text("请输入 5 至 600 之间的整数。")
                    .foregroundStyle(valid ? Color.secondary : .orange).font(.caption)
            } else {
                Text("仅在弹窗打开时自动刷新。再次打开时，若已达到间隔就立即刷新。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
