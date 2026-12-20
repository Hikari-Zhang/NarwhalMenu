import SwiftUI
import NarwhalCore

struct ReadAccount: Codable, Identifiable {
    let id: UUID
    let provider, alias: String
    var paused = false
    var metrics = true
    var traffic = true
    var store: Keychain {
        Keychain(account: "plugins/" + provider + "/" + id.uuidString, label: alias)
    }
}

// Read-only connections never share the primary credential, journal, command store or action targets.
@MainActor final class ReadConnection: Identifiable {
    let id: UUID
    var account: ReadAccount
    let plugin: any ProviderPlugin
    var session = MonitoringSession()
    // Keep the credential on the live connection, never on the Codable account.
    fileprivate var cachedKey: String?
    fileprivate func forgetCredential() {
        cachedKey = nil
        session = MonitoringSession()
    }
    var snapshot: Snapshot?
    var error: String?
    var busy = false
    var retry = Date.distantPast
    var blocked = false
    var work: Task<Void, Never>?
    var current: Bool { error == nil && snapshot.map { Date().timeIntervalSince($0.fetched) < 600 } == true }
    var label: String { plugin.manifest.displayName + " · " + account.alias }
    init(_ account: ReadAccount, _ provider: any ProviderPlugin) {
        id = account.id
        self.account = account
        plugin = provider
    }
    func stop(clear: Bool, forgetKey: Bool = true) {
        work?.cancel()
        work = nil
        busy = false
        if clear {
            if forgetKey { forgetCredential() }
            snapshot = nil
            error = nil
            blocked = false
        }
    }
    func limited(_ data: Snapshot) -> Snapshot {
        let spec = plugin.manifest
        var grants = PluginOptions(spec, legacy: false)
        grants.set("metrics.read", account.metrics, in: spec)
        grants.set("traffic.read", account.traffic, in: spec)
        grants.set("balance.read", false, in: spec)
        return data.limited(to: grants)
    }
}

