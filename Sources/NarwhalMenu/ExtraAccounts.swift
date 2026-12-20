import SwiftUI
import NarwhalCore

struct ExtraAccounts: View {
    @ObservedObject var model: Monitor
    @State private var alias = ""
    @State private var secret = ""
    @Binding var provider: String
    @State private var username = ""
    private var qqg: Bool { provider == QQGPlugin.pluginID }
    @State private var removing: ReadConnection?
    private var store: ReadAccounts { model.accounts }

    var body: some View {
        Form {
            Section("添加只读监控账号") {
                Picker("服务商", selection: $provider) {
                    ForEach(store.registry.manifests, id: \.id) { spec in
                        Text(spec.displayName).tag(spec.id)
                    }
                }.onChange(of: provider) { _, _ in secret = ""; username = ""; store.message = "" }
                TextField("账号别名", text: $alias)
                if qqg {
                    TextField("注册邮箱或手机号", text: $username)
                    Link("在 QQG 安全中心创建 API Token ↗", destination: URL(string: "https://www.qqg.net/security.htm")!)
                    Text("请使用 API Token，勿填登录密码。").font(.caption).foregroundStyle(.secondary)
                }
                SecureField(qqg ? "API Token" : "API Key", text: $secret)
                if !store.available(provider) { Text("请先在「插件与功能」中启用此服务商。").foregroundStyle(.orange) }
                Button("验证并添加") {
                    store.add(provider: provider, alias: alias, secret: secret, username: username)
                    username = ""
                    secret = ""
                }.disabled(secret.isEmpty || alias.isEmpty || store.testing || model.mode == .demo ||
                           (qqg && username.isEmpty) || !store.available(provider))
                if !store.message.isEmpty { Text(store.message).font(.caption) }
                Text(model.mode == .demo ? "请先退出演示。" : "凭据仅保存到本机钥匙串。只读账号不会发起续费、重启或终端请求。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(store.items) { row in
                Section(row.label) {
                    Toggle("启用监控", isOn: Binding(get: { !row.account.paused }, set: { on in
                        store.edit(row) { $0.paused = !on }
                    }))
                    Toggle("CPU 与内存", isOn: flag(row, \.metrics))
                    Toggle("月流量", isOn: flag(row, \.traffic))
                    if let error = row.error { Text(error).foregroundStyle(.orange) }
                    Button("断开并删除凭据", role: .destructive) { removing = row }
                }
            }
        }.formStyle(.grouped)
            .onAppear { if provider.isEmpty { provider = store.primary } }
            .alert("移除此账号的本机密钥和缓存？", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
                Button("取消", role: .cancel) {}
                Button("断开", role: .destructive) { if let row = removing { store.remove(row) } }
            }
    }

    private func flag(_ row: ReadConnection, _ path: WritableKeyPath<ReadAccount, Bool>) -> Binding<Bool> {
        Binding(get: { row.account[keyPath: path] }, set: { value in store.edit(row) { $0[keyPath: path] = value } })
    }
}
