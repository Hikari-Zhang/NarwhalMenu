import Foundation

public enum CloudFailure: Error, Equatable, Sendable {
    case authentication, forbidden, rateLimited(Int), network, malformed, incomplete, server(Int), business(Int)
    public var message: String {
        switch self {
        case .authentication: "授权失效，请在设置中检查 API Key。"
        case .forbidden: "访问被拒绝，请检查账号权限。"
        case .rateLimited(let n): "平台限流，至少等待 \(n) 秒再刷新。"
        case .network: "无法连接独角鲸云，请检查网络。"
        case .malformed: "数据格式与预期不符，未更新。"
        case .incomplete: "列表不完整，请稍后刷新。"
        case .server(let code): "服务器返回 HTTP \(code)，请稍后再试。"
        case .business(let code): "平台未能完成请求，错误码 \(code)。"
        }
    }
}

private final class BlockRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private struct ResultCode: Decodable { let code: Int }
private struct Payload<T: Decodable>: Decodable { let data: T }
private struct Page: Decodable { let page, total: Int; let vms: [Instance] }
private struct Profile: Decodable { let availableBalance: Decimal? }

public enum VMAction: String, Codable, Sendable {
    case renew, restart
    public var label: String { self == .renew ? "续费" : "重启" }
}

public struct CloudAPI: Sendable {
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 25
        return URLSession(configuration: config, delegate: BlockRedirects(), delegateQueue: nil)
    }()
    typealias Load = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    private let load: Load
    public init() { load = { try await Self.session.data(for: $0) } }
    init(load: @escaping Load) { self.load = load }

    private enum Route {
        case instances(Int), profile, detail(UUID), action(UUID, VMAction)
        var url: URL {
            let origin = URL(string: "https://api.fuckip.me/api/v1")!
            switch self {
            case .instances(let page):
                return origin.appending(path: "vms").appending(queryItems: [
                    .init(name: "page", value: String(page)), .init(name: "page_size", value: "20")])
            case .profile: return origin.appending(path: "user/me")
            case .detail(let id): return origin.appending(path: "vms/" + id.uuidString.lowercased())
            case .action(let id, let operation): return Route.detail(id).url.appending(path: operation.rawValue)
            }
        }
    }

    private func request(_ route: Route, key: String) async throws -> Data {
        guard !key.isEmpty, key.utf8.allSatisfy({ (33...126).contains($0) }) else { throw CloudFailure.authentication }
        try Task.checkCancellation()
        var request = URLRequest(url: route.url, cachePolicy: .reloadIgnoringLocalCacheData)
        if case .action = route { request.httpMethod = "POST" } else { request.httpMethod = "GET" }
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await load(request)
        guard let http = response as? HTTPURLResponse else { throw CloudFailure.network }
        switch http.statusCode {
        case 200: break
        case 401: throw CloudFailure.authentication
        case 403: throw CloudFailure.forbidden
        case 429:
            let seconds = Int(http.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 60
            throw CloudFailure.rateLimited(max(60, seconds))
        default: throw CloudFailure.server(http.statusCode)
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let result = try? decoder.decode(ResultCode.self, from: bytes) else { throw CloudFailure.malformed }
        if result.code == 10002 { throw CloudFailure.authentication }
        guard result.code == 0 else { throw CloudFailure.business(result.code) }
        return bytes
    }

    private func get<T: Decodable>(_ route: Route, key: String) async throws -> T {
        let bytes = try await request(route, key: key)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let payload = try? decoder.decode(Payload<T>.self, from: bytes) else { throw CloudFailure.malformed }
        return payload.data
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

    public func snapshot(key: String) async throws -> Snapshot {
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
        let balance: Decimal?
        do {
            let profile: Profile = try await get(.profile, key: key)
            balance = profile.availableBalance
        } catch let failure as CloudFailure {
            switch failure {
            case .authentication, .rateLimited: throw failure
            default: balance = nil
            }
        } catch { balance = nil }
        try Task.checkCancellation()
        return Snapshot(instances: rows, balance: balance)
    }
}
