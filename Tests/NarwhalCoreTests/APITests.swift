import XCTest
import SwiftUI
@testable import NarwhalCore
@testable import WhaleDock

private func reply(_ request: URLRequest, _ body: String, status: Int = 200) -> (Data, URLResponse) {
    (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
}

private func page(_ number: Int, _ total: Int, _ ids: [Int]) -> String {
    let entries = ids.map { n in
        """
        {"id":"00000000-0000-0000-0000-\(String(format: "%012d", n))","remark":"VPS \(n)",
        "status":"running","ram_mb":128,"ram_used_mb":32,"cpu_pct":4.5,"monthly_traffic_in":1073741824,
        "monthly_traffic_out":1073741824,"price_monthly":0.10,"auto_renew":true,"expires_at":1800000000000,
        "credentials":{"username":"ignored","password":"never-store-this"}}
        """
    }.joined(separator: ",")
    return """
    {"code":0,"data":{"page":\(number),"total":\(total),"vms":[\(entries)]}}
    """
}

private final class Vault: SecretStore {
    var saved: String?
    func read() throws -> String? { saved }
    func write(_ key: String) throws { saved = key }
    func delete() throws { saved = nil }
}

private extension XCTestCase {
    func tempLog() -> OperationLog {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return OperationLog(file: dir.appending(path: "pending.json"))
    }
}

final class APITests: XCTestCase {
    func testAllPagesAreReadOnlyAndCredentialsIgnored() async throws {
        let client = CloudAPI { req in
            XCTAssertEqual(req.httpMethod, "GET")
            XCTAssertNil(req.httpBody)
            XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer example")
            XCTAssertEqual(req.url?.host, "api.fuckip.me")
            XCTAssertEqual(req.url?.scheme, "https")
            if req.url?.path == "/api/v1/user/me" {
                return reply(req, #"{"code":0,"data":{"available_balance":1.23}}"#)
            }
            XCTAssertEqual(req.url?.path, "/api/v1/vms")
            switch req.url?.query {
            case "page=1&page_size=20": return reply(req, page(1, 51, Array(1...20)))
            case "page=2&page_size=20": return reply(req, page(2, 51, Array(21...40)))
            case "page=3&page_size=20": return reply(req, page(3, 51, Array(41...51)))
            default: XCTFail("unexpected page"); throw CloudFailure.incomplete
            }
        }
        let snapshot = try await client.snapshot(key: "example")
        XCTAssertEqual(snapshot.instances.count, 51)
        XCTAssertEqual(snapshot.balance, Decimal(string: "1.23"))
        let vm = try XCTUnwrap(snapshot.instances.first)
        XCTAssertEqual(vm.memoryPercent, 25)
        XCTAssertEqual(vm.trafficGB(divisor: TrafficScale.binary.divisor), 2)
        XCTAssertEqual(vm.expiry?.timeIntervalSince1970, 1800000000)
        XCTAssertEqual(vm.autoRenew, true)
        XCTAssertEqual(vm.cpuPct, 4.5)
        XCTAssertFalse(String(describing: vm).contains("never-store-this"))
    }

    func testIncompletePagination() async throws {
        for data in [page(2, 2, [1]), page(2, 2, []), page(2, 3, [2]), page(1, 2, [2])] {
            let client = CloudAPI { req in
                reply(req, req.url?.query?.hasPrefix("page=1&") == true ? page(1, 2, [1]) : data)
            }
            do { _ = try await client.snapshot(key: "demo"); XCTFail() }
            catch { XCTAssertEqual(error as? CloudFailure, .incomplete) }
        }
    }

    func testEmptyAndNoBalance() async throws {
        let api = CloudAPI { req in
            if req.url?.path.hasSuffix("/me") == true { throw URLError(.timedOut) }
            return reply(req, page(1, 0, []))
        }
        let value = try await api.snapshot(key: "x")
        XCTAssertTrue(value.instances.isEmpty)
        XCTAssertNil(value.balance)
    }

    func testErrors() async throws {
        let cases: [(Int,String,CloudFailure)] = [(401,"",.authentication),(403,"",.forbidden),(429,"",.rateLimited(60)),
            (302,"",.server(302)),(200,"{}",.malformed),(200,#"{"code":10002}"#,.authentication),(200,#"{"code":123}"#,.business(123))]
        for (status, body, problem) in cases {
            let api = CloudAPI { reply($0, body, status: status) }
            do { _ = try await api.snapshot(key: "demo"); XCTFail() }
            catch { XCTAssertEqual(error as? CloudFailure, problem) }
        }
    }

    func testUnknownFieldsAreNotZero() throws {
        let data = Data(#"{"id":"be64621b-d13e-4e6c-9902-5d87fcf57ed9","status":"new-state"}"#.utf8)
        let vm = try JSONDecoder().decode(Instance.self, from: data)
        XCTAssertEqual(vm.power, .unknown)
        XCTAssertNil(vm.expiry)
        XCTAssertNil(vm.trafficGB(divisor: 1))
        XCTAssertNil(vm.memoryPercent)
    }

    @MainActor func testDemoFilterAndSignOut() {
        let model = Monitor(vault: Vault(), defaults: isolatedDefaults())
        model.demo()
        XCTAssertEqual(model.running, 2)
        XCTAssertEqual(model.issues, 1)
        model.filter = .issues
        XCTAssertEqual(model.filtered.first?.name, "Tokyo Lab")
        model.search = "SEATTLE"
        XCTAssertTrue(model.filtered.isEmpty)
        model.filter = .all
        XCTAssertEqual(model.filtered.first?.region, "US")
        model.disconnect()
        XCTAssertNil(model.snapshot)
    }

    @MainActor func testPreservesLastSnapshot() async throws {
        actor Counter {
            var n = 0
            func next() -> Int { n += 1; return n }
        }
        let counter = Counter()
        let api = CloudAPI { req in
            if req.url?.path.hasSuffix("/me") == true { return reply(req, #"{"code":0,"data":{}}"#) }
            let n = await counter.next()
            if n == 1 { return reply(req, page(1, 1, [1])) }
            if n == 2 { throw URLError(.notConnectedToInternet) }
            return reply(req, "", status: 401)
        }
        let vault = Vault()
        let model = Monitor(vault: vault, api: api, defaults: isolatedDefaults(), journal: tempLog())
        func wait() async throws {
            for _ in 0..<200 where model.busy { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertFalse(model.busy)
        }
        model.panelOpened()
        model.connect("first")
        try await wait()
        XCTAssertEqual(vault.saved, "first")
        model.refresh()
        model.refresh()
        try await wait()
        XCTAssertEqual(model.failure, .network)
        XCTAssertEqual(model.running, 1)
        model.connect("invalid")
        try await wait()
        XCTAssertNotNil(model.connectionError)
        XCTAssertEqual(vault.saved, "first")
        XCTAssertEqual(model.running, 1)
        model.refresh()
        try await wait()
        XCTAssertEqual(model.failure, .authentication)
        XCTAssertEqual(model.running, 1)
        model.disconnect()
        XCTAssertNil(vault.saved)
        XCTAssertNil(model.snapshot)
    }
}


@MainActor
final class RefreshTests: XCTestCase {
    private actor Calls {
        var pages = 0
        func record() -> Int { pages += 1; return pages }
    }

    private func monitor(failingOn second: Int? = nil, status: Int = 500) -> (Monitor, Calls, UserDefaults) {
        let calls = Calls()
        let api = CloudAPI { req in
            if req.url?.path.hasSuffix("/me") == true { return reply(req, #"{"code":0,"data":{}}"#) }
            if await calls.record() == second { return reply(req, "", status: status) }
            return reply(req, page(1, 1, [1]))
        }
        let vault = Vault()
        vault.saved = "test"
        let name = "WhaleDockTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let m = Monitor(vault: vault, api: api, defaults: defaults, journal: tempLog())
        m.restore()
        return (m, calls, defaults)
    }

    private func waitForResult(_ m: Monitor) async throws {
        for _ in 0..<200 where m.busy { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(m.busy)
    }

    func testHiddenLaunchWakeAndReopening() async throws {
        let (m, calls, _) = monitor()
        XCTAssertFalse(m.busy)
        m.tick(at: Date().addingTimeInterval(900))
        XCTAssertNil(m.nextRefresh)
        XCTAssertFalse(m.busy)
        m.panelOpened()
        XCTAssertTrue(m.busy)
        try await waitForResult(m)
        let last = try XCTUnwrap(m.snapshot?.fetched)
        m.panelClosed()
        m.panelOpened(at: last.addingTimeInterval(20))
        XCTAssertFalse(m.busy)
        XCTAssertEqual(m.nextRefresh, last.addingTimeInterval(30))
        m.tick(at: last.addingTimeInterval(29.9))
        XCTAssertFalse(m.busy)
        m.tick(at: last.addingTimeInterval(30))
        XCTAssertTrue(m.busy)
        try await waitForResult(m)
        m.panelClosed()
        m.tick(at: last.addingTimeInterval(900))
        XCTAssertNil(m.nextRefresh)
        XCTAssertTrue(m.stale)
        XCTAssertFalse(m.busy)
        m.panelOpened(at: last.addingTimeInterval(901))
        XCTAssertTrue(m.busy)
        m.tick(at: last.addingTimeInterval(902))
        try await waitForResult(m)
        let count = await calls.pages
        XCTAssertEqual(count, 3)
        m.panelClosed()
    }

    func testPersistCustomIntervalAndManualRefresh() async throws {
        let (m, _, defaults) = monitor()
        XCTAssertEqual(m.interval, 30)
        m.setInterval(47)
        m.setInterval(0)
        m.setInterval(601)
        XCTAssertEqual(Monitor(vault: Vault(), defaults: defaults).interval, 47)
        m.panelOpened()
        try await waitForResult(m)
        let last = try XCTUnwrap(m.snapshot?.fetched)
        XCTAssertEqual(m.nextRefresh, last.addingTimeInterval(47))
        m.setInterval(120)
        XCTAssertEqual(m.nextRefresh, last.addingTimeInterval(120))
        m.refresh()
        try await waitForResult(m)
        let manual = try XCTUnwrap(m.snapshot?.fetched)
        XCTAssertGreaterThan(manual, last)
        XCTAssertEqual(m.nextRefresh, manual.addingTimeInterval(120))
        m.panelClosed()
    }

    func testMenuIconDimsOnStaleDataAndFailureAndRecovers() async throws {
        _ = NSApplication.shared
        let (m, _, _) = monitor(failingOn: 3)
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        defer { NSStatusBar.system.removeStatusItem(item) }
        let button = try XCTUnwrap(item.button)
        func iconOpacity() throws -> CGFloat {
            let image = try XCTUnwrap(button.image)
            XCTAssertTrue(image.isTemplate)
            XCTAssertEqual(button.alphaValue, 1)
            let data = try XCTUnwrap(image.tiffRepresentation)
            let pixels = try XCTUnwrap(NSBitmapImageRep(data: data))
            // Sample the solid center of the whale, away from its outline and eye.
            let center = try XCTUnwrap(pixels.colorAt(x: pixels.pixelsWide / 2, y: pixels.pixelsHigh / 2))
            return center.alphaComponent
        }
        m.onChange = { [weak m] in
            if let m { NarwhalApp.updateStatus(button, model: m) }
        }
        m.panelOpened()
        try await waitForResult(m)
        let last = try XCTUnwrap(m.snapshot?.fetched)
        m.panelClosed()
        m.tick(at: last.addingTimeInterval(599))
        XCTAssertEqual(try iconOpacity(), 1, accuracy: 0.01)
        let normalTitle = button.title
        m.tick(at: last.addingTimeInterval(600))
        XCTAssertEqual(try iconOpacity(), 0.45, accuracy: 0.01)
        XCTAssertTrue(button.isEnabled)
        XCTAssertEqual(button.title, "")
        XCTAssertTrue(button.toolTip?.contains("数据已过期") == true)

        m.panelOpened(at: last.addingTimeInterval(601))
        try await waitForResult(m)
        XCTAssertEqual(try iconOpacity(), 1, accuracy: 0.01)
        XCTAssertEqual(button.title, normalTitle)
        m.refresh()
        try await waitForResult(m)
        XCTAssertFalse(m.stale)
        XCTAssertEqual(m.failure, .server(500))
        XCTAssertEqual(try iconOpacity(), 0.45, accuracy: 0.01)
        XCTAssertTrue(button.isEnabled)
        XCTAssertEqual(button.title, "")
        m.refresh()
        try await waitForResult(m)
        XCTAssertEqual(try iconOpacity(), 1, accuracy: 0.01)
        XCTAssertEqual(button.title, normalTitle)
        m.panelClosed()
    }

    func testErrorDoesNotMarkSnapshotFresh() async throws {
        let (m, calls, _) = monitor(failingOn: 2)
        m.panelOpened()
        try await waitForResult(m)
        let last = try XCTUnwrap(m.snapshot?.fetched)
        m.tick(at: last.addingTimeInterval(31))
        try await waitForResult(m)
        XCTAssertEqual(m.failure, .server(500))
        XCTAssertEqual(m.snapshot?.fetched, last)
        m.panelClosed()
        m.panelOpened(at: last.addingTimeInterval(32))
        XCTAssertTrue(m.busy)
        try await waitForResult(m)
        XCTAssertNil(m.failure)
        let count = await calls.pages
        XCTAssertEqual(count, 3)
        m.panelClosed()
    }

    func testRateLimitAndAuthenticationSurviveReopen() async throws {
        for status in [401, 429] {
            let (m, calls, _) = monitor(failingOn: 1, status: status)
            m.panelOpened()
            try await waitForResult(m)
            m.panelClosed()
            m.panelOpened()
            XCTAssertFalse(m.busy)
            if status == 429 {
                XCTAssertFalse(m.canRefresh)
                XCTAssertGreaterThan(try XCTUnwrap(m.nextRefresh), Date().addingTimeInterval(55))
            } else { XCTAssertNil(m.nextRefresh) }
            let count = await calls.pages
            XCTAssertEqual(count, 1)
            m.panelClosed()
        }
    }

    func testTimerFiresOnlyWhileOpen() async throws {
        let (m, calls, _) = monitor()
        m.setInterval(5)
        m.panelOpened()
        try await waitForResult(m)
        let first = try XCTUnwrap(m.snapshot?.fetched)
        try await Task.sleep(for: .seconds(5.5))
        let second = try XCTUnwrap(m.snapshot?.fetched)
        XCTAssertGreaterThanOrEqual(second.timeIntervalSince(first), 4.99)
        m.panelClosed()
        try await Task.sleep(for: .seconds(5.5))
        XCTAssertEqual(m.snapshot?.fetched, second)
        let count = await calls.pages
        XCTAssertEqual(count, 2)
    }
}

private actor MockPlatform {
    enum Outcome { case success, timeout, denied, limited, invalid, delayed }
    let outcome: Outcome
    var posts: [String] = []
    var reads = 0
    var price = "0.10"
    var balance = "1.00"
    var expiry = 1900000000
    var power = "running"
    var wrongID = false
    init(_ outcome: Outcome = .success) { self.outcome = outcome }

    func change(price: String = "0.10", balance: String = "1.00", power: String = "running",
                wrongID: Bool = false, expiry: Int = 1900000000) {
        self.price = price
        self.balance = balance
        self.power = power
        self.wrongID = wrongID
        self.expiry = expiry
    }

    func load(_ req: URLRequest) async throws -> (Data, URLResponse) {
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer fake-key")
        XCTAssertEqual(req.url?.host, "api.fuckip.me")
        XCTAssertNil(req.httpBody)
        let path = req.url!.path
        let id = "ab345678-0000-0000-0000-000000000001"
        if req.httpMethod == "POST" {
            XCTAssertNil(req.url?.query)
            posts.append(path)
            switch outcome {
            case .timeout: throw URLError(.timedOut)
            case .denied: return reply(req, #"{"code":321}"#)
            case .limited: return reply(req, "", status: 429)
            case .invalid: return reply(req, "{}")
            case .delayed: try await Task.sleep(for: .milliseconds(150))
            case .success: break
            }
            if path.hasSuffix("/renew") { expiry += 2592000 }
            else { power = "restarting" }
            return reply(req, #"{"code":0,"msg":"ok"}"#)
        }
        XCTAssertEqual(req.httpMethod, "GET")
        reads += 1
        let vm = """
        {"id":"\(wrongID ? UUID().uuidString : id)","remark":"Test","status":"\(power)",
         "price_monthly":\(price),"expires_at":\(expiry),"machine_expires_at":0,"auto_renew":true}
        """
        switch path {
        case "/api/v1/vms": return reply(req, """
        {"code":0,"data":{"page":1,"total":1,"vms":[\(vm)]}}
        """)
        case "/api/v1/user/me": return reply(req, """
        {"code":0,"data":{"available_balance":\(balance)}}
        """)
        default:
            XCTAssertEqual(path, "/api/v1/vms/" + id)
            return reply(req, "{\"code\":0,\"data\":\(vm)}")
        }
    }
}

@MainActor
final class ActionTests: XCTestCase {
    private func wait(_ done: () -> Bool) async throws {
        for _ in 0..<400 {
            if done() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Operation did not settle")
    }

    private func open(_ mock: MockPlatform, log: OperationLog? = nil) async throws -> (Monitor, UUID) {
        let vault = Vault()
        vault.saved = "fake-key"
        let m = Monitor(vault: vault, api: CloudAPI { try await mock.load($0) }, defaults: isolatedDefaults(), journal: log ?? tempLog())
        m.restore()
        m.panelOpened()
        try await wait { !m.busy }
        let id = try XCTUnwrap(m.all.first?.id)
        m.expanded = id
        return (m, id)
    }

    private func review(_ m: Monitor, _ kind: VMAction, _ id: UUID) async throws -> UUID {
        m.begin(kind, id: id)
        try await wait { m.operation?.phase == .review }
        XCTAssertNil(m.nextRefresh)
        return try XCTUnwrap(m.operation?.id)
    }

    func testCancelCloseAndStaleConfirmNeverWrite() async throws {
        let mock = MockPlatform()
        let (m, id) = try await open(mock)
        let old = try await review(m, .renew, id)
        m.cancelOperation()
        let current = try await review(m, .restart, id)
        m.confirm(old)
        XCTAssertEqual(m.operation?.phase, .review)
        m.panelClosed()
        m.confirm(current)
        m.panelOpened()
        let token = try await review(m, .renew, id)
        m.confirm(token)
        m.panelClosed()
        try await Task.sleep(for: .milliseconds(50))
        let writes = await mock.posts
        XCTAssertEqual(writes, [])
        XCTAssertNil(m.operation)
    }

    func testRenewOnlyOnceAndVerifyExpiry() async throws {
        let mock = MockPlatform()
        let (m, id) = try await open(mock)
        let token = try await review(m, .renew, id)
        XCTAssertEqual(m.operation?.balance, 1)
        let initial = await mock.posts
        XCTAssertTrue(initial.isEmpty)
        m.confirm(token)
        m.confirm(token)
        try await wait { m.operation == nil && !m.busy }
        let writes = await mock.posts
        XCTAssertEqual(writes, ["/api/v1/vms/\(id.uuidString.lowercased())/renew"])
        XCTAssertTrue(m.pending.isEmpty)
        XCTAssertTrue(m.actionNotice?.contains("延至") == true)
        m.panelClosed()
    }

    func testRestartVerifiedOnlyAfterTransition() async throws {
        let mock = MockPlatform()
        let (m, id) = try await open(mock)
        let token = try await review(m, .restart, id)
        m.confirm(token)
        try await wait { m.operation == nil && !m.busy }
        XCTAssertTrue(m.pending[id]?.sawRestart == true)
        let writes = await mock.posts
        XCTAssertEqual(writes, ["/api/v1/vms/\(id.uuidString.lowercased())/restart"])
        await mock.change(power: "running")
        m.refresh()
        try await wait { !m.busy }
        XCTAssertTrue(m.pending.isEmpty)
        XCTAssertTrue(m.actionNotice?.contains("恢复运行") == true)
        m.panelClosed()
    }

    func testRejectChangesAndWrongTarget() async throws {
        for n in 0..<5 {
            let mock = MockPlatform()
            let (m, id) = try await open(mock)
            let token = try await review(m, n == 3 ? .restart : .renew, id)
            switch n {
            case 0: await mock.change(price: "0.11")
            case 1: await mock.change(balance: "0.01")
            case 2: await mock.change(expiry: 1900000100)
            case 3: await mock.change(power: "stopped")
            default: await mock.change(wrongID: true)
            }
            m.confirm(token)
            try await wait { if case .failed = m.operation?.phase { return true }; return false }
            let writes = await mock.posts
            XCTAssertTrue(writes.isEmpty)
            m.panelClosed()
        }
    }

    func testRejectInsufficientFundsAndStoppedRestart() async throws {
        let mock = MockPlatform()
        await mock.change(balance: "0.01", power: "stopped")
        let (m, id) = try await open(mock)
        for kind in [VMAction.renew, .restart] {
            let token = try await review(m, kind, id)
            XCTAssertNotNil(m.operation?.problem())
            m.confirm(token)
            XCTAssertEqual(m.operation?.phase, .review)
            m.cancelOperation()
        }
        let writes = await mock.posts
        XCTAssertTrue(writes.isEmpty)
        m.panelClosed()
    }

    func testUnknownResultSurvivesRelaunchAndNeedsAcknowledgement() async throws {
        for outcome in [MockPlatform.Outcome.timeout, .invalid] {
            let mock = MockPlatform(outcome)
            let log = tempLog()
            let (m, id) = try await open(mock, log: log)
            let token = try await review(m, .renew, id)
            m.confirm(token)
            try await wait { m.operation == nil && !m.busy }
            m.panelClosed()
            XCTAssertFalse(String(decoding: try Data(contentsOf: log.file), as: UTF8.self).contains("fake-key"))
            let (next, _) = try await open(mock, log: log)
            XCTAssertEqual(next.pending[id]?.accepted, false)
            next.begin(.renew, id: id)
            let check = try XCTUnwrap(next.operation?.id)
            XCTAssertEqual(next.operation?.phase, .resolve)
            next.confirm(check)
            next.acknowledge(check)
            XCTAssertNotNil(next.pending[id])
            next.acknowledge(check)
            try await wait { !next.busy }
            XCTAssertNil(next.pending[id])
            let writes = await mock.posts
            XCTAssertEqual(writes.count, 1)
            next.panelClosed()
        }
    }

    func testSubmissionFinishesWhenClosedAndSyncsOnOpen() async throws {
        let mock = MockPlatform(.delayed)
        let (m, id) = try await open(mock)
        let token = try await review(m, .renew, id)
        m.confirm(token)
        try await wait { m.operation?.phase == .sending }
        let count = await mock.reads
        m.panelClosed()
        try await wait { m.operation == nil }
        let later = await mock.reads
        XCTAssertEqual(count, later)
        XCTAssertEqual(m.pending[id]?.accepted, true)
        m.panelOpened()
        XCTAssertTrue(m.busy)
        try await wait { !m.busy }
        XCTAssertNil(m.pending[id])
        m.panelClosed()
    }

    func testRejectionAndRateLimit() async throws {
        for outcome in [MockPlatform.Outcome.denied, .limited] {
            let mock = MockPlatform(outcome)
            let (m, id) = try await open(mock)
            let token = try await review(m, .restart, id)
            m.confirm(token)
            try await wait { m.operation == nil && !m.busy }
            XCTAssertTrue(m.pending.isEmpty)
            XCTAssertTrue(m.actionNotice?.contains("被拒绝") == true)
            if outcome == .limited { XCTAssertFalse(m.canRefresh) }
            m.panelClosed()
        }
    }

    func testCorruptJournalPreventsSubmission() async throws {
        let mock = MockPlatform()
        let log = tempLog()
        try log.save([:])
        let (m, id) = try await open(mock, log: log)
        let token = try await review(m, .renew, id)
        try Data("invalid".utf8).write(to: log.file)
        m.confirm(token)
        try await wait { if case .failed = m.operation?.phase { return true }; return false }
        m.cancelOperation()
        m.refresh()
        try await wait { !m.busy }
        XCTAssertNotNil(m.logError)
        XCTAssertFalse(m.canOperate)
        let writes = await mock.posts
        XCTAssertEqual(writes.count, 0)
        m.panelClosed()
    }

    func testRunningAloneDoesNotProveRestart() async throws {
        let mock = MockPlatform(.timeout)
        let (m, id) = try await open(mock)
        let token = try await review(m, .restart, id)
        m.confirm(token)
        try await wait { m.operation == nil && !m.busy }
        XCTAssertEqual(m.pending[id]?.sawRestart, false)
        m.begin(.restart, id: id)
        let check = try XCTUnwrap(m.operation?.id)
        m.recheck(check)
        try await wait { !m.busy }
        XCTAssertNotNil(m.pending[id])
        let writes = await mock.posts
        XCTAssertEqual(writes.count, 1)
        m.panelClosed()
    }

    func testDemoNeverUsesNetwork() async throws {
        let m = Monitor(vault: Vault(), api: CloudAPI { _ in XCTFail(); throw CloudFailure.network }, defaults: isolatedDefaults(), journal: tempLog())
        m.demo()
        m.panelOpened()
        let id = try XCTUnwrap(m.all.first?.id)
        m.expanded = id
        for kind in [VMAction.renew, .restart] {
            let token = try await review(m, kind, id)
            m.confirm(token)
            XCTAssertNil(m.operation)
            XCTAssertTrue(m.pending.isEmpty)
        }
        m.panelClosed()
    }
}

@MainActor final class ConsoleTargetTests: XCTestCase {
    func testUpdatedIdentityOrPowerBlocksConnection() async throws {
        for wrong in [true, false] {
            let mock = MockPlatform()
            let vault = Vault()
            vault.saved = "fake-key"
            let m = Monitor(vault: vault, api: CloudAPI { try await mock.load($0) }, defaults: isolatedDefaults(), journal: tempLog(),
                            makeChannel: { _,_ in XCTFail("Changed target"); throw CloudFailure.incomplete })
            m.restore()
            m.panelOpened()
            for _ in 0..<200 where m.busy { try await Task.sleep(for: .milliseconds(5)) }
            let vm = try XCTUnwrap(m.all.first)
            m.expanded = vm.id
            m.openConsole(vm)
            let s = try XCTUnwrap(m.console)
            await mock.change(power: wrong ? "running" : "stopped", wrongID: wrong)
            s.connect()
            for _ in 0..<200 where s.state == .connecting { try await Task.sleep(for: .milliseconds(5)) }
            if case .stopped = s.state {} else { XCTFail("Expected preflight rejection") }
            let writes = await mock.posts
            XCTAssertTrue(writes.isEmpty)
            m.panelClosed()
        }
    }
}

func isolatedDefaults() -> UserDefaults { UserDefaults(suiteName: "WhaleDock.Tests." + UUID().uuidString)! }
