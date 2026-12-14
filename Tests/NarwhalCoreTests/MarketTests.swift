import XCTest
@testable import NarwhalCore
@testable import NarwhalMenu

private let sample = """
{"id":"00000000-0000-0000-0000-000000000001","name":"Mini","owner_name":"Cloud A",
"machine_region":"JP","machine_tags":["CN2"],"machine_vm_type":"podman","cpu":1,"ram_mb":256,
"disk_gb":2,"bandwidth_mbps":0,"monthly_traffic_gb":0,"price_monthly":0.3,
"remaining":0,"sold_out":false}
"""

private func mockPlans(_ entries: [String], total: Int? = nil) -> CloudAPI {
    CloudAPI { req in
        XCTAssertEqual(req.url?.absoluteString, "https://api.fuckip.me/api/v1/plans?sort=price_asc")
        XCTAssertEqual(req.httpMethod, "GET")
        XCTAssertNil(req.httpBody)
        XCTAssertNil(req.value(forHTTPHeaderField: "Authorization"))
        let json = """
        {"code":0,"data":{"plans":[\(entries.joined(separator: ","))],"total":\(total ?? entries.count)}}
        """
        return (Data(json.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}

final class MarketTests: XCTestCase {
    func testPublicPlansAndInclusiveFilters() async throws {
        let plans = try await mockPlans([sample]).plans()
        XCTAssertEqual(plans.first?.detailURL.absoluteString,
                       "https://dash.fuckip.me/deploy?plan_id=00000000-0000-0000-0000-000000000001")
        var filter = MarketFilter(keyword: "日本 cN2 CLOUD podman", region: "JP", budget: "0.30",
                                  cores: 1, ram: 256, disk: 2, bandwidth: 1000, traffic: 2000)
        XCTAssertEqual(filter.apply(to: plans).count, 1)
        filter.budget = ".29"
        XCTAssertTrue(filter.apply(to: plans).isEmpty)
        filter.budget = ""
        filter.cores = 2
        XCTAssertTrue(filter.apply(to: plans).isEmpty)
        filter.cores = 1
        filter.ram = 512
        XCTAssertTrue(filter.apply(to: plans).isEmpty)
        filter.ram = 256
        filter.region = "US"
        XCTAssertTrue(filter.apply(to: plans).isEmpty)
    }

    func testInvalidPriceDoesNotSilentlyRemoveLimit() async throws {
        let plans = try await mockPlans([sample]).plans()
        for bad in ["-1", "0.6usd", ".", "1.1.1", "0,5", "NaN"] {
            let query = MarketFilter(budget: bad)
            XCTAssertTrue(query.invalidBudget)
            XCTAssertTrue(query.apply(to: plans).isEmpty)
        }
    }

    func testSoldOutRamShortageAndPriceOrder() async throws {
        let other = sample.replacingOccurrences(of: "000001", with: "000002")
            .replacingOccurrences(of: "0.3,", with: "0.1,")
            .replacingOccurrences(of: "\"remaining\":0", with: "\"remaining\":2,\"ram_insufficient\":true")
        let plans = try await mockPlans([sample, other]).plans()
        var filter = MarketFilter()
        XCTAssertEqual(filter.apply(to: plans).map(\.id), [plans[0].id])
        filter.inStock = false
        XCTAssertEqual(filter.apply(to: plans).map(\.id), [plans[1].id, plans[0].id])
        filter.sort = .high
        XCTAssertEqual(filter.apply(to: plans).map(\.id), plans.map(\.id))
    }

    func testIncompleteOrDuplicateResultsRejected() async throws {
        for api in [mockPlans([sample], total: 2), mockPlans([sample, sample])] {
            do { _ = try await api.plans(); XCTFail("invalid response") }
            catch { XCTAssertEqual(error as? CloudFailure, .incomplete) }
        }
    }

    @MainActor func testDemoAndResetStayOffline() {
        let model = Monitor(api: CloudAPI { _ in XCTFail("unexpected request"); throw CloudFailure.network })
        model.demo()
        model.panelOpened()
        model.shopping = true
        XCTAssertEqual(model.market.results.count, 2)
        model.market.filter.inStock = false
        XCTAssertEqual(model.market.results.count, 3)
        model.market.filter.traffic = 500
        XCTAssertEqual(model.market.results.count, 1)
        model.market.filter = MarketFilter()
        model.market.refresh()
        XCTAssertFalse(model.market.loading)
        XCTAssertEqual(model.market.results.count, 2)
        model.disconnect()
        XCTAssertFalse(model.shopping)
        model.panelClosed()
    }

    @MainActor func testLoadsOnlyWhenVisibleAndCancelsOnClose() async {
        let model = Monitor(api: CloudAPI { _ in
            try await Task.sleep(for: .seconds(10))
            throw CloudFailure.network
        })
        model.shopping = true
        XCTAssertFalse(model.market.loading)
        model.panelOpened()
        XCTAssertTrue(model.market.loading)
        model.shopping = false
        XCTAssertFalse(model.market.loading)
        model.shopping = true
        XCTAssertTrue(model.market.coolingDown)
        model.panelClosed()
        XCTAssertFalse(model.market.loading)
        XCTAssertFalse(model.market.coolingDown)
        XCTAssertNil(model.market.fetched)
    }

    @MainActor func testCacheAgeAndFailedRefreshPreserveResults() async throws {
        actor Service {
            var count = 0
            func reply(_ request: URLRequest) throws -> (Data, URLResponse) {
                count += 1
                if count > 1 { throw CloudFailure.network }
                let json = """
                {"code":0,"data":{"plans":[\(sample)],"total":1}}
                """
                return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200,
                                                        httpVersion: nil, headerFields: nil)!)
            }
        }
        let service = Service()
        var clock = Date()
        let market = Market(api: CloudAPI { try await service.reply($0) }, now: { clock })
        market.open(demo: false)
        for _ in 0..<100 where market.loading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(market.results.count, 1)
        let original = market.fetched
        market.close()
        clock.addTimeInterval(59)
        market.open(demo: false)
        XCTAssertFalse(market.loading)
        market.close()
        clock.addTimeInterval(1)
        market.open(demo: false)
        XCTAssertTrue(market.loading)
        for _ in 0..<100 where market.loading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(market.error, CloudFailure.network.message)
        XCTAssertEqual(market.fetched, original)
        XCTAssertEqual(market.results.count, 1)
        market.close()
    }

    @MainActor func testPublicRateLimitIsSeparateFromInstanceMonitoring() async throws {
        let model = Monitor(api: CloudAPI { req in
            (Data(), HTTPURLResponse(url: req.url!, statusCode: 429, httpVersion: nil,
                                     headerFields: ["Retry-After": "90"])!)
        })
        model.panelOpened()
        model.shopping = true
        for _ in 0..<100 where model.market.loading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(model.market.coolingDown)
        XCTAssertEqual(model.market.error, CloudFailure.rateLimited(90).message)
        XCTAssertNil(model.failure)
        model.panelClosed()
    }
}
