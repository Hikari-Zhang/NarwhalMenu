import Foundation

public struct MarketPlan: Decodable, Identifiable, Sendable {
    public let id: UUID
    public let name: String
    public let machineRegion, machineName, ownerName, machineVmType: String?
    public let machineTags: [String]?
    public let cpu, ramMb, diskGb, bandwidthMbps, monthlyTrafficGb: Int
    public let priceMonthly: Decimal
    public let createdAt: Int?
    public let soldOut: Bool
    public let ramInsufficient: Bool?
    public let remaining: Int?

    public var detailURL: URL {
        URL(string: "https://dash.fuckip.me/deploy")!.appending(queryItems: [
            URLQueryItem(name: "plan_id", value: id.uuidString.lowercased())
        ])
    }

    public var region: String { machineRegion?.uppercased() ?? "" }
    // Public remaining == 0 can mean unlimited. The platform reports sold_out separately.
    public var available: Bool { !soldOut && ramInsufficient != true }
    public var regionName: String {
        Locale(identifier: "zh_CN").localizedString(forRegionCode: region) ?? region
    }
}
