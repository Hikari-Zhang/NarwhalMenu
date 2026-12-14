import Foundation
import Combine
import NarwhalCore

@MainActor final class Monitor: ObservableObject {
    enum Mode { case disconnected, demo, live }
    @Published private(set) var mode = Mode.disconnected
    @Published private(set) var snapshot: Snapshot?
    @Published private(set) var busy = false
    @Published private(set) var failure: CloudFailure?
    @Published private(set) var connectionError: String?
    @Published private(set) var now = Date()
    let market: Market
    @Published var shopping = false { didSet { updateMarket() } }
    @Published var settings = false { didSet { updateMarket() } }

    private func updateMarket() {
        if isVisible && shopping && !settings {
            market.open(demo: mode == .demo)
        } else {
            market.close()
        }
    }

    @Published var expanded: UUID? {
        didSet { if console?.target.id != expanded { closeConsole() } }
    }
    @Published private(set) var console: CommandSession?
    private let makeChannel: @MainActor (UUID, String) throws -> ConsoleChannel
    @Published var search = ""
    @Published var filter = Filter.all
    @Published var showSearch = false
    @Published var draftsID = UUID()
    @Published private(set) var operation: ActionFlow?
    @Published private(set) var pending: [UUID: PendingAction] = [:]
    @Published private(set) var logError: String?
    @Published var actionNotice: String?
    private let journal: OperationLog
    private var operationTask: Task<Void, Never>?
    private var needsSync = false
    private let vault: SecretStore
    private let api: CloudAPI
    private var key: String?
    private var active: Task<Void, Never>?
    static let intervals = [5, 10, 15, 30, 60, 120, 300, 600]
    static let allowedSeconds = 5...600
    private static let intervalKey = "refreshIntervalSeconds"
    private let defaults: UserDefaults
    @Published private(set) var interval: Int
    private var timer: Timer?
    private var failedAt: Date?
    private var connecting = false
    private var retryAfter = Date.distantPast
    private var blocked = false
    private(set) var isVisible = false
    var openBrowser: (() -> Void)?
    var onChange: (() -> Void)?

    init(vault: SecretStore = Keychain(), api: CloudAPI = CloudAPI(), defaults: UserDefaults = .standard,
         journal: OperationLog = OperationLog(),
         makeChannel: @escaping @MainActor (UUID, String) throws -> ConsoleChannel = { try ConsoleSocket(vmID: $0, key: $1) }) {
        self.makeChannel = makeChannel
        self.journal = journal
        self.defaults = defaults
        let saved = defaults.integer(forKey: Self.intervalKey)
        interval = Self.allowedSeconds.contains(saved) ? saved : 30
        self.vault = vault
        self.api = api
        self.market = Market(api: api)
    }

    enum Filter: String, CaseIterable, Identifiable {
        case all = "全部", issues = "待处理", online = "运行中", offline = "已停止", unknown = "未知"
        var id: String { rawValue }
    }
    var all: [Instance] { snapshot?.instances ?? [] }
    var running: Int { all.filter { $0.power == .running }.count }
    var issues: Int { all.filter { hasIssue($0) }.count }
    var stale: Bool { snapshot.map { now.timeIntervalSince($0.fetched) >= 600 } ?? false }
    var needsKey: Bool { mode == .live && failure?.requiresCredentials == true }
    var connectionStatus: String {
        if busy && (connecting || snapshot == nil) { return "正在验证" }
        if needsKey { return "验证未通过" }
        if failure == .forbidden { return "访问受限" }
        if failure != nil { return "同步失败" }
        if mode == .live { return snapshot == nil ? "待验证" : "已连接" }
        return "未连接"
    }

