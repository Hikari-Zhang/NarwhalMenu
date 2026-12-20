import Foundation

// Only the executable registers native providers. A manifest cannot select code or redirect credentials.
public protocol ProviderPlugin: Sendable {
    var manifest: PluginManifest { get }
    var implemented: Set<String> { get }
    func normalizeKey(_ input: String) throws -> String
    func snapshot(key: String, includeBalance: Bool) async throws -> Snapshot
    func monitor(key: String, metrics: Bool, traffic: Bool, session: MonitoringSession) async throws -> Snapshot
    func consoleEndpoint(_ id: UUID, key: String) throws -> URL
    func detail(_ id: UUID, key: String) async throws -> Instance
    func inspect(_ id: UUID, for action: VMAction, key: String) async throws -> (Instance, Decimal?)
    func submit(_ action: VMAction, id: UUID, key: String) async throws
    func plans() async throws -> [MarketPlan]
}

// Monitoring-only providers opt in to the other operations explicitly.
public extension ProviderPlugin {
    func monitor(key: String, metrics: Bool, traffic: Bool, session: MonitoringSession) async throws -> Snapshot {
        try await snapshot(key: key, includeBalance: false)
    }
    func consoleEndpoint(_ id: UUID, key: String) throws -> URL { throw CloudFailure.forbidden }
    func detail(_ id: UUID, key: String) async throws -> Instance { throw CloudFailure.forbidden }
    func inspect(_ id: UUID, for action: VMAction, key: String) async throws -> (Instance, Decimal?) { throw CloudFailure.forbidden }
    func submit(_ action: VMAction, id: UUID, key: String) async throws { throw CloudFailure.forbidden }
    func plans() async throws -> [MarketPlan] { throw CloudFailure.forbidden }
}

public struct PluginManifest: Decodable, Sendable {
    public struct Capability: Decodable, Identifiable, Sendable {
        public let id, title, scope: String
        public let requires: [String]?
        public let initial, anonymous: Bool?
        enum CodingKeys: String, CodingKey { case id, title, scope, requires, initial = "default", anonymous }
    }
    public struct Tab: Decodable, Sendable {
        public let id, title, view, scope: String
        public let requires: [String]
        public let defaultVisible: Bool
    }
    public struct UI: Decodable, Sendable {
        public let tabs: [Tab]
        public let actions: [String]
    }
    public let id, displayName, version, runtime, kind: String
    public let hostApi, schemaVersion: Int
    public let platforms: [String]
    public let capabilities: [Capability]
    public let ui: UI
    public let origins: [String: String]
    public var website: URL? {
        guard let value = origins["website"], let url = URL(string: value),
              url.scheme == "https", url.host != nil, url.user == nil, url.password == nil else { return nil }
        return url
    }
    public enum Issue: Error { case invalidManifest, duplicatePlugin }

    public func resolved(_ allowed: Set<String>) -> Set<String> {
        var result = Set<String>()
        for _ in capabilities {
            let count = result.count
            for c in capabilities where allowed.contains(c.id) && Set(c.requires ?? []).isSubset(of: result) {
                result.insert(c.id)
            }
            if result.count == count { break }
        }
        return result
    }

    public func validate(implemented: Set<String>) throws {
        let keys = Set(capabilities.map(\.id))
        guard hostApi == 1, schemaVersion == 1, platforms.contains("macos"), runtime == "builtin",
              kind == "provider", !id.isEmpty, !id.contains("/"), !displayName.isEmpty,
              keys.count == capabilities.count, keys.contains("instances.read"), keys.isSubset(of: implemented),
              resolved(keys) == keys, Set(ui.actions).isSubset(of: keys),
              Set(ui.tabs.map(\.id)).count == ui.tabs.count else { throw Issue.invalidManifest }
        for tab in ui.tabs {
            guard !tab.id.isEmpty, !tab.id.contains("/"), !tab.title.isEmpty, tab.title != "我的 VPS",
                  id != "saved", Set(tab.requires).isSubset(of: keys) else { throw Issue.invalidManifest }
            if tab.view == "catalog" {
                guard id == NarwhalPlugin.pluginID, tab.scope == "plugin", tab.requires == ["catalog.read"],
                      capabilities.contains(where: { $0.id == "catalog.read" && $0.scope == "plugin" && $0.anonymous == true })
                else { throw Issue.invalidManifest }
            } else {
                guard tab.scope == "connection", tab.requires == ["instances.read"],
                      (PluginOptions.filters + ["instances"]).contains(tab.view) else { throw Issue.invalidManifest }
            }
        }
    }

    public func defaults(legacy: Bool) -> Set<String> {
        resolved(Set(capabilities.filter { $0.id == "instances.read" || $0.initial == true ||
            (legacy && PluginOptions.legacy.contains($0.id)) }.map(\.id)))
    }
}

