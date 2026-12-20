import Foundation
import Combine
import NarwhalCore

struct MarketFilter: Hashable {
    enum Sort: String, CaseIterable {
        case low = "月价从低到高", high = "月价从高到低", newest = "最新上架"
    }

    var keyword = ""
    var region = ""
    var budget = ""
    var inStock = true
    var cores = 0
    var ram = 0
    var disk = 0
    var bandwidth = 0
    var traffic = 0
    var sort = Sort.low

    private var input: String { budget.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var ceiling: Decimal? {
        guard input.wholeMatch(of: #/(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)/#) != nil else { return nil }
        return Decimal(string: input, locale: Locale(identifier: "en_US_POSIX"))
    }
    var invalidBudget: Bool { !input.isEmpty && ceiling == nil }

    func apply(to plans: [MarketPlan]) -> [MarketPlan] {
        let price = ceiling
        guard input.isEmpty || price != nil else { return [] }
        let words = keyword.lowercased().split(whereSeparator: \.isWhitespace)
        let matches = plans.filter { plan in
            guard !inStock || plan.available,
                  region.isEmpty || region == plan.region,
                  price.map({ plan.priceMonthly <= $0 }) ?? true,
                  plan.cpu >= cores, plan.ramMb >= ram, plan.diskGb >= disk,
                  plan.bandwidthMbps == 0 || plan.bandwidthMbps >= bandwidth,
                  plan.monthlyTrafficGb == 0 || plan.monthlyTrafficGb >= traffic else { return false }
            guard !words.isEmpty else { return true }
            let names = [plan.name, plan.machineName, plan.ownerName, plan.region, plan.regionName,
                         plan.machineVmType, plan.id.uuidString].compactMap { $0 }
            let text = (names + (plan.machineTags ?? [])).joined(separator: " ").lowercased()
            return words.allSatisfy { text.contains($0) }
        }
        if sort == .newest { return matches.sorted { ($0.createdAt ?? 0) > ($1.createdAt ?? 0) } }
        return matches.sorted {
            sort == .low ? $0.priceMonthly < $1.priceMonthly : $0.priceMonthly > $1.priceMonthly
        }
    }
}

@MainActor final class Market: ObservableObject {
    @Published var filter = MarketFilter() {
        didSet { if filter != oldValue { results = filter.apply(to: plans) } }
    }
    @Published private(set) var results = [MarketPlan]()
    @Published private(set) var regions = [String]()
    @Published private(set) var fetched: Date?
    @Published private(set) var loading = false
    @Published private(set) var error: String?
    @Published private(set) var coolingDown = false
    private var plans = [MarketPlan]()
    private var task: Task<Void, Never>?
    private var cooldown: Task<Void, Never>?
    private var retryAt = Date.distantPast
    private let api: any ProviderPlugin
    private var visible = false
    private var demo = false

    private let now: () -> Date

    init(api: any ProviderPlugin, now: @escaping () -> Date = Date.init) {
        self.api = api
        self.now = now
    }

    func open(demo: Bool) {
        visible = true
        if self.demo != demo {
            self.demo = demo
            plans = []
            fetched = nil
            error = nil
            regions = []
            filter = MarketFilter()
            results = []
        }
        if demo {
            install(Self.examples)
        } else if retryAt > now() {
            scheduleRetry()
        } else if fetched.map({ now().timeIntervalSince($0) >= 60 }) ?? true {
            refresh()
        }
    }

    func close() {
        visible = false
        task?.cancel()
        task = nil
        loading = false
        cooldown?.cancel()
        coolingDown = false
    }

    func clear() {
        close()
        plans = []
        results = []
        regions = []
        fetched = nil
        error = nil
        filter = MarketFilter()
    }

    func refresh() {
        guard visible, !demo, !loading else { return }
        guard now() >= retryAt else { scheduleRetry(); return }
        loading = true
        error = nil
        // The public endpoint allows ten calls per minute, independent of the monitor interval.
        retryAt = now().addingTimeInterval(7)
        task = Task { [weak self, api] in
            do {
                let items = try await api.plans()
                guard let self, !Task.isCancelled else { return }
                self.install(items)
            } catch {
                guard let self, !Task.isCancelled else { return }
                let issue = error as? CloudFailure ?? .network
                if case .rateLimited(let seconds) = issue {
                    self.retryAt = self.now().addingTimeInterval(Double(seconds))
                }
                switch issue {
                case _ where issue.requiresCredentials || issue == .forbidden: self.error = "平台暂时拒绝访问公开套餐。"
                default: self.error = issue.message
                }
            }
            self?.loading = false
            self?.scheduleRetry()
        }
    }

    private func scheduleRetry() {
        cooldown?.cancel()
        let wait = retryAt.timeIntervalSince(now())
        coolingDown = wait > 0
        guard coolingDown else { return }
        cooldown = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(wait)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.coolingDown = false
            // A tab switch may have cancelled the very first download.
            if self.visible && self.fetched == nil && self.error == nil { self.refresh() }
        }
    }

    private func install(_ items: [MarketPlan]) {
        plans = items
        regions = Set(items.map(\.region)).subtracting([""]).sorted()
        results = filter.apply(to: items)
        fetched = now()
    }

    private static let examples: [MarketPlan] = {
        let json = """
        [
          {"id":"00000000-0000-0000-0000-000000000001","name":"Tokyo Mini","machine_region":"JP","machine_name":"东京 · 01","owner_name":"Demo","machine_tags":["东京","CN2"],"cpu":1,"ram_mb":256,"disk_gb":5,"bandwidth_mbps":500,"monthly_traffic_gb":300,"price_monthly":0.5,"remaining":3,"sold_out":false},
          {"id":"00000000-0000-0000-0000-000000000002","name":"Seattle Plus","machine_region":"US","machine_name":"西雅图 · 02","owner_name":"Demo","cpu":2,"ram_mb":1024,"disk_gb":20,"bandwidth_mbps":1000,"monthly_traffic_gb":0,"price_monthly":1.25,"remaining":0,"sold_out":false},
          {"id":"00000000-0000-0000-0000-000000000003","name":"Osaka Lite","machine_region":"JP","machine_name":"大阪 · 03","owner_name":"Demo","cpu":1,"ram_mb":128,"disk_gb":2,"bandwidth_mbps":0,"monthly_traffic_gb":100,"price_monthly":0.3,"remaining":0,"sold_out":true}
        ]
        """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return (try? decoder.decode([MarketPlan].self, from: Data(json.utf8))) ?? []
    }()
}