    var canRefresh: Bool { operation == nil && !busy && (mode == .demo || (mode == .live && now >= retryAfter)) }
    var filtered: [Instance] {
        all.filter { vm in
            guard vm.matches(search) else { return false }
            switch filter {
            case .all: return true
            case .issues: return hasIssue(vm)
            case .online: return vm.power == .running
            case .offline: return vm.power == .stopped
            case .unknown: return vm.power == .unknown
            }
        }.sorted { lhs, rhs in
            let a = lhs.priority(now), b = rhs.priority(now)
            if a != b { return a < b }
            if a < 3 && lhs.expiry != rhs.expiry { return (lhs.expiry ?? .distantFuture) < (rhs.expiry ?? .distantFuture) }
            let order = lhs.name.localizedStandardCompare(rhs.name)
            return order == .orderedSame ? lhs.shortID < rhs.shortID : order == .orderedAscending
        }
    }

    func restore() {
        guard mode == .disconnected else { return }
        do {
            if let saved = try vault.read() {
                key = saved
                mode = .live
                connectionError = nil
            }
        } catch { connectionError = "无法读取钥匙串，请解锁后重试。" }
        onChange?()
    }

    func setInterval(_ seconds: Int) {
        guard Self.allowedSeconds.contains(seconds), interval != seconds else { return }
        interval = seconds
        defaults.set(seconds, forKey: Self.intervalKey)
        tick()
    }

    func panelOpened(at date: Date = .now) {
        guard !isVisible else { return }
        isVisible = true
        updateMarket()
        failedAt = nil
        tick(at: date)
    }

    func panelClosed() {
        isVisible = false
        updateMarket()
        closeConsole()
        cancelOperation()
        draftsID = UUID()
        // Explicit credential validation can finish. Stop polling, including pending pages.
        if !connecting {
            active?.cancel()
            active = nil
            busy = false
        }
        tick()
    }

    // Reopening never resets the time of the last successful snapshot.
    // After a failed request, space retries within this open session.
    var nextRefresh: Date? {
        guard isVisible, mode == .live, !busy, !blocked, operation == nil else { return nil }
        let base = failedAt ?? (needsSync ? .distantPast : snapshot?.fetched ?? .distantPast)
        return max(retryAfter, base.addingTimeInterval(Double(interval)))
    }

    func tick(at date: Date = .now) {
        timer?.invalidate()
        timer = nil
        now = date
        onChange?()
        if let due = nextRefresh, due <= date {
            refresh()
            return
        }
        // The only closed-panel deadline updates the local stale badge, never the network.
        let staleAt = snapshot?.fetched.addingTimeInterval(600)
        let deadlines = [nextRefresh, staleAt].compactMap { $0 }.filter { $0 > date }
        guard mode == .live, let fire = deadlines.min() else { return }
        let next = Timer(timeInterval: fire.timeIntervalSince(date), repeats: false) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(next, forMode: .common)
        timer = next
    }

    func refresh() {
        guard operation == nil else { return }
        if mode == .demo {
            now = .now
            snapshot = .example(now)
            return
        }
        guard isVisible, let key, canRefresh else { return }
        start(key: key, connecting: false)
    }

    func connect(_ input: String) {
        guard !busy, operation == nil, console == nil else { return }
        let padding = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{feff}\u{200b}"))
        var proposed = input.trimmingCharacters(in: padding)
        guard !proposed.isEmpty else { return }
        // Accept a single copied Bearer header, but never forward extra header lines.
        if let prefix = proposed.prefixMatch(of: #/(?i)(?:authorization:[ \t]*)?bearer[ \t]+/#) {
            proposed = String(proposed[prefix.range.upperBound...]).trimmingCharacters(in: padding)
        }
        if proposed.count >= 2, let first = proposed.first, first == proposed.last, first == "\"" || first == "'" {
            proposed = String(proposed.dropFirst().dropLast()).trimmingCharacters(in: padding)
        }
        guard !proposed.isEmpty, !proposed.contains("***"), !proposed.contains("..."),
              proposed.utf8.allSatisfy({ (33...126).contains($0) }) else {
            connectionError = CloudFailure.keyFormat.message
            return
        }
        if retryAfter > Date() { connectionError = "平台限流，请稍后再试。"; return }
        start(key: proposed, connecting: true)
    }

