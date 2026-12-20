import XCTest
import SwiftUI
@testable import NarwhalCore
@testable import WhaleDock

private final class PluginVault: SecretStore {
    var key: String?
    var reads = 0
    var locked = false
    func read() throws -> String? {
        reads += 1
        if locked { throw Keychain.Issue.unavailable }
        return key
    }
    func write(_ key: String) throws { self.key = key }
    func delete() throws { key = nil }
}

private func sample(_ request: URLRequest) -> (Data, URLResponse) {
    let json = """
    {"code":0,"data":{"page":1,"total":1,"vms":[{"id":"f0419da0-3696-4a19-abc3-2dc8fa9ce722",
      "status":"running","cpu_pct":35,"monthly_traffic_in":22,"monthly_traffic_out":99}]}}
    """
    return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
}

private struct OfflineProvider: ProviderPlugin {
    let implemented: Set<String> = ["instances.read"]
    let manifest: PluginManifest
    init() throws {
        manifest = try JSONDecoder().decode(PluginManifest.self, from: Data("""
        {"id":"test.offline","displayName":"离线服务商","version":"1","schemaVersion":1,"hostApi":1,
         "kind":"provider","runtime":"builtin","platforms":["macos","windows"],"origins":{},
         "capabilities":[{"id":"instances.read","title":"实例","scope":"connection"}],
         "ui":{"actions":[],"tabs":[{"id":"running","title":"离线平台","view":"running",
          "scope":"connection","requires":["instances.read"],"defaultVisible":false}]}}
        """.utf8))
    }
    func normalizeKey(_ input: String) throws -> String { input }
    func snapshot(key: String, includeBalance: Bool) async throws -> Snapshot {
        XCTAssertFalse(includeBalance)
        return .example(.now)
    }
}

@MainActor final class PluginTests: XCTestCase {
    func testSecondProviderIndependentOfNarwhal() async throws {
        let provider = try OfflineProvider()
        let model = Monitor(vault: PluginVault(), api: NarwhalPlugin { _ in
            XCTFail("Unexpected Narwhal request")
            throw CloudFailure.network
        }, additional: [provider], defaults: isolatedDefaults())
        let vault = PluginVault()
        model.accounts.makeStore = { _ in vault }
        model.accounts.add(provider: provider.manifest.id, alias: "测试", secret: "offline")
        for _ in 0..<200 where model.accounts.testing { try await Task.sleep(for: .milliseconds(5)) }
        model.configure { $0.add(provider.manifest.ui.tabs[0], in: provider.manifest) }
        model.select(try XCTUnwrap(model.tabs.last))
        model.configure { $0.enabled = false }
        model.panelOpened()
        XCTAssertEqual(model.selectedTab.id, "test.offline/running")
        XCTAssertFalse(model.showsPrimary)
        XCTAssertEqual(model.shownConnections.count, 1)
        XCTAssertEqual(model.aggregateRunning, 2)
        XCTAssertFalse(model.tabs.contains { $0.catalog })
        model.accounts.edit(try XCTUnwrap(model.connections.first)) { $0.paused = true }
        XCTAssertEqual(model.selectedTab, .home)
        model.panelClosed()
    }

    func testBuiltInRegistration() throws {
        let api = NarwhalPlugin()
        var registry = PluginRegistry()
        try registry.register(api)
        XCTAssertThrowsError(try registry.register(api))
        let spec = try XCTUnwrap(registry[NarwhalPlugin.pluginID]?.manifest)
        XCTAssertEqual(spec.displayName, "独角鲸云")
        XCTAssertEqual(spec.capabilities.count, 9)
        XCTAssertEqual(spec.ui.tabs.first?.title, "选购 VPS")
        XCTAssertThrowsError(try spec.validate(implemented: ["instances.read"]))
        var options = PluginOptions(spec, legacy: true)
        XCTAssertTrue(options.allows("instance.renew"))
        options.set("balance.read", false, in: spec)
        options.set("balance.read", true, in: spec)
        XCTAssertFalse(options.allows("instance.renew"))
        options.set("console.connect", false, in: spec)
        XCTAssertFalse(options.allows("console.send"))
        options.resetConnection(spec)
        XCTAssertTrue(options.grants.isDisjoint(with: PluginOptions.writes))
        XCTAssertFalse(options.allows("balance.read"))
    }

