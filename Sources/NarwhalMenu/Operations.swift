import Foundation
import NarwhalCore

struct ActionFlow: Identifiable {
    enum Phase: Equatable {
        case loading, review, validating, sending, failed(String), resolve, unlock
    }
    let id = UUID()
    let kind: VMAction
    var vm: Instance
    var balance: Decimal?
    var phase: Phase = .loading

    func problem(at date: Date = .now) -> String? {
        switch kind {
        case .restart:
            guard vm.power == .running else { return "当前状态为「\(vm.power.label)」，仅运行中的实例可重启。" }
        case .renew:
            guard [.running, .stopped].contains(vm.power) else { return "当前状态为「\(vm.power.label)」，请在官网核对续费条件。" }
            guard let expiry = vm.expiry, let price = vm.priceMonthly, price >= 0, let balance else {
                return "未能核实到期时间、续费月价或可用余额，请到官网核对。"
            }
            if let limit = vm.hostExpiry, limit <= max(date, expiry) {
                return "已达到宿主机续期上限，无法继续续费。"
            }
            if balance < price { return "可用余额不足，请前往官网充值。" }
        }
        return nil
    }

    func unchanged(_ next: Instance) -> Bool {
        guard vm.id == next.id, vm.userId == next.userId, vm.name == next.name,
              vm.machineEntryHost == next.machineEntryHost, vm.region == next.region,
              vm.power == next.power else { return false }
        return kind == .restart || (vm.expiry == next.expiry && vm.hostExpiry == next.hostExpiry &&
                                     vm.priceMonthly == next.priceMonthly && vm.autoRenew == next.autoRenew)
    }
}

struct PendingAction: Codable {
    let vmID: UUID
    let owner: UUID?
    let kind: VMAction
    let previousExpiry: Date?
    let created: Date
    var accepted = false
    var sawRestart = false

    init(_ flow: ActionFlow) {
        vmID = flow.vm.id
        owner = flow.vm.userId
        kind = flow.kind
        previousExpiry = flow.vm.expiry
        created = .now
    }

    mutating func observe(_ vm: Instance) -> String? {
        guard vmID == vm.id, owner == vm.userId else { return nil }
        switch kind {
        case .renew:
            if let old = previousExpiry, let expiry = vm.expiry, expiry > old {
                return "已核实到期时间延至 " + expiry.formatted(date: .numeric, time: .standard)
            }
        case .restart:
            if vm.power == .restarting { sawRestart = true }
            if sawRestart && vm.power == .running { return "已观察到重启，实例已恢复运行。" }
        }
        return nil
    }

    var note: String {
        if !accepted { return "\(kind.label)结果未确认，请先到官网核对，切勿重复提交。" }
        if kind == .renew { return "平台已受理续费，等待到期时间更新。" }
        return sawRestart ? "重启中，等待恢复运行。" : "平台已受理重启，尚未观察到完整的重启过程。"
    }
}

// Write the lock before sending, so an interrupted POST cannot be silently repeated after launch.
struct OperationLog {
    var file: URL = URL.applicationSupportDirectory.appending(path: "NarwhalMenu/pending.json")

    func read() throws -> [UUID: PendingAction] {
        do { return try JSONDecoder().decode([UUID: PendingAction].self, from: Data(contentsOf: file)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [:] }
    }

    func save(_ pending: [UUID: PendingAction]) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(pending).write(to: file, options: .atomic)
    }
}

extension CloudFailure {
    var definitiveRejection: Bool {
        if requiresCredentials { return true }
        switch self {
        case .forbidden, .rateLimited, .business: return true
        case .server(let status): return [400, 404, 405, 422].contains(status)
        default: return false
        }
    }
}