    private func start(key: String, connecting: Bool) {
        connectionError = nil
        busy = true
        self.connecting = connecting
        timer?.invalidate()
        timer = nil
        active = Task { [weak self, api] in
            let result: Result<Snapshot, Error>
            do { result = .success(try await api.snapshot(key: key)) }
            catch { result = .failure(error) }
            guard let self, !Task.isCancelled else { return }
            self.busy = false
            self.active = nil
            self.connecting = false
            defer { self.tick() }
            switch result {
            case .success(let new):
                if connecting {
                    do { try self.vault.write(key) }
                    catch { self.connectionError = "验证通过，但无法写入钥匙串。请解锁后重试。"; return }
                    self.actionNotice = nil
                    self.key = key
                    self.shopping = false
                    self.mode = .live
                    self.resetList()
                    self.closeSettings()
                }
                self.blocked = false
                self.failure = nil
                self.failedAt = nil
                self.snapshot = new
                self.needsSync = false
                self.reconcile(new.instances)
                if let console = self.console, !self.canUseConsole(console.target) {
                    self.closeConsole()
                    self.actionNotice = "实例状态或连接信息已变化，已关闭命令页。"
                }
                if !new.instances.contains(where: { $0.id == self.expanded }) { self.expanded = nil }
            case .failure(let error):
                let problem = error as? CloudFailure ?? .network
                if case .rateLimited(let seconds) = problem { self.retryAfter = Date().addingTimeInterval(Double(seconds)) }
                if connecting { self.connectionError = problem.message }
                else {
                    self.failedAt = .now
                    self.blocked = problem.requiresCredentials || problem == .forbidden
                    self.failure = problem
                    self.closeConsole()
                }
            }
        }
    }

    func resetList() {
        showSearch = false
        filter = .all
        search = ""
        expanded = nil
    }

    func demo() {
        guard mode == .disconnected, !busy else { return }
        mode = .demo
        settings = false
        connectionError = nil
        draftsID = UUID()
        refresh()
        onChange?()
    }

    func disconnect() {
        guard operation == nil else { return }
        closeConsole()
        if mode == .live {
            do { try vault.delete() }
            catch { connectionError = "无法删除钥匙串中的密钥，请解锁后重试。"; return }
        }
        timer?.invalidate()
        timer = nil
        active?.cancel()
        active = nil
        connecting = false
        failedAt = nil
        key = nil
        busy = false
        blocked = false
        failure = nil
        pending = [:]
        logError = nil
        actionNotice = nil
        needsSync = false
        snapshot = nil
        shopping = false
        mode = .disconnected
        closeSettings()
        resetList()
        onChange?()
    }

    func closeSettings() {
        settings = false
        connectionError = nil
        draftsID = UUID()
    }
}

extension Snapshot {
    static func example(_ now: Date) -> Snapshot {
        let day = 86400.0
        let json = """
        [
          {"id":"f0419da0-3696-4a19-abc3-2dc8fa9ce722","remark":"Tokyo Lab","machine_region":"JP","status":"running","cpu":1,"cpu_pct":12.4,"ram_mb":512,"ram_used_mb":188,"monthly_traffic_gb":200,"monthly_traffic_in":22924378112,"monthly_traffic_out":14173392076,"expires_at":\(now.timeIntervalSince1970 + day * 2),"price_monthly":0.50,"auto_renew":false,"disk_gb":8,"bandwidth_mbps":500,"os_name":"Debian 12","machine_entry_host":"jp.example.com"},
          {"id":"cc3a619b-3696-4a19-abc3-2dc8fa9ce722","remark":"Seattle Edge","machine_region":"US","status":"running","cpu":2,"cpu_pct":4,"ram_mb":1024,"ram_used_mb":628,"monthly_traffic_gb":500,"monthly_traffic_in":128849018880,"monthly_traffic_out":67108864000,"expires_at":\(now.timeIntervalSince1970 + day * 45),"price_monthly":1.25,"auto_renew":true,"disk_gb":16,"bandwidth_mbps":1000,"os_name":"Alpine Linux","machine_entry_host":"us.example.com"}
        ]
        """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let rows = (try? decoder.decode([Instance].self, from: Data(json.utf8))) ?? []
        return Snapshot(instances: rows, balance: 12.50, fetched: now)
    }
}