@MainActor final class ReadAccounts {
    let registry: PluginRegistry
    let primary: String
    let defaults: UserDefaults
    private let storage = "plugins.readAccounts.v1"
    private(set) var items: [ReadConnection] = []
    var makeStore: (ReadAccount) -> SecretStore = { $0.store }
    private var storageValid = true
    private var validating: Task<Void, Never>?
    private var visible = false
    private var interval = 30
    var message = ""
    var changed: (() -> Void)?
    var isPrimaryKey: ((String) -> Bool)?
    var testing: Bool { validating != nil }
    var enabled = true {
        didSet {
            if oldValue && !enabled {
                cancelValidation()
                items.filter { $0.account.provider == primary }.forEach { $0.stop(clear: true) }
            }
        }
    }
    var disabledProviders = Set<String>() {
        didSet {
            guard disabledProviders != oldValue else { return }
            cancelValidation()
            items.filter { disabledProviders.contains($0.account.provider) }.forEach { $0.stop(clear: true) }
        }
    }
    func available(_ id: String) -> Bool { id == primary ? enabled : !disabledProviders.contains(id) }
    var active: [ReadConnection] { items.filter { !$0.account.paused && available($0.account.provider) } }
    init(registry: PluginRegistry, primary: String, defaults: UserDefaults) {
        self.registry = registry
        self.primary = primary
        self.defaults = defaults
        if let data = defaults.data(forKey: storage) {
            guard let saved = try? JSONDecoder().decode([ReadAccount].self, from: data),
                  Set(saved.map(\.id)).count == saved.count else { storageValid = false; message = "账号列表损坏，已暂停加载。"; return }
            for account in saved {
                guard let plugin = registry[account.provider] else {
                    storageValid = false
                    message = "部分服务商不可用，已保留原账号列表。"
                    items = []
                    return
                }
                items.append(ReadConnection(account, plugin))
            }
        }
    }
    private func save() {
        if let data = try? JSONEncoder().encode(items.map(\.account)) { defaults.set(data, forKey: storage) }
        changed?()
    }
    func containsKey(_ key: String, provider: String) -> Bool {
        items.contains { row in
            guard row.account.provider == provider else { return false }
            return (row.cachedKey ?? (try? makeStore(row.account).read())) == key
        }
    }
    func cancelValidation() {
        validating?.cancel()
        validating = nil
    }
    func add(provider: String, alias: String, secret: String, username: String = "") {
        guard storageValid, validating == nil, let plugin = registry[provider], available(provider) else { return }
        let name = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        defer { changed?() }
        guard !name.isEmpty, name.count <= 40, !items.contains(where: { $0.account.alias == name }) else {
            message = "请填写不重复的账号别名，最多 40 个字符。"; return
        }
        let key: String
        do {
            key = try provider == QQGPlugin.pluginID
                ? QQGPlugin.credential(username: username, token: secret) : plugin.normalizeKey(secret)
        } catch { message = (error as? CloudFailure)?.message ?? "请核对凭据。"; return }
        guard name != secret.trimmingCharacters(in: .whitespacesAndNewlines), name != key else {
            message = "请勿将密钥作为别名。"; return
        }
        guard !(provider == primary && isPrimaryKey?(key) == true), !containsKey(key, provider: provider) else {
            message = "已连接此密钥。"; return
        }
        message = "正在验证…"
        let account = ReadAccount(id: UUID(), provider: provider, alias: name)
        validating = Task { [weak self] in
            do {
                let row = ReadConnection(account, plugin)
                let data = try await plugin.monitor(key: key, metrics: true, traffic: true, session: row.session)
                guard let self, !Task.isCancelled else { return }
                try self.makeStore(account).write(key)
                row.cachedKey = key
                row.snapshot = row.limited(data)
                self.items.append(row)
                self.save()
                self.start(row)
                self.message = "已连接 " + name
            } catch {
                guard !Task.isCancelled else { return }
                self?.message = (error as? CloudFailure)?.message ?? "账号验证或钥匙串写入失败。"
            }
            self?.validating = nil
            self?.changed?()
        }
    }
    func remove(_ row: ReadConnection) {
        do { try makeStore(row.account).delete() }
        catch { message = "无法删除钥匙串中的凭据。"; changed?(); return }
        row.stop(clear: true)
        items.removeAll { $0.id == row.id }
        message = ""
        save()
    }
    func edit(_ row: ReadConnection, _ change: (inout ReadAccount) -> Void) {
        change(&row.account)
        row.stop(clear: true, forgetKey: row.account.paused || !available(row.account.provider))
        save()
        start(row)
    }
    func update(visible: Bool, interval: Int) {
        self.visible = visible
        self.interval = interval
        for row in items { start(row) }
    }
    func refresh() { for row in active where !row.busy { start(row, force: true) } }
    private func start(_ row: ReadConnection, force: Bool = false) {
        row.stop(clear: false)
        guard active.contains(where: { $0.id == row.id }) else { return }
        if !visible || (row.blocked && !force) {
            guard let fetched = row.snapshot?.fetched, row.current else { return }
            row.work = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(max(0, fetched.addingTimeInterval(600).timeIntervalSinceNow))) }
                catch { return }
                self?.changed?()
            }
            return
        }
        let due = force ? Date.distantPast : row.snapshot?.fetched.addingTimeInterval(Double(interval)) ?? .distantPast
        let delay = max(due, row.retry).timeIntervalSinceNow
        row.work = Task { [weak self, weak row] in
            if delay > 0 { do { try await Task.sleep(for: .seconds(delay)) } catch { return } }
            guard let row, !Task.isCancelled else { return }
            row.busy = true
            self?.changed?()
            do {
                if row.cachedKey == nil {
                    do { row.cachedKey = try self?.makeStore(row.account).read() }
                    catch { throw Keychain.Issue.unavailable }
                }
                guard let key = row.cachedKey else { throw Keychain.Issue.unavailable }
                try Task.checkCancellation()
                let data = try await row.plugin.monitor(key: key, metrics: row.account.metrics,
                                                        traffic: row.account.traffic, session: row.session)
                guard !Task.isCancelled else { return }
                row.snapshot = row.limited(data)
                row.error = nil
                row.blocked = false
            } catch is Keychain.Issue {
                guard !Task.isCancelled else { return }
                // A cancelled Keychain prompt must not turn into a periodic password prompt.
                row.blocked = true
                row.error = "无法读取钥匙串。解锁或授权后，点刷新重试。"
            } catch {
                guard !Task.isCancelled else { return }
                let issue = error as? CloudFailure ?? .network
                if issue.requiresCredentials { row.forgetCredential() }
                row.error = issue.message
                row.blocked = issue.requiresCredentials || issue == .forbidden
                if case .rateLimited(let seconds) = issue { row.retry = Date().addingTimeInterval(Double(seconds)) }
                else { row.retry = Date().addingTimeInterval(Double(self?.interval ?? 30)) }
            }
            row.work = nil
            self?.start(row)
            self?.changed?()
        }
    }
}

