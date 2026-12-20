import XCTest
@testable import NarwhalCore
@testable import WhaleDock

private actor QQGFixture {
    var paths: [String] = []
    let error: Int?
    init(error: Int? = nil) { self.error = error }
    func response(_ req: URLRequest) throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(req.url)
        XCTAssertEqual(url.host, "www.qqg.net")
        XCTAssertEqual(url.scheme, "https")
        let path = url.path + (url.query.map { "?" + $0 } ?? "")
        paths.append(path)
        let jwt = req.value(forHTTPHeaderField: "Authorization")
        let data: String
        var status = 200
        switch path {
        case "/api/v1/auth":
            XCTAssertNil(jwt)
            XCTAssertEqual(req.httpMethod, "POST")
            let body = try JSONDecoder().decode([String:String].self, from: XCTUnwrap(req.httpBody))
            XCTAssertEqual(body, ["username":"u@example.test", "password":"test-token"])
            data = #"{"jwt":"session"}"#
        case "/console/v1/host?page=1&limit=20":
            status = error ?? 200
            data = #"{"count":"1","list":[{"id":"734","product_name":"vm","module":"mf_cloud","status":"Active","billing_cycle":"年","renew_amount":"3.60","due_time":1900000000}]}"#
        case "/console/v1/mf_cloud/734/part":
            data = #"{"ip":"192.0.2.1","power_status":"on","data_center":{"iso":"us"}}"#
        case "/console/v1/mf_cloud/734/flow":
            data = #"{"total_num":500,"used_num":"1.25"}"#
        case "/console/v1/mf_cloud/734/chart?type=cpu":
            data = #"{"list":[{"time":32,"value":"9.5"},{"time":31,"value":14}]}"#
        case "/console/v1/mf_cloud/734/chart?type=memory":
            data = #"{"list":[{"time":30,"total":1073741824,"used":"268435456"},{"time":33,"used":-1,"total":0}]}"#
        default: XCTFail("Unexpected request"); throw CloudFailure.forbidden
        }
        if path != "/api/v1/auth" {
            XCTAssertEqual(jwt, "Bearer session")
            XCTAssertEqual(req.httpMethod, "GET")
            XCTAssertNil(req.httpBody)
        }
        return (Data("{\"status\":\(status),\"data\":\(data)}".utf8),
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}

final class QQGTests: XCTestCase {
    private let key = "u@example.test\ntest-token"
    func testMonitoringAndDisabledRequests() async throws {
        let fixture = QQGFixture()
        let plugin = QQGPlugin { try await fixture.response($0) }
        try plugin.manifest.validate(implemented: plugin.implemented)
        XCTAssertTrue(plugin.manifest.ui.actions.isEmpty)
        XCTAssertThrowsError(try plugin.normalizeKey("single-secret"))
        let session = MonitoringSession()
        let first = try await plugin.monitor(key: key, metrics: true, traffic: true, session: session)
        let vm = try XCTUnwrap(first.instances.first)
        XCTAssertEqual(vm.displayID, "734")
        XCTAssertEqual(vm.power, .running)
        XCTAssertTrue(vm.matches("734"))
        XCTAssertEqual(vm.region, "US")
        XCTAssertEqual(vm.renewalPrice, "$3.60/年")
        XCTAssertNil(vm.priceMonthly)
        XCTAssertEqual(vm.cpuPct, 9.5)
        XCTAssertEqual(vm.memoryPercent, 25)
        XCTAssertEqual(vm.memorySample?.timeIntervalSince1970, 30)
        XCTAssertEqual(vm.trafficGB(divisor: 1e9), 1.25)
        let second = try await plugin.monitor(key: key, metrics: false, traffic: false, session: session)
        XCTAssertEqual(vm.id, second.instances.first?.id)
        XCTAssertNil(second.instances.first?.memorySample)
        XCTAssertNil(second.instances.first?.trafficUsedGB)
        let paths = await fixture.paths
        XCTAssertEqual(paths.count, 8)
        XCTAssertEqual(paths.filter { $0 == "/api/v1/auth" }.count, 1)
    }

    func testBusinessStatusAndRetry() async throws {
        for code in [401, 403, 429] {
            let fixture = QQGFixture(error: code)
            let plugin = QQGPlugin { try await fixture.response($0) }
            do { _ = try await plugin.snapshot(key: key, includeBalance: false); XCTFail() }
            catch let e as CloudFailure {
                XCTAssertEqual(e, code == 401 ? .qqgCredentials : code == 403 ? .forbidden : .rateLimited(60))
            }
        }
        let fixture = QQGFixture()
        let session = MonitoringSession()
        let good = QQGPlugin { try await fixture.response($0) }
        _ = try await good.monitor(key: key, metrics: false, traffic: false, session: session)
        let blocked = QQGFixture(error: 401)
        let bad = QQGPlugin { try await blocked.response($0) }
        do { _ = try await bad.monitor(key: key, metrics: false, traffic: false, session: session); XCTFail() }
        catch CloudFailure.qqgCredentials { }
        let paths = await blocked.paths
        XCTAssertEqual(paths.count, 3)
        XCTAssertEqual(paths[1], "/api/v1/auth")
    }

    func testPartialChartFailure() async throws {
        let fixture = QQGFixture()
        let plugin = QQGPlugin { request in
            if request.url?.query == "type=memory" { throw URLError(.timedOut) }
            return try await fixture.response(request)
        }
        let data = try await plugin.snapshot(key: key, includeBalance: true)
        XCTAssertNil(data.balance)
        XCTAssertNotNil(data.instances.first?.monitorNotice)
        XCTAssertNil(data.instances.first?.memoryPercent)
        XCTAssertEqual(data.instances.first?.cpuPct, 9.5)
    }

    @MainActor func testStandaloneAccountAndTab() async throws {
        final class Vault: SecretStore {
            var value: String?
            func read() throws -> String? { value }
            func write(_ key: String) throws { value = key }
            func delete() throws { value = nil }
        }
        let defaults = isolatedDefaults(), vault = Vault(), fixture = QQGFixture()
        let plugin = QQGPlugin { try await fixture.response($0) }
        let model = Monitor(vault: Vault(), additional: [plugin], defaults: defaults)
        model.accounts.makeStore = { _ in vault }
        model.configure { $0.enabled = false; $0.add(plugin.manifest.ui.tabs[0], in: plugin.manifest) }
        model.accounts.add(provider: QQGPlugin.pluginID, alias: "工作", secret: "test-token", username: "u@example.test")
        for _ in 0..<200 where model.accounts.testing { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(vault.value, key)
        XCTAssertEqual(model.tabs.map(\.title), ["我的 VPS","QQG 实例"])
        model.select(model.tabs[1])
        let connection = try XCTUnwrap(model.shownConnections.first)
        XCTAssertEqual(connection.plugin.manifest.website?.absoluteString, "https://www.qqg.net/productList.htm")
        XCTAssertNil(model.primaryWebsite)
        model.configure { $0.enabled = true }
        model.select(.home)
        XCTAssertEqual(model.primaryWebsite?.absoluteString, "https://dash.fuckip.me")
        XCTAssertEqual(model.shownConnections.first?.plugin.manifest.website?.host, "www.qqg.net")
        model.select(model.tabs.first { $0.owner == QQGPlugin.pluginID } ?? .home)
        XCTAssertEqual(model.primaryWebsite?.host, "dash.fuckip.me")
        XCTAssertEqual(model.aggregateRunning, 1)
        let bytes = try XCTUnwrap(defaults.data(forKey: "plugins.readAccounts.v1"))
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("test-token"))
        model.configure { $0.disabledProviders = [QQGPlugin.pluginID] }
        XCTAssertTrue(model.connections.isEmpty)
        XCTAssertEqual(model.selectedTab, .home)
        XCTAssertNil(model.accounts.items.first?.snapshot)
        let restored = Monitor(vault: Vault(), defaults: defaults)
        XCTAssertEqual(restored.accounts.items.count, 1)
        XCTAssertTrue(restored.connections.isEmpty)
        XCTAssertEqual(vault.value, key)
    }
}