    func testTabsAndSettingsSurviveRestart() throws {
        let defaults = isolatedDefaults()
        let model = Monitor(vault: PluginVault(), defaults: defaults)
        model.demo()
        model.panelOpened()
        model.shopping = true
        XCTAssertFalse(model.market.results.isEmpty)
        model.configure { o in
            XCTAssertTrue(o.addFilter("临期", view: "due", in: model.manifest))
            XCTAssertFalse(o.addFilter("临期", view: "due", in: model.manifest))
            XCTAssertFalse(o.addFilter("我的 VPS", view: "running", in: model.manifest))
            XCTAssertFalse(o.addFilter("未注册", view: "script", in: model.manifest))
            o.tabs.reverse()
        }
        XCTAssertTrue(model.shopping)
        model.configure { $0.tabs[1].hidden = true }
        XCTAssertEqual(model.selectedTab, .home)
        XCTAssertTrue(model.options.allows("catalog.read"))
        model.select(model.tabs[1])
        XCTAssertEqual(model.filtered.count, 1)
        model.panelClosed()
        let restored = Monitor(vault: PluginVault(), defaults: defaults)
        XCTAssertEqual(restored.tabs.map(\.title), ["我的 VPS", "临期"])
        restored.configure { $0.tabs[1].hidden = false }
        XCTAssertEqual(restored.tabs.map(\.title), ["我的 VPS", "临期", "选购 VPS"])
        restored.configure { $0.set("catalog.read", false, in: restored.manifest) }
        restored.shopping = true
        XCTAssertFalse(restored.shopping)
    }

    func testDisableCancelsInFlightAndKeepsVault() async throws {
        let vault = PluginVault()
        vault.key = "existing"
        let defaults = isolatedDefaults()
        let model = Monitor(vault: vault, api: NarwhalPlugin { req in
            try? await Task.sleep(for: .milliseconds(100))
            return sample(req)
        }, defaults: defaults)
        model.restore()
        model.panelOpened()
        XCTAssertTrue(model.busy)
        model.configure { $0.enabled = false }
        model.refresh()
        model.connect("invalid")
        model.shopping = true
        try await Task.sleep(for: .milliseconds(130))
        XCTAssertNil(model.snapshot)
        XCTAssertFalse(model.busy)
        XCTAssertFalse(model.shopping)
        XCTAssertNil(model.nextRefresh)
        XCTAssertEqual(vault.key, "existing")
        let restarted = Monitor(vault: vault, defaults: defaults)
        restarted.restore()
        XCTAssertEqual(vault.reads, 1)
        restarted.configure { $0.enabled = true }
        XCTAssertEqual(restarted.mode, .live)
        XCTAssertEqual(vault.reads, 2)
        model.panelClosed()
    }

