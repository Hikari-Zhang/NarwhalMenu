import SwiftUI
import NarwhalCore

struct MarketTimestamp: View {
    @ObservedObject var market: Market
    var body: some View {
        if let fetched = market.fetched {
            Image(systemName: "clock")
            Text("套餐更新于 " + fetched.formatted(date: Calendar.current.isDateInToday(fetched) ? .omitted : .numeric,
                                                 time: .standard)).monospacedDigit()
        } else {
            Label("公开套餐", systemImage: "globe")
        }
    }
}

struct MarketPage: View {
    @ObservedObject var market: Market
    let demo: Bool

    var body: some View {
        VStack(spacing: 0) {
            filters
            HStack(spacing: 8) {
                if market.loading { ProgressView().controlSize(.small) }
                if market.fetched != nil {
                    Text("\(market.results.count) 个套餐").monospacedDigit().fontWeight(.medium)
                } else {
                    Text(market.loading ? "正在获取套餐…" : "公开套餐")
                }
                Spacer()
                Picker("排序", selection: $market.filter.sort) {
                    ForEach(MarketFilter.Sort.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.labelsHidden().fixedSize().controlSize(.small)
                if !demo {
                    IconButton(symbol: "arrow.clockwise", title: market.coolingDown ? "请稍后刷新" : "刷新套餐") {
                        market.refresh()
                    }.keyboardShortcut("r").disabled(market.loading || market.coolingDown)
                }
            }.font(.system(size: 12)).foregroundStyle(.secondary)
                .padding(.leading, 5).frame(height: 36)
            if let error = market.error {
                HStack {
                    Image(systemName: "exclamationmark.triangle")
                    Text(error + (market.fetched == nil ? "" : " 仍显示上次结果。"))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("重试") { market.refresh() }.disabled(market.coolingDown).controlSize(.small)
                }.font(.caption).padding(8).background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                    .padding(.bottom, 6)
            }
            if market.filter.invalidBudget {
                message("请输入有效的美元月价，例如 0.50。")
            } else if market.fetched == nil {
                message(market.loading ? "首次加载可能需要一点时间" : market.error == nil ? "稍后自动加载…" : "未能获取套餐")
            } else if market.results.isEmpty {
                message("没有符合条件的套餐")
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(market.results) { plan in
                            PlanCard(plan: plan, demo: demo)
                        }
                    }.padding(.bottom, 10)
                }.id(market.filter)
            }
        }.padding(.horizontal, 14)
    }

    private func message(_ text: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "magnifyingglass").font(.title2).foregroundStyle(.tertiary)
            Text(text).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var filters: some View {
        VStack(spacing: 9) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("套餐、地区、商家或标签", text: $market.filter.keyword)
                    .textFieldStyle(.plain)
                Button("重置") { market.filter = MarketFilter() }.buttonStyle(.link)
                    .disabled(market.filter == MarketFilter())
            }
            Divider()
            HStack(spacing: 8) {
                Picker("地区", selection: $market.filter.region) {
                    Text("全部地区").tag("")
                    ForEach(regions, id: \.self) { code in
                        let name = Locale(identifier: "zh_CN").localizedString(forRegionCode: code) ?? code
                        Text("\(code) · \(name)").tag(code)
                    }
                }.labelsHidden().frame(width: 120)
                Text("月价 ≤ $").foregroundStyle(.secondary).fixedSize()
                TextField("不限", text: $market.filter.budget).accessibilityLabel("最高月价（美元）")
                    .textFieldStyle(.roundedBorder)
                Toggle("仅有货", isOn: $market.filter.inStock).fixedSize()
            }
            HStack {
                minimum("CPU", "核", [1, 2, 3, 4], $market.filter.cores)
                minimum("内存", "MB", [64, 128, 192, 256, 512, 1024, 2048], $market.filter.ram)
                minimum("磁盘", "GB", [1, 2, 3, 5, 10, 20, 50, 100], $market.filter.disk)
            }
            HStack {
                minimum("带宽", "Mbps", [100, 200, 300, 500, 1000, 2000], $market.filter.bandwidth)
                minimum("月流量", "GB", [100, 200, 300, 500, 1000, 2000], $market.filter.traffic)
            }
        }.controlSize(.small).font(.system(size: 12)).padding(12)
            .background(.background.opacity(0.7), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(.primary.opacity(0.08)))
    }

    private var regions: [String] {
        let code = market.filter.region
        return code.isEmpty || market.regions.contains(code) ? market.regions : [code] + market.regions
    }

    private func minimum(_ title: String, _ unit: String, _ options: [Int], _ selection: Binding<Int>) -> some View {
        Picker(title, selection: selection) {
            Text("\(title) 不限").tag(0)
            ForEach(options, id: \.self) {
                Text("\(title) ≥\($0) \(unit)").tag($0)
            }
        }.labelsHidden().frame(maxWidth: .infinity)
            .help("最低\(title)（\(unit)）")
    }
}

private struct PlanCard: View {
    let plan: MarketPlan
    let demo: Bool
    private var stock: String {
        if !plan.available { return "售罄" }
        if let count = plan.remaining, count > 0 { return "剩 \(count) 台" }
        return "有货"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 7) {
                Text(plan.region.isEmpty ? "—" : plan.region)
                    .font(.caption.bold()).foregroundStyle(ocean).padding(.horizontal, 6).padding(.vertical, 3)
                    .background(ocean.opacity(0.1), in: RoundedRectangle(cornerRadius: 5)).help(plan.regionName)
                Text(plan.name).font(.system(size: 13, weight: .semibold)).help(plan.name)
                Spacer(minLength: 2)
                Text(usd(plan.priceMonthly) + "/月").font(.system(size: 14, weight: .semibold, design: .rounded))
                    .fixedSize()
            }
            HStack(spacing: 6) {
                Text("\(plan.cpu) 核 · \(plan.ramMb) MB 内存 · \(plan.diskGb) GB 磁盘")
                Spacer(minLength: 0)
                Text(stock).fontWeight(.medium).foregroundStyle(plan.available ? mintInk : .secondary)
            }
            let speed = plan.bandwidthMbps == 0 ? "带宽不限" : "\(plan.bandwidthMbps) Mbps"
            let quota = plan.monthlyTrafficGb == 0 ? "月流量不限" : "\(plan.monthlyTrafficGb) GB/月"
            Text([speed, quota, plan.machineVmType].compactMap { $0 }.joined(separator: " · "))
                .foregroundStyle(.secondary)
            HStack {
                let source = [plan.ownerName, plan.machineName].compactMap { $0 }.joined(separator: " · ")
                Text(source).foregroundStyle(.secondary).help(source)
                Spacer(minLength: 2)
                if !demo {
                    Link(destination: plan.detailURL) {
                        HStack(spacing: 3) {
                            Text("官网详情")
                            Image(systemName: "arrow.up.right").font(.caption2)
                        }
                    }.fixedSize().help("在浏览器查看这个套餐")
                }
            }
        }.font(.system(size: 12)).lineLimit(1).padding(.horizontal, 13).padding(.vertical, 11)
            .background(.background.opacity(0.8), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(.primary.opacity(0.08)))
    }
}
