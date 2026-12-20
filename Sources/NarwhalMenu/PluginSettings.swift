import SwiftUI
import NarwhalCore

struct PanelTabs: View {
    @ObservedObject var model: Monitor
    var body: some View {
        let extra = model.selectedTab == .home ? model.tabs.dropFirst().first : model.selectedTab
        if let extra {
            Picker("页签", selection: Binding(get: { model.selectedTab.id }, set: { id in
                if let t = model.tabs.first(where: { $0.id == id }) { model.select(t) }
            })) {
                Text(PanelTab.home.title).tag(PanelTab.home.id)
                Text(extra.title).tag(extra.id)
            }.pickerStyle(.segmented).labelsHidden().frame(width: 156).help(extra.title)
        } else {
            Text(PanelTab.home.title).font(.headline)
        }
        Menu {
            ForEach(model.tabs) { tab in
                Button {
                    model.select(tab)
                } label: {
                    let text = model.label(tab)
                    if model.selectedTab.id == tab.id { Label(text, systemImage: "checkmark") }
                    else { Text(text) }
                }
            }
            Divider()
            Button("插件与页签管理…") { model.showPlugins?() }
        } label: { Image(systemName: "ellipsis.circle") }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("所有页签与插件设置")
    }
}

struct PluginSettings: View {
    @ObservedObject var model: Monitor
    @State private var section = 0
    @State private var provider = NarwhalPlugin.pluginID
    @State private var name = ""
    @State private var filter = "due"
    @State private var error = false
    private var spec: PluginManifest { model.manifest }
    private var options: PluginOptions { model.options }

    var body: some View {
        VStack(spacing: 0) {
            Picker("设置", selection: $section) {
                Text("插件与功能").tag(0)
                Text("页签与卡片").tag(1)
                Text("账号与刷新").tag(2)
                Text("更多账号").tag(3)
            }.pickerStyle(.segmented).labelsHidden().padding()
            if model.operation != nil {
                Text("操作正在提交，完成后可修改设置。").foregroundStyle(.orange)
            }
            if section == 3 {
                ExtraAccounts(model: model, provider: $provider)
            } else if section == 2 {
                if options.enabled {
                    ConnectionView(model: model).id(model.draftsID)
                } else if model.hasOthers {
                    RefreshPreference(model: model).padding()
                    Spacer()
                } else {
                    Spacer()
                    Text("请先启用服务商插件。")
                    Spacer()
                }
            } else {
                Form {
                    if section == 0 { permissions } else { layout }
                }.formStyle(.grouped)
            }
        }.disabled(model.operation != nil).frame(width: 500, height: 560).tint(ocean)
            .onChange(of: model.addingQQG, initial: true) { _, open in
                if open {
                    provider = QQGPlugin.pluginID
                    section = 3
                    model.addingQQG = false
                }
            }
    }

    @ViewBuilder private var permissions: some View {
        Section("已安装插件") {
            Toggle(isOn: Binding(get: { options.enabled }, set: { value in
                model.configure { $0.enabled = value }
            })) {
                Text(spec.displayName).font(.headline)
                Text("内置 · v" + spec.version + " · " + (options.enabled ? model.connectionStatus : "已停用"))
            }
            ForEach(model.accounts.registry.manifests.filter { $0.id != spec.id }, id: \.id) { other in
                let active = model.accounts.available(other.id)
                Toggle(isOn: Binding(get: { active }, set: { enabled in
                    model.configure { value in
                        var disabled = value.disabledProviders ?? []
                        if enabled { disabled.remove(other.id) } else { disabled.insert(other.id) }
                        value.disabledProviders = disabled
                    }
                })) {
                    Text(other.displayName).font(.headline)
                    Text("内置 · v" + other.version + " · " + (active ? "只读监控" : "已停用"))
                }
                Button("管理 " + other.displayName + " 账号…") { provider = other.id; section = 3 }
                    .disabled(!active)
            }
            if let notice = model.connectionError, !options.enabled { Text(notice).foregroundStyle(.orange) }
            Text("停用将关闭连接并停止刷新。保留本机凭据、快捷命令和待核对记录。")
                .font(.caption).foregroundStyle(.secondary)
        }
        Section("独角鲸云 · 主账号功能与公开套餐") {
            ForEach(spec.capabilities.filter { $0.id != "instances.read" }) { cap in
                let missing = (cap.requires ?? []).filter { !options.grants.contains($0) }
                Toggle(isOn: Binding(get: { options.grants.contains(cap.id) }, set: { value in
                    model.configure { $0.set(cap.id, value, in: spec) }
                })) {
                    Text(cap.title)
                    if let dep = spec.capabilities.first(where: { missing.contains($0.id) }) {
                        Text("需先开启" + dep.title)
                    }
                }.disabled(!options.enabled || !missing.isEmpty ||
                    (cap.scope == "connection" && model.mode == .disconnected))
            }
            Button("仅监控 · 撤销续费、重启和终端权限") { model.configure { $0.monitorOnly() } }
                .disabled(!options.enabled || options.grants.isDisjoint(with: PluginOptions.writes))
            Text("关闭余额也会撤销续费。关闭终端也会撤销命令发送。恢复时需要逐项开启。")
                .foregroundStyle(.secondary).font(.caption)
        }
    }

