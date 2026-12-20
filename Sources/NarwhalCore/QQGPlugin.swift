import Foundation
import CryptoKit

// Owned by one read-only connection. Never persist a session or share it across accounts.
public actor MonitoringSession {
    private var cached: (SHA256.Digest, String, Date)?
    public init() {}
    fileprivate func token(for digest: SHA256.Digest) -> String? {
        guard let cached, cached.0 == digest, cached.2 > Date() else { return nil }
        return cached.1
    }
    fileprivate func save(_ token: String?, for digest: SHA256.Digest) {
        cached = token.map { (digest, $0, Date().addingTimeInterval(1200)) }
    }
}

public struct QQGPlugin: ProviderPlugin {
    public static let pluginID = "net.qqg.cloud"
    public static let builtIn: PluginManifest = {
        let file = "Plugins/qqg.manifest.json"
        let url = Bundle.main.resourceURL?.appending(path: file)
        let source = url.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
            ?? Bundle.module.bundleURL.appending(path: file)
        guard let data = try? Data(contentsOf: source),
              let spec = try? JSONDecoder().decode(PluginManifest.self, from: data),
              spec.id == pluginID, spec.origins["api"] == "https://www.qqg.net",
              spec.origins["website"] == "https://www.qqg.net/productList.htm" else {
            preconditionFailure("Missing or invalid QQG manifest")
        }
        return spec
    }()
    public var manifest: PluginManifest { Self.builtIn }
    public let implemented: Set<String> = ["instances.read", "traffic.read", "metrics.read"]
    private static let client: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 25
        config.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: config, delegate: BlockRedirects(), delegateQueue: nil)
    }()
    private let load: NarwhalPlugin.Load
    public init() { load = { try await Self.client.data(for: $0) } }
    init(load: @escaping NarwhalPlugin.Load) { self.load = load }

    public static func credential(username: String, token: String) throws -> String {
        let name = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.contains(where: { $0.isWhitespace || $0.isNewline }),
              !secret.isEmpty, secret.utf8.allSatisfy({ (33...126).contains($0) }),
              name.utf16.count + secret.utf16.count < 1280 else { throw CloudFailure.qqgCredentials }
        return name + "\n" + secret
    }
    public func normalizeKey(_ input: String) throws -> String {
        let parts = input.components(separatedBy: "\n")
        guard parts.count == 2 else { throw CloudFailure.qqgCredentials }
        return try Self.credential(username: parts[0], token: parts[1])
    }

    private typealias Object = [String: Any]
    private static func text(_ raw: Any?) -> String? {
        guard let s = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        return s
    }
    private static func number(_ raw: Any?) -> Double? {
        guard let raw, !(raw is NSNull), CFGetTypeID(raw as CFTypeRef) != CFBooleanGetTypeID(),
              let n = Double(String(describing: raw)), n.isFinite, n >= 0 else { return nil }
        return n
    }
    private static func integer(_ raw: Any?) -> Int? { number(raw).flatMap { Int(exactly: $0) } }

    private func request(_ path: String, jwt: String? = nil, credentials: [String]? = nil) async throws -> Object {
        try Task.checkCancellation()
        var req = URLRequest(url: URL(string: "https://www.qqg.net" + path)!)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let credentials {
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONEncoder().encode(["username": credentials[0], "password": credentials[1]])
        } else if let jwt {
            req.setValue("Bearer " + jwt, forHTTPHeaderField: "Authorization")
        }
        let (data, response) = try await load(req)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw CloudFailure.network }
        let root = (try? JSONSerialization.jsonObject(with: data)) as? Object
        let status = http.statusCode == 200 ? Self.integer(root?["status"]) : http.statusCode
        switch status {
        case nil: throw CloudFailure.malformed
        case 401: throw CloudFailure.qqgCredentials
        case 403: throw CloudFailure.forbidden
        case 429:
            let wait = Int(http.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 60
            throw CloudFailure.rateLimited(max(60, min(wait, 86400)))
        case 200:
            guard let payload = root?["data"] as? Object else { throw CloudFailure.malformed }
            return payload
        case 400 where credentials != nil: throw CloudFailure.qqgCredentials
        case let code?: throw http.statusCode == 200 ? CloudFailure.business(code) : CloudFailure.server(code)
        }
    }

    public func snapshot(key: String, includeBalance: Bool) async throws -> Snapshot {
        try await monitor(key: key, metrics: true, traffic: true, session: MonitoringSession())
    }
    public func monitor(key: String, metrics: Bool, traffic: Bool, session: MonitoringSession) async throws -> Snapshot {
        let normalized = try normalizeKey(key)
        let digest = SHA256.hash(data: Data(normalized.utf8))
        if let token = await session.token(for: digest) {
            do { return try await fetch(token, metrics: metrics, traffic: traffic) }
            catch CloudFailure.qqgCredentials { await session.save(nil, for: digest) }
        }
        let auth = try await request("/api/v1/auth", credentials: normalized.components(separatedBy: "\n"))
        guard let jwt = Self.text(auth["jwt"]), jwt.utf8.allSatisfy({ (33...126).contains($0) })
        else { throw CloudFailure.malformed }
        let result = try await fetch(jwt, metrics: metrics, traffic: traffic)
        try Task.checkCancellation()
        await session.save(jwt, for: digest)
        return result
    }

    private func fetch(_ jwt: String, metrics: Bool, traffic: Bool) async throws -> Snapshot {
        var hosts: [(Int, Object)] = [], ids = Set<Int>(), page = 1, total: Int?
        while true {
            let data = try await request("/console/v1/host?page=\(page)&limit=20", jwt: jwt)
            guard let list = data["list"] as? [Object], let count = Self.integer(data["count"]),
                  total == nil || total == count else { throw CloudFailure.incomplete }
            total = count
            for host in list {
                guard let id = Self.integer(host["id"]), id > 0, id <= Int(UInt32.max), ids.insert(id).inserted
                else { throw CloudFailure.incomplete }
                hosts.append((id, host))
            }
            if hosts.count == count { break }
            guard !list.isEmpty, hosts.count < count else { throw CloudFailure.incomplete }
            page += 1
        }
        var instances = [Instance]()
        for (id, host) in hosts {
            try Task.checkCancellation()
            let active = Self.text(host["status"])?.lowercased() == "active"
            let cloud = Self.text(host["module"]) == "mf_cloud"
            let base = "/console/v1/mf_cloud/\(id)/"
            async let part = optional(base + "part", jwt, active && cloud)
            async let flow = optional(base + "flow", jwt, active && cloud && traffic)
            async let cpu = optional(base + "chart?type=cpu", jwt, active && cloud && metrics)
            async let memory = optional(base + "chart?type=memory", jwt, active && cloud && metrics)
            let row = try await Self.instance(id, host, part, flow, cpu, memory, cloud)
            instances.append(row)
        }
        return Snapshot(instances: instances, balance: nil)
    }

    // A missing chart must not hide the instance. Auth and rate limits apply to the entire account.
    private func optional(_ path: String, _ jwt: String, _ enabled: Bool) async throws -> Object? {
        guard enabled else { return [:] }
        do { return try await request(path, jwt: jwt) }
        catch let error as CloudFailure {
            switch error {
            case .qqgCredentials, .forbidden, .rateLimited: throw error
            default: return nil
            }
        } catch { try Task.checkCancellation(); return nil }
    }

    private static func latest(_ chart: Object?, memory: Bool) -> (date: Date, value: Double, total: Double)? {
        let rows = chart?["list"] as? [Object] ?? []
        var best: (date: Date, value: Double, total: Double)?
        let ceiling = Date().timeIntervalSince1970 + 60
        for row in rows {
            guard let t = number(row["time"]), t > (best?.date.timeIntervalSince1970 ?? 0), t <= ceiling,
                  let value = number(row[memory ? "used" : "value"]) else { continue }
            let total = memory ? number(row["total"]) ?? 0 : 100
            guard total > 0, value <= total else { continue }
            best = (Date(timeIntervalSince1970: t), value, total)
        }
        return best
    }

    private static func instance(_ id: Int, _ host: Object, _ part: Object?, _ flow: Object?,
                                 _ cpu: Object?, _ memory: Object?, _ cloud: Bool) -> Instance {
        let state = text(host["status"])?.lowercased()
        let power: Power = switch state {
        case "pending": .creating
        case "suspended": .stopped
        case "active": switch text(part?["power_status"]) {
            case "on": .running
            case "off", "suspend": .stopped
            case "fault": .error
            case "pending": .creating
            default: .unknown
            }
        default: .unknown
        }
        let c = latest(cpu, memory: false), m = latest(memory, memory: true)
        func mb(_ bytes: Double) -> Int? { Int(exactly: (bytes / 1048576).rounded()) }
        let ip = text(part?["ip"])
        // Stable internal identity. Only the original numeric ID is displayed or used in QQG URLs.
        let uuid = UUID(uuidString: String(format: "71716700-0000-4000-8000-%012llx", Int64(id)))!
        var vm = Instance(id: uuid, remark: text(host["notes"]) ?? ip, machineName: text(host["product_name"]),
                          machineRegion: text((part?["data_center"] as? Object)?["iso"]), machineEntryHost: ip,
                          status: power.rawValue, osName: text((part?["image"] as? Object)?["name"]), osImage: nil,
                          cpu: nil, ramMb: m.flatMap { mb($0.total) }, diskGb: nil, bandwidthMbps: nil,
                          ramUsedMb: m.flatMap { mb($0.value) }, cpuPct: c?.value,
                          monthlyTrafficGb: number(flow?["total_num"]), monthlyTrafficIn: nil, monthlyTrafficOut: nil,
                          expiresAt: number(host["due_time"]), machineExpiresAt: nil, userId: nil, priceMonthly: nil, autoRenew: nil)
        vm.externalID = String(id)
        vm.trafficUsedGB = number(flow?["used_num"])
        vm.cpuSample = c?.date
        vm.memorySample = m?.date
        if let amount = number(host["renew_amount"]) {
            let cycle = text(host["billing_cycle"])
            vm.renewalPrice = String(format: "$%.2f", amount) + (cycle.map { "/" + $0 } ?? "")
        }
        if !cloud { vm.monitorNotice = "此产品仅提供基础信息" }
        else if [part, flow, cpu, memory].contains(where: { $0 == nil }) { vm.monitorNotice = "部分监控数据暂不可用" }
        return vm
    }
}