extension Monitor {
    private func hasIssue(_ vm: Instance) -> Bool {
        vm.priority(now) < 3 || pending[vm.id] != nil
    }

    var canOperate: Bool {
        isVisible && canRefresh && !settings && failure == nil && !stale && logError == nil
    }

    private func reconcile(_ rows: [Instance]) {
        do {
            var records = try journal.read()
            var changed = false
            for vm in rows {
                guard var record = records[vm.id] else { continue }
                if let result = record.observe(vm) {
                    records[vm.id] = nil
                    actionNotice = "\(vm.name) · \(result)"
                    changed = true
                } else if record.sawRestart != records[vm.id]?.sawRestart {
                    actionNotice = "\(vm.name) · \(record.note)"
                    records[vm.id] = record
                    changed = true
                }
            }
            if changed { try journal.save(records) }
            pending = records
            logError = nil
        } catch {
            logError = "无法读取或保存待核对记录，已暂停操作。请检查本机存储后刷新。"
        }
    }

    func begin(_ kind: VMAction, id: UUID) {
        guard isVisible, expanded == id, !settings, !busy, operation == nil, console == nil,
              let vm = all.first(where: { $0.id == id }) else { return }
        var flow = ActionFlow(kind: kind, vm: vm)
        if let record = pending[id] {
            guard record.kind == kind, logError == nil else { return }
            flow.phase = .resolve
        } else {
            guard canOperate else { return }
            if mode == .demo {
                flow.balance = snapshot?.balance
                flow.phase = .review
            }
        }
        actionNotice = nil
        operation = flow
        tick()
        if flow.phase == .loading { check(flow, confirmed: false) }
    }

    func confirm(_ token: UUID) {
        guard let flow = operation, flow.id == token, flow.phase == .review,
              isVisible, flow.problem() == nil else { return }
        if mode == .demo {
            actionNotice = "演示完成，未实际\(flow.kind.label)或扣款。"
            cancelOperation()
            return
        }
        operation?.phase = .validating
        check(flow, confirmed: true)
    }

    private func check(_ flow: ActionFlow, confirmed: Bool) {
        guard let key, mode == .live else { cancelOperation(); return }
        operationTask = Task { [weak self, api] in
            let vm: Instance, balance: Decimal?
            do {
                (vm, balance) = try await api.inspect(flow.vm.id, for: flow.kind, key: key)
            } catch {
                guard let self, self.operation?.id == flow.id, !Task.isCancelled else { return }
                let issue = error as? CloudFailure ?? .network
                self.handleRestriction(issue)
                self.operation?.phase = .failed("未提交\(flow.kind.label)。" + issue.message)
                return
            }
            guard let self, !Task.isCancelled, self.isVisible, self.operation?.id == flow.id else { return }
            guard flow.unchanged(vm), !confirmed || flow.balance == balance else {
                self.needsSync = true
                self.operation?.phase = .failed("实例信息或余额已变化，未提交操作。返回刷新后请重新确认。")
                return
            }
            var checked = flow
            checked.vm = vm
            checked.balance = balance
            guard confirmed else {
                checked.phase = .review
                self.operation = checked
                return
            }
            if let problem = checked.problem() {
                self.operation?.phase = .failed(problem)
                return
            }
            await self.send(checked, key: key)
        }
    }

