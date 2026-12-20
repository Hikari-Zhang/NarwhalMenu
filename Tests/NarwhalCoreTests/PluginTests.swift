import XCTest
import SwiftUI
@testable import NarwhalCore
@testable import WhaleDock

private final class PluginVault: SecretStore {
    var key: String?
    var reads = 0
    func read() throws -> String? { reads += 1; return key }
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

    func testSettingsLayout() {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: PluginSettings(model: Monitor(vault: PluginVault(), defaults: isolatedDefaults())))
        XCTAssertEqual(host.fittingSize, NSSize(width: 500, height: 560))
    }
}
