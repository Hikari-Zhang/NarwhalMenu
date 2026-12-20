import Foundation

public enum CloudFailure: Error, Equatable, Sendable {
    case authentication, forbidden, rateLimited(Int), network, malformed, incomplete, server(Int), business(Int)
    case keyFormat, authorizationMissing, keyRejected, qqgCredentials

    public var requiresCredentials: Bool {
        switch self {
        case .qqgCredentials, .authentication, .keyFormat, .authorizationMissing, .keyRejected: true
        default: false
        }
    }

    public var message: String {
        switch self {
        case .qqgCredentials: "请核对 QQG 注册邮箱或手机号及 API Token。"
        case .authentication: "平台未通过身份验证，请核对当前 API Key。"
        case .keyFormat: "密钥包含空格、隐藏符号或掩码，请复制完整的 API Key。"
        case .authorizationMissing: "平台提示缺少认证信息，请检查网络代理是否移除了认证头。"
        case .keyRejected: "平台明确拒绝了这把 API Key，请到官网核对当前密钥。"
        case .forbidden: "访问被拒绝，请检查账号权限。"
        case .rateLimited(let n): "平台限流，至少等待 \(n) 秒再刷新。"
        case .network: "无法连接服务商，请检查网络。"
        case .malformed: "数据格式与预期不符，未更新。"
        case .incomplete: "列表不完整，请稍后刷新。"
        case .server(let code): "服务器返回 HTTP \(code)，请稍后再试。"
        case .business(let code): "平台未能完成请求，错误码 \(code)。"
        }
    }
}

final class BlockRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private struct ResultCode: Decodable { let code: Int }

private struct AuthenticationReply: Decodable {
    let msg: String?

    // Only map known server messages. Never display or log an arbitrary response body.
    static func failure(_ data: Data) -> CloudFailure {
        let reply = try? JSONDecoder().decode(Self.self, from: data)
        switch reply?.msg?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "authorization required", "missing authorization header": return .authorizationMissing
        case "invalid api key", "api key invalid", "api key expired", "api key revoked": return .keyRejected
        default: return .authentication
        }
    }
}
private struct Payload<T: Decodable>: Decodable { let data: T }
private struct Page: Decodable { let page, total: Int; let vms: [Instance] }
private struct Profile: Decodable { let availableBalance: Decimal? }

public enum VMAction: String, Codable, Sendable {
    case renew, restart
    public var label: String { self == .renew ? "续费" : "重启" }
}

public typealias CloudAPI = NarwhalPlugin

public struct NarwhalPlugin: ProviderPlugin {
    public static let pluginID = "cloud.fuckip.narwhal"
    public static let builtIn: PluginManifest = {
        let file = "Plugins/narwhal.manifest.json"
        let url = Bundle.main.resourceURL?.appending(path: file)
        let source = url.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
            ?? Bundle.module.bundleURL.appending(path: file)
        guard let data = try? Data(contentsOf: source),
              let spec = try? JSONDecoder().decode(PluginManifest.self, from: data),
              spec.id == pluginID, spec.origins["api"] == "https://api.fuckip.me",
              spec.origins["website"] == "https://dash.fuckip.me" else {
            preconditionFailure("Missing or invalid built-in Narwhal manifest")
        }
        return spec
    }()
    public var manifest: PluginManifest { Self.builtIn }
    public var implemented: Set<String> {
        ["instances.read", "metrics.read", "traffic.read", "balance.read", "catalog.read",
         "instance.renew", "instance.restart", "console.connect", "console.send"]
    }

