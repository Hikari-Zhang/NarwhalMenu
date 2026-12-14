import Foundation
import Combine
import NarwhalCore

struct QuickCommand: Identifiable, Codable, Equatable {
    let id: UUID
    var name: String
    var line: String

    init(id: UUID = UUID(), name: String, line: String) {
        self.id = id
        self.name = name
        self.line = line
    }

    static func defaults(for vm: Instance) -> [Self] {
        let alpine = [vm.osName, vm.osImage].compactMap { $0 }.contains { $0.localizedCaseInsensitiveContains("alpine") }
        return [
            Self(name: "重启 Xray", line: alpine ? "rc-service xray restart" : "systemctl restart xray.service"),
            Self(name: "Xray 状态", line: alpine ? "rc-service xray status" : "systemctl --no-pager status xray.service"),
            Self(name: "运行时间", line: "uptime"),
            Self(name: "磁盘用量", line: "df -h"),
            Self(name: "内存用量", line: "free -m")
        ]
    }
}

@MainActor final class QuickCommands: ObservableObject {
    @Published private(set) var items: [QuickCommand]
    private let defaults: UserDefaults
    private let key: String
    let unreadable: Bool

    init(vm: Instance, demo: Bool, defaults: UserDefaults) {
        self.defaults = defaults
        let owner = demo ? "demo" : (vm.userId?.uuidString ?? "live")
        key = "commands.v1.\(owner).\(vm.id.uuidString)"
        if defaults.object(forKey: key) == nil {
            items = QuickCommand.defaults(for: vm)
            unreadable = false
        } else if let bytes = defaults.data(forKey: key),
                  let saved = try? JSONDecoder().decode([QuickCommand].self, from: bytes),
                  Set(saved.map(\.id)).count == saved.count {
            items = saved
            unreadable = false
        } else {
            items = []
            unreadable = true
        }
    }

    func problem(_ item: QuickCommand) -> String? {
        let title = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return "请填写名称。" }
        guard title.count <= 32, CommandSession.lineProblem(item.name) == nil else {
            return "名称最多 32 个字符，不能包含换行或控制字符。"
        }
        if items.contains(where: { $0.id != item.id && $0.name.localizedCaseInsensitiveCompare(title) == .orderedSame }) {
            return "这个名称已被使用，请换一个名称。"
        }
        if item.line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "请填写命令。" }
        return CommandSession.lineProblem(item.line)
    }

    @discardableResult func save(_ item: QuickCommand) -> Bool {
        guard problem(item) == nil else { return false }
        var normalized = item
        normalized.name = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
        var updated = items
        if let index = updated.firstIndex(where: { $0.id == item.id }) {
            updated[index] = normalized
        } else {
            updated.insert(normalized, at: 0)
        }
        return commit(updated)
    }

    @discardableResult func remove(_ id: UUID) -> Bool {
        commit(items.filter { $0.id != id })
    }

    @discardableResult func moveToFront(_ id: UUID) -> Bool {
        guard let item = items.first(where: { $0.id == id }) else { return false }
        return commit([item] + items.filter { $0.id != id })
    }

    private func commit(_ next: [QuickCommand]) -> Bool {
        guard !unreadable, let data = try? JSONEncoder().encode(next) else { return false }
        defaults.set(data, forKey: key)
        items = next
        return true
    }
}