struct AccountHeading: View {
    @ObservedObject var model: Monitor
    var account: ReadConnection? = nil
    let matches: Int

    private var provider: PluginManifest { account?.plugin.manifest ?? model.manifest }
    private var label: String { account?.label ?? provider.displayName + " · 主账号" }
    private var collapsed: Bool { model.options.isCollapsed(account?.id) }
    private var snapshot: Snapshot? {
        if let account { return account.snapshot }
        return model.snapshot
    }
    private var count: String {
        guard let total = snapshot?.instances.count else { return "—" }
        return total == matches ? "\(total)" : "\(matches)/\(total)"
    }
    private var stamp: String {
        if account?.busy ?? model.busy { return "同步中…" }
        if let account {
            if account.error != nil { return "同步失败" }
            if !account.current && account.snapshot != nil { return "已过期" }
        } else if model.failure != nil { return "同步失败" }
        else if model.stale { return "已过期" }
        return snapshot?.fetched.formatted(date: .omitted, time: .standard) ?? "待同步"
    }

    var body: some View {
        HStack(spacing: 8) {
            Button {
                withAnimation(.easeInOut(duration: 0.16)) { model.toggleGroup(account?.id) }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                        .rotationEffect(.degrees(collapsed ? 0 : 90)).frame(width: 11)
                    Text(label).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(.primary)
                    Text(count).monospacedDigit().fixedSize()
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(.primary.opacity(0.08), in: Capsule())
                    Spacer(minLength: 0)
                    Text(stamp).monospacedDigit().fixedSize()
                }.frame(minHeight: 26).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(label + "，" + count + " 台")
            .accessibilityValue(collapsed ? "已折叠" : "已展开")
            .help((collapsed ? "展开 " : "折叠 ") + label)
            if let site = provider.website {
                Link(destination: site) {
                    HStack(spacing: 3) {
                        Text("控制台")
                        Image(systemName: "arrow.up.right").font(.system(size: 10, weight: .medium))
                    }.padding(.vertical, 3).contentShape(Rectangle())
                }
                .foregroundStyle(ocean).fixedSize()
                .help("打开" + provider.displayName + "控制台")
                .accessibilityLabel(provider.displayName + "控制台")
            }
        }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 5)
    }
}

struct AccountRows: View {
    @ObservedObject var model: Monitor
    let account: ReadConnection
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            let rows = model.filteredRows(account.snapshot?.instances ?? [], secondary: true)
            AccountHeading(model: model, account: account, matches: rows.count)
            if let error = account.error { Text(error + (account.snapshot == nil ? "" : " · 显示缓存")).foregroundStyle(.orange) }
            if !model.options.isCollapsed(account.id) {
                if rows.isEmpty && account.current { Text("没有符合条件的实例") }
                ForEach(rows) { vm in
                    ServerCard(model: model, vm: vm, source: account)
                }
            }
        }.font(.caption).foregroundStyle(.secondary)
    }
}