    private static func session(publicPlans: Bool) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = publicPlans ? 60 : 12
        config.timeoutIntervalForResource = publicPlans ? 180 : 25
        return URLSession(configuration: config, delegate: BlockRedirects(), delegateQueue: nil)
    }
    private static let accountSession = session(publicPlans: false)
    private static let planSession = session(publicPlans: true)
    typealias Load = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    private let load: Load
    public init() {
        load = { request in
            let session = request.url == Route.plans.url ? Self.planSession : Self.accountSession
            return try await session.data(for: request)
        }
    }
    init(load: @escaping Load) { self.load = load }

    private enum Route {
        case plans, instances(Int), profile, detail(UUID), action(UUID, VMAction)
        var url: URL {
            let origin = URL(string: "https://api.fuckip.me/api/v1")!
            switch self {
            case .plans:
                return origin.appending(path: "plans").appending(queryItems: [
                    .init(name: "sort", value: "price_asc")])
            case .instances(let page):
                return origin.appending(path: "vms").appending(queryItems: [
                    .init(name: "page", value: String(page)), .init(name: "page_size", value: "20")])
            case .profile: return origin.appending(path: "user/me")
            case .detail(let id): return origin.appending(path: "vms/" + id.uuidString.lowercased())
            case .action(let id, let operation): return Route.detail(id).url.appending(path: operation.rawValue)
            }
        }
    }

    private func request(_ route: Route, key: String?) async throws -> Data {
        try Task.checkCancellation()
        var request = URLRequest(url: route.url, cachePolicy: .reloadIgnoringLocalCacheData)
        if case .action = route { request.httpMethod = "POST" } else { request.httpMethod = "GET" }
        if case .plans = route {
            request.timeoutInterval = 60
        } else {
            guard let key, !key.isEmpty, key.utf8.allSatisfy({ (33...126).contains($0) }) else { throw CloudFailure.keyFormat }
            request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await load(request)
        guard let http = response as? HTTPURLResponse else { throw CloudFailure.network }
        switch http.statusCode {
        case 200: break
        case 401: throw AuthenticationReply.failure(bytes)
        case 403: throw CloudFailure.forbidden
        case 429:
            let seconds = Int(http.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 60
            throw CloudFailure.rateLimited(max(60, seconds))
        default: throw CloudFailure.server(http.statusCode)
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let result = try? decoder.decode(ResultCode.self, from: bytes) else { throw CloudFailure.malformed }
        if result.code == 10002 { throw AuthenticationReply.failure(bytes) }
        guard result.code == 0 else { throw CloudFailure.business(result.code) }
        return bytes
    }

    private func get<T: Decodable>(_ route: Route, key: String?) async throws -> T {
        let bytes = try await request(route, key: key)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let payload = try? decoder.decode(Payload<T>.self, from: bytes) else { throw CloudFailure.malformed }
        return payload.data
    }

    public func plans() async throws -> [MarketPlan] {
        struct Catalog: Decodable { let plans: [MarketPlan]; let total: Int }
        let result: Catalog = try await get(.plans, key: nil)
        try Task.checkCancellation()
        guard result.plans.count == result.total, Set(result.plans.map(\.id)).count == result.total
        else { throw CloudFailure.incomplete }
        return result.plans
    }

    public func detail(_ id: UUID, key: String) async throws -> Instance {
        let vm: Instance = try await get(.detail(id), key: key)
        guard vm.id == id else { throw CloudFailure.incomplete }
        return vm
    }

    public func inspect(_ id: UUID, for action: VMAction, key: String) async throws -> (Instance, Decimal?) {
        let vm = try await detail(id, key: key)
        guard action == .renew else { return (vm, nil) }
        let profile: Profile = try await get(.profile, key: key)
        return (vm, profile.availableBalance)
    }

    // The platform documents a bare POST, with no client-controlled price or time parameters.
    // Neither a missing response nor a failure may trigger automatic resubmission.
    public func submit(_ action: VMAction, id: UUID, key: String) async throws {
        _ = try await request(.action(id, action), key: key)
    }

    public func snapshot(key: String, includeBalance: Bool = true) async throws -> Snapshot {
        var rows = [Instance](), ids = Set<UUID>(), total: Int?
        var page = 1
        while true {
            let result: Page = try await get(.instances(page), key: key)
            if total == nil { total = result.total }
            guard result.total == total, result.page == page, result.total >= 0 else { throw CloudFailure.incomplete }
            for vm in result.vms {
                guard ids.insert(vm.id).inserted else { throw CloudFailure.incomplete }
                rows.append(vm)
            }
            if rows.count == result.total { break }
            guard !result.vms.isEmpty, rows.count < result.total else { throw CloudFailure.incomplete }
            page += 1
        }
        try Task.checkCancellation()
        guard includeBalance else { return Snapshot(instances: rows, balance: nil) }
        let balance: Decimal?
        do {
            let profile: Profile = try await get(.profile, key: key)
            balance = profile.availableBalance
        } catch let failure as CloudFailure {
            if failure.requiresCredentials { throw failure }
            if case .rateLimited = failure { throw failure }
            balance = nil
        } catch { balance = nil }
        try Task.checkCancellation()
        return Snapshot(instances: rows, balance: balance)
    }
}

extension NarwhalPlugin {
    public func consoleEndpoint(_ vmID: UUID, key: String) throws -> URL {
        guard !key.isEmpty, key.utf8.allSatisfy({ (33...126).contains($0) }),
              let encoded = key.addingPercentEncoding(withAllowedCharacters: .alphanumerics),
              let url = URL(string: "wss://api.fuckip.me/api/v1/vms/\(vmID.uuidString.lowercased())/console?token=\(encoded)&cols=80&rows=24")
        else { throw CloudFailure.authentication }
        return url
    }

    public func normalizeKey(_ input: String) throws -> String {
        let padding = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{feff}\u{200b}"))
        var proposed = input.trimmingCharacters(in: padding)
        guard !proposed.isEmpty else { throw CloudFailure.keyFormat }
        // Accept a single copied Bearer header, but never forward extra header lines.
        if let prefix = proposed.prefixMatch(of: #/(?i)(?:authorization:[ \t]*)?bearer[ \t]+/#) {
            proposed = String(proposed[prefix.range.upperBound...]).trimmingCharacters(in: padding)
        }
        if proposed.count >= 2, let first = proposed.first, first == proposed.last, first == "\"" || first == "'" {
            proposed = String(proposed.dropFirst().dropLast()).trimmingCharacters(in: padding)
        }
        guard !proposed.isEmpty, !proposed.contains("***"), !proposed.contains("..."),
              proposed.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw CloudFailure.keyFormat
        }
        return proposed
    }
}