    private func handleRestriction(_ issue: CloudFailure) {
        switch issue {
        case .rateLimited(let seconds):
            retryAfter = Date().addingTimeInterval(Double(seconds))
            failure = issue
        case _ where issue.requiresCredentials || issue == .forbidden:
            blocked = true
            failure = issue
        default: break
        }
    }

    // No suspension between checking the confirmation, saving the lock and entering .sending.
    private func send(_ flow: ActionFlow, key: String) async {
        guard operation?.phase == .validating, operation?.id == flow.id, isVisible, !Task.isCancelled else { return }
        let id = flow.vm.id
        do {
            var records = try journal.read()
            guard records[id] == nil else {
                pending = records
                operation?.phase = .failed("该实例有操作待核对，未提交新请求。请返回详情核对。")
                return
            }
            records[id] = PendingAction(flow)
            try journal.save(records)
            pending = records
        } catch {
            operation?.phase = .failed("无法保存待核对记录，未提交。请检查本机存储。")
            return
        }
        operation?.phase = .sending
        let prefix = "\(flow.vm.name) · "
        do {
            try await api.submit(flow.kind, id: id, key: key)
            pending[id]?.accepted = true
        } catch {
            let issue = error as? CloudFailure ?? .network
            handleRestriction(issue)
            if issue.definitiveRejection {
                pending[id] = nil
                actionNotice = prefix + "\(flow.kind.label)请求被拒绝。" + issue.message
            }
        }
        if let item = pending[id] { actionNotice = prefix + item.note }
        do { try journal.save(pending) }
        catch { logError = "无法更新本机记录，请先到官网核对。" }
        operation = nil
        operationTask = nil
        needsSync = true
        tick()
    }

    func cancelOperation() {
        guard let flow = operation, flow.phase != .sending else { return }
        operationTask?.cancel()
        operationTask = nil
        operation = nil
        tick()
    }

    func recheck(_ token: UUID) {
        guard operation?.id == token, operation?.phase == .resolve else { return }
        needsSync = true
        failedAt = nil
        cancelOperation()
    }

    func acknowledge(_ token: UUID) {
        guard let flow = operation, flow.id == token, isVisible else { return }
        if flow.phase == .resolve {
            operation?.phase = .unlock
        } else if flow.phase == .unlock {
            do {
                var records = try journal.read()
                records[flow.vm.id] = nil
                try journal.save(records)
                pending = records
                needsSync = true
                cancelOperation()
            } catch { operation?.phase = .failed("无法解除本机操作限制，请检查本机存储。") }
        }
    }
}

extension Monitor {
    func canUseConsole(_ vm: Instance) -> Bool {
        guard isVisible, !settings, operation == nil, expanded == vm.id, mode != .disconnected,
              failure == nil, !stale, pending[vm.id] == nil, logError == nil,
              let latest = all.first(where: { $0.id == vm.id }) else { return false }
        return vm.power == .running && vm.sameConsoleTarget(as: latest)
    }

    func openConsole(_ vm: Instance) {
        guard console == nil, canUseConsole(vm) else { return }
        console = CommandSession(target: vm, demo: mode == .demo, defaults: defaults) { [weak self] in
            guard let self, self.mode == .live, self.canUseConsole(vm), let key = self.key
            else { throw CloudFailure.authentication }
            let latest = try await self.api.detail(vm.id, key: key)
            try Task.checkCancellation()
            guard self.canUseConsole(vm), vm.sameConsoleTarget(as: latest)
            else { throw CloudFailure.incomplete }
            return try self.makeChannel(vm.id, key)
        }
    }

    func closeConsole() {
        guard let console else { return }
        console.end()
        self.console = nil
    }
}

private extension Instance {
    func sameConsoleTarget(as vm: Instance) -> Bool {
        id == vm.id && userId == vm.userId && name == vm.name && region == vm.region &&
            machineEntryHost == vm.machineEntryHost && vm.power == .running
    }
}