    @ViewBuilder private var layout: some View {
        Section("面板页签") {
            LabeledContent(PanelTab.home.title, value: "固定首页")
            ForEach(options.tabs) { tab in
                HStack {
                    VStack(alignment: .leading) {
                        Text(tab.title)
                        Text(tab.custom ? "自定义筛选" : (model.accounts.registry[tab.owner ?? ""]?.manifest.displayName ?? "") + (tab.hidden || model.tabs.contains(tab) ? "" : " · 暂不可用"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button { move(tab.id, -1) } label: { Image(systemName: "arrow.up") }
                        .disabled(options.tabs.first?.id == tab.id).help("上移")
                    Button { move(tab.id, 1) } label: { Image(systemName: "arrow.down") }
                        .disabled(options.tabs.last?.id == tab.id).help("下移")
                    Toggle("显示", isOn: Binding(get: { !tab.hidden }, set: { on in
                        model.configure { value in
                            if let i = value.tabs.firstIndex(where: { $0.id == tab.id }) { value.tabs[i].hidden = !on }
                        }
                    })).toggleStyle(.switch).labelsHidden()
                    Button { model.configure { $0.tabs.removeAll { $0.id == tab.id } } }
                        label: { Image(systemName: "minus.circle") }.help("移除页签")
                }.buttonStyle(.borderless)
            }
            ForEach(model.accounts.registry.manifests, id: \.id) { plugin in
                ForEach(plugin.ui.tabs, id: \.id) { entry in
                    if !options.tabs.contains(where: { $0.id == plugin.id + "/" + entry.id }) {
                        Button("添加「" + entry.title + "」 · " + plugin.displayName) {
                            model.configure { $0.add(entry, in: plugin) }
                        }
                    }
                }
            }
            HStack {
                TextField("页签名称", text: $name).textFieldStyle(.roundedBorder)
                Picker("筛选", selection: $filter) {
                    Text("7 天内到期").tag("due")
                    Text("运行中").tag("running")
                    Text("已停止").tag("stopped")
                }.labelsHidden().frame(width: 120)
                Button("添加页签") {
                    model.configure { error = !$0.addFilter(name, view: filter, in: spec) }
                    if !error { name = "" }
                }
            }
            if error { Text("请输入 1–16 个字符的名称，请勿重名。").foregroundStyle(.orange) }
        }
        Section("卡片字段 · 隐藏字段不会撤销读取授权") {
            ForEach(["CPU 与内存", "月流量", "到期日", "价格"], id: \.self) { field in
                Toggle(field, isOn: Binding(get: { !options.hiddenFields.contains(field) }, set: { on in
                    model.configure {
                        if on { $0.hiddenFields.remove(field) } else { $0.hiddenFields.insert(field) }
                    }
                }))
            }
        }
    }

    private func move(_ id: String, _ step: Int) {
        model.configure {
            guard let i = $0.tabs.firstIndex(where: { $0.id == id }), $0.tabs.indices.contains(i + step) else { return }
            $0.tabs.swapAt(i, i + step)
        }
    }
}
