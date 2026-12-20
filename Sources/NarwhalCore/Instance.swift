import Foundation

public enum Power: String, Sendable {
    case running, stopped, creating, starting, stopping, restarting, reinstalling, error, unknown
    public var label: String {
        switch self {
        case .running: "运行中"
        case .stopped: "已停止"
        case .creating: "创建中"
        case .starting: "启动中"
        case .stopping: "停止中"
        case .restarting: "重启中"
        case .reinstalling: "重装中"
        case .error: "异常"
        case .unknown: "未知"
        }
    }
}

// Intentionally decode only fields used in the UI. Never retain VM credentials.
public struct Instance: Decodable, Identifiable, Sendable {
    // Do not decode native adapter metadata from the Narwhal response.
    private enum CodingKeys: String, CodingKey {
        case id, remark, machineName, machineRegion, machineEntryHost, status, osName, osImage
        case cpu, ramMb, diskGb, bandwidthMbps, ramUsedMb, cpuPct, monthlyTrafficGb
        case monthlyTrafficIn, monthlyTrafficOut, expiresAt, machineExpiresAt, userId, priceMonthly, autoRenew
    }
    public let id: UUID
    public internal(set) var externalID: String?
    public internal(set) var renewalPrice: String?
    public internal(set) var trafficUsedGB: Double?
    public internal(set) var cpuSample, memorySample: Date?
    public internal(set) var monitorNotice: String?
    public var displayID: String { externalID ?? id.uuidString.lowercased() }
    public let remark, machineName, machineRegion, machineEntryHost, status, osName, osImage: String?
    public let cpu, ramMb, diskGb, bandwidthMbps: Int?
    public private(set) var ramUsedMb: Int?
    public private(set) var cpuPct, monthlyTrafficGb, monthlyTrafficIn, monthlyTrafficOut: Double?
    public func limited(to options: PluginOptions) -> Self {
        var row = self
        if !options.allows("metrics.read") { row.ramUsedMb = nil; row.cpuPct = nil; row.cpuSample = nil; row.memorySample = nil }
        if !options.allows("traffic.read") {
            row.trafficUsedGB = nil
            row.monthlyTrafficGb = nil
            row.monthlyTrafficIn = nil
            row.monthlyTrafficOut = nil
        }
        return row
    }
    public let expiresAt, machineExpiresAt: Double?
    public let userId: UUID?
    public let priceMonthly: Decimal?
    public let autoRenew: Bool?
    public var shortID: String { externalID ?? String(id.uuidString.prefix(8)).lowercased() }
    public var name: String {
        for part in [remark, machineName, machineEntryHost] {
            if let s = part?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty { return s }
        }
        return "VPS " + shortID
    }
    public var region: String { (machineRegion ?? "").uppercased() }
    public var power: Power { Power(rawValue: status?.lowercased() ?? "") ?? .unknown }
    public var memoryPercent: Double? {
        guard let used = ramUsedMb, let limit = ramMb, used >= 0, limit > 0 else { return nil }
        return Double(used) / Double(limit) * 100
    }
    // The API doesn't specify monthly counter units. Allow explicit calibration.
    public func trafficGB(divisor: Double) -> Double? {
        if let trafficUsedGB { return trafficUsedGB }
        guard let rx = monthlyTrafficIn, let tx = monthlyTrafficOut, rx >= 0, tx >= 0, divisor > 0 else { return nil }
        return (rx + tx) / divisor
    }
    public var expiry: Date? { Self.date(expiresAt) }
    public var hostExpiry: Date? { Self.date(machineExpiresAt) }
    private static func date(_ timestamp: Double?) -> Date? {
        guard let t = timestamp, t > 0 else { return nil }
        let seconds = t >= 1e12 ? t / 1000 : t
        guard seconds < 253402300800 else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }
    public func due(_ now: Date) -> Bool {
        expiry.map { $0.timeIntervalSince(now) <= 72 * 3600 } ?? false
    }
    public func priority(_ now: Date) -> Int {
        if power == .error { return 0 }
        if power == .stopped { return 1 }
        if due(now) { return 2 }
        return 3
    }
    public func matches(_ text: String) -> Bool {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty || [name, machineName ?? "", region, displayID, machineEntryHost ?? ""]
            .contains { $0.localizedCaseInsensitiveContains(query) }
    }
}

public struct Snapshot: Sendable {
    public let instances: [Instance]
    public let balance: Decimal?
    public let fetched: Date
    public func limited(to options: PluginOptions) -> Self {
        Snapshot(instances: instances.map { $0.limited(to: options) },
                 balance: options.allows("balance.read") ? balance : nil, fetched: fetched)
    }
    public init(instances: [Instance], balance: Decimal?, fetched: Date = .now) {
        self.instances = instances
        self.balance = balance
        self.fetched = fetched
    }
}

public enum TrafficScale: String, CaseIterable, Identifiable {
    case binary = "字节 ÷ 1024³", decimal = "字节 ÷ 1000³", gigabytes = "直接使用 GB"
    public var id: String { rawValue }
    public var divisor: Double {
        switch self {
        case .binary: 1_073_741_824
        case .decimal: 1_000_000_000
        case .gigabytes: 1
        }
    }
}