public struct PluginRegistry {
    private var providers: [String: any ProviderPlugin] = [:]
    public init() {}
    public mutating func register(_ provider: any ProviderPlugin) throws {
        let spec = provider.manifest
        try spec.validate(implemented: provider.implemented)
        guard providers[spec.id] == nil else { throw PluginManifest.Issue.duplicatePlugin }
        providers[spec.id] = provider
    }
    public subscript(id: String) -> (any ProviderPlugin)? { providers[id] }
    public var manifests: [PluginManifest] { providers.values.map(\.manifest).sorted { $0.id < $1.id } }
}

public struct PanelTab: Identifiable, Equatable, Codable, Sendable {
    public let id, title, view: String
    public var hidden: Bool
    public static let home = PanelTab(id: "home", title: "我的 VPS", view: "instances", hidden: false)
    public var custom: Bool { id.hasPrefix("saved/") }
    public var owner: String? { custom || id == Self.home.id ? nil : id.components(separatedBy: "/").first }
    public var catalog: Bool { view == "catalog" }
    public func matches(_ vm: Instance, now: Date) -> Bool {
        switch view {
        case "due": return vm.expiry.map { $0 >= now && $0 <= now.addingTimeInterval(604800) } ?? false
        case "running": return vm.power == .running
        case "stopped": return vm.power == .stopped
        default: return true
        }
    }
}

public struct PluginOptions: Codable, Equatable, Sendable {
    static let legacy: Set<String> = ["balance.read", "instance.renew", "instance.restart", "console.connect", "console.send"]
    public static let writes: Set<String> = legacy.subtracting(["balance.read"])
    public static let filters = ["due", "running", "stopped"]
    public var enabled = true
    public var disabledProviders: Set<String>?
    private var collapsedAccounts: Set<String>?

    public func isCollapsed(_ id: UUID?) -> Bool {
        collapsedAccounts?.contains(id?.uuidString ?? "primary") == true
    }
    public mutating func toggleGroup(_ id: UUID?) {
        var groups = collapsedAccounts ?? []
        let key = id?.uuidString ?? "primary"
        if !groups.insert(key).inserted { groups.remove(key) }
        collapsedAccounts = groups.isEmpty ? nil : groups
    }
    public private(set) var grants: Set<String>
    public var tabs: [PanelTab] = []
    public var hiddenFields = Set<String>()

    public init(_ spec: PluginManifest, legacy: Bool) {
        grants = spec.defaults(legacy: legacy)
        for t in spec.ui.tabs where t.defaultVisible { add(t, in: spec) }
    }
    public func allows(_ id: String) -> Bool { enabled && grants.contains(id) }
    public mutating func set(_ id: String, _ on: Bool, in spec: PluginManifest) {
        guard id != "instances.read" else { return }
        if on { grants.insert(id) } else { grants.remove(id) }
        grants = spec.resolved(grants)
    }
    public mutating func monitorOnly() { grants.subtract(Self.writes) }
    public mutating func resetConnection(_ spec: PluginManifest) {
        let global = Set(spec.capabilities.filter { $0.scope == "plugin" }.map(\.id))
        grants = spec.defaults(legacy: false).subtracting(global).union(grants.intersection(global))
    }
    public mutating func addFilter(_ title: String, view: String, in spec: PluginManifest) -> Bool {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.filters.contains(view), !name.isEmpty, name.count <= 16, name != PanelTab.home.title,
              !tabs.contains(where: { $0.title == name }), !spec.ui.tabs.contains(where: { $0.title == name })
        else { return false }
        tabs.append(PanelTab(id: "saved/" + UUID().uuidString, title: name, view: view, hidden: false))
        return true
    }
    public mutating func add(_ tab: PluginManifest.Tab, in spec: PluginManifest) {
        let id = spec.id + "/" + tab.id
        if !tabs.contains(where: { $0.id == id }) {
            tabs.append(PanelTab(id: id, title: tab.title, view: tab.view, hidden: false))
        }
    }
    public mutating func normalize(_ spec: PluginManifest, providers: [PluginManifest] = []) {
        grants = spec.resolved(grants.union(["instances.read"]))
        var seen = Set<String>()
        tabs = tabs.compactMap { t in
            guard seen.insert(t.id).inserted else { return nil }
            if t.custom {
                return Self.filters.contains(t.view) && !t.title.isEmpty && t.title.count <= 16 && t.title != PanelTab.home.title ? t : nil
            }
            guard let owner = ([spec] + providers).first(where: { $0.id == t.owner }),
                  let def = owner.ui.tabs.first(where: { owner.id + "/" + $0.id == t.id }) else { return nil }
            return PanelTab(id: t.id, title: def.title, view: def.view, hidden: t.hidden)
        }
    }
    public func visible(_ spec: PluginManifest, connected: Set<String> = []) -> [PanelTab] {
        [.home] + tabs.filter { t in
            guard !t.hidden else { return false }
            if t.custom { return true }
            if !t.catalog { return t.owner.map(connected.contains) ?? false }
            return enabled && spec.ui.tabs.contains { spec.id + "/" + $0.id == t.id && $0.requires.allSatisfy(allows) }
        }
    }
}