    func testReadOnlyAccountsAreIsolated() async throws {
        let primary = PluginVault(), extra = PluginVault()
        let defaults = isolatedDefaults()
        let api = NarwhalPlugin { req in
            XCTAssertEqual(req.url?.lastPathComponent, "vms")
            return sample(req)
        }
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let model = Monitor(vault: primary, api: api, defaults: defaults, journal: OperationLog(file: file))
        model.accounts.makeStore = { _ in extra }
        model.connect("primary")
        for _ in 0..<200 where model.busy { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(primary.key, "primary")
        XCTAssertFalse(model.allows(.restart))
        model.accounts.add(provider: api.manifest.id, alias: "工作", secret: "secondary")
        for _ in 0..<200 where model.accounts.testing { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(extra.key, "secondary")
        XCTAssertEqual(model.aggregateCount, 2)
        let row = try XCTUnwrap(model.connections.first)
        XCTAssertEqual(model.all.first?.id, row.snapshot?.instances.first?.id)
        XCTAssertNil(row.snapshot?.balance)
        model.configure { $0.set("metrics.read", false, in: model.manifest) }
        XCTAssertNil(model.all.first?.cpuPct)
        XCTAssertEqual(row.snapshot?.instances.first?.cpuPct, 35)
        model.accounts.edit(row) { $0.paused = true }
        XCTAssertFalse(model.hasOthers)
        model.accounts.remove(row)
        XCTAssertNil(extra.key)
        XCTAssertEqual(primary.key, "primary")
    }

    func testDisabledWritesCannotReachSessionOrReview() throws {
        let model = Monitor(vault: PluginVault(), defaults: isolatedDefaults())
        model.demo()
        model.panelOpened()
        model.configure { $0.set("console.send", false, in: model.manifest) }
        let vm = try XCTUnwrap(model.all.first)
        model.expanded = vm.id
        model.openConsole(vm)
        let session = try XCTUnwrap(model.console)
        session.connect()
        session.draft = "uptime"
        session.preview()
        XCTAssertNil(session.review)
        model.configure { $0.monitorOnly() }
        XCTAssertNil(model.console)
        model.begin(.restart, id: vm.id)
        XCTAssertNil(model.operation)
        model.panelClosed()
    }

    func testGroupsArePerAccountAndPreserveRefreshAndFilters() async throws {
        let defaults = isolatedDefaults()
        let provider = try OfflineProvider()
        let model = Monitor(vault: PluginVault(), additional: [provider], defaults: defaults)
        var vaults: [UUID: PluginVault] = [:]
        model.accounts.makeStore = { entry in
            if let vault = vaults[entry.id] { return vault }
            let vault = PluginVault()
            vaults[entry.id] = vault
            return vault
        }
        for alias in ["工作", "个人"] {
            model.accounts.add(provider: provider.manifest.id, alias: alias, secret: "fake-" + alias)
            for _ in 0..<200 where model.accounts.testing { try await Task.sleep(for: .milliseconds(5)) }
        }
        let first = try XCTUnwrap(model.connections.first)
        let second = try XCTUnwrap(model.connections.last)
        XCTAssertNotEqual(first.id, second.id)
        model.panelOpened()
        let scheduled = first.work
        model.toggleGroup(first.id)
        XCTAssertTrue(model.options.isCollapsed(first.id))
        XCTAssertFalse(model.options.isCollapsed(second.id))
        XCTAssertFalse(model.options.isCollapsed(nil))
        XCTAssertEqual(first.work, scheduled)
        XCTAssertEqual(model.aggregateRunning, 4)
        model.filter = .issues
        XCTAssertEqual(model.filteredRows(first.snapshot?.instances ?? [], secondary: true).count, 1)
        model.toggleGroup(nil)
        model.panelClosed()
        let restored = Monitor(vault: PluginVault(), additional: [provider], defaults: defaults)
        XCTAssertTrue(restored.options.isCollapsed(nil))
        XCTAssertTrue(restored.options.isCollapsed(first.id))
        XCTAssertFalse(restored.options.isCollapsed(second.id))
        restored.toggleGroup(first.id)
        XCTAssertFalse(restored.options.isCollapsed(first.id))
        XCTAssertTrue(restored.options.isCollapsed(nil))
        XCTAssertEqual(restored.connections.count, 2)
    }

    func testReadAccountReusesKeyUntilPausedOrDisabled() async throws {
        let provider = try OfflineProvider()
        let defaults = isolatedDefaults()
        let vault = PluginVault()
        func makeModel() -> Monitor {
            let model = Monitor(vault: PluginVault(), additional: [provider], defaults: defaults)
            model.accounts.makeStore = { _ in vault }
            return model
        }
        let initial = makeModel()
        initial.accounts.add(provider: provider.manifest.id, alias: "测试", secret: "test-secret")
        for _ in 0..<200 where initial.accounts.testing { try await Task.sleep(for: .milliseconds(5)) }
        initial.panelOpened()
        initial.accounts.refresh()
        try await Task.sleep(for: .milliseconds(20))
        initial.panelClosed()
        XCTAssertEqual(vault.reads, 0)

        let model = makeModel()
        let account = try XCTUnwrap(model.accounts.items.first)
        model.panelOpened()
        for _ in 0..<200 where account.snapshot == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(vault.reads, 1)
        let first = try XCTUnwrap(account.snapshot?.fetched)
        model.panelClosed()
        model.panelOpened()
        model.accounts.refresh()
        for _ in 0..<200 where account.snapshot?.fetched == first { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNotEqual(first, account.snapshot?.fetched)
        XCTAssertTrue(model.accounts.containsKey("test-secret", provider: provider.manifest.id))
        model.accounts.edit(account) { $0.metrics = false }
        for _ in 0..<200 where account.snapshot == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(vault.reads, 1)
        model.accounts.edit(account) { $0.paused = true }
        model.accounts.edit(account) { $0.paused = false }
        for _ in 0..<200 where account.snapshot == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(vault.reads, 2)
        model.configure { $0.disabledProviders = [provider.manifest.id] }
        model.configure { $0.disabledProviders = [] }
        for _ in 0..<200 where account.snapshot == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(vault.reads, 3)
        model.panelClosed()
    }

    func testKeychainDenialWaitsForManualRetry() async throws {
        let provider = try OfflineProvider()
        let primary = PluginVault(), other = PluginVault(), defaults = isolatedDefaults()
        primary.key = "primary"
        other.key = "secondary"
        primary.locked = true
        other.locked = true
        let account = ReadAccount(id: UUID(), provider: provider.manifest.id, alias: "测试")
        defaults.set(try JSONEncoder().encode([account]), forKey: "plugins.readAccounts.v1")
        let model = Monitor(vault: primary, api: NarwhalPlugin { sample($0) }, additional: [provider], defaults: defaults)
        model.accounts.makeStore = { _ in other }
        model.restore()
        XCTAssertTrue(model.needsKeychainRetry)
        let row = try XCTUnwrap(model.accounts.items.first)
        model.panelOpened()
        for _ in 0..<200 where !row.blocked { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(row.blocked)
        XCTAssertTrue(row.error?.contains("钥匙串") == true)
        model.panelClosed()
        model.panelOpened()
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(other.reads, 1)
        XCTAssertEqual(primary.reads, 1)
        primary.locked = false
        other.locked = false
        model.restore()
        model.accounts.refresh()
        for _ in 0..<200 where row.snapshot == nil || model.snapshot == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(model.needsKeychainRetry)
        XCTAssertFalse(row.blocked)
        XCTAssertEqual(other.reads, 2)
        XCTAssertEqual(primary.reads, 2)
        XCTAssertNotNil(model.snapshot)
        XCTAssertNotNil(row.snapshot)
        model.panelClosed()
    }

    func testSettingsLayout() {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: PluginSettings(model: Monitor(vault: PluginVault(), defaults: isolatedDefaults())))
        XCTAssertEqual(host.fittingSize, NSSize(width: 500, height: 560))
    }
}
