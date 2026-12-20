import SwiftUI
import NarwhalCore

let ocean = Color(red: 0.04, green: 0.52, blue: 0.69)
let mintInk = Color(red: 0.03, green: 0.65, blue: 0.46)

func usd(_ amount: Decimal?) -> String {
    guard let amount else { return "—" }
    return amount.formatted(.currency(code: "USD").locale(Locale(identifier: "en_US")).precision(.fractionLength(2...4)))
}

struct IconButton: View {
    let symbol: String
    let title: String
    let action: () -> Void
    @State private var over = false
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13, weight: .medium))
                .frame(width: 27, height: 27)
                .background(.primary.opacity(over ? 0.09 : 0), in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).onHover { over = $0 }.accessibilityLabel(title).help(title)
    }
}

private struct Meter: View {
    let title: String
    let value: String
    let fraction: Double?
    let tint: Color
    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 4) {
                Text(title).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Text(value).monospacedDigit().fontWeight(.medium)
            }.font(.system(size: 11.5)).lineLimit(1).minimumScaleFactor(0.8)
            GeometryReader { proxy in
                Capsule().fill(.primary.opacity(0.085)).overlay(alignment: .leading) {
                    if let fraction, fraction > 0 {
                        Capsule().fill(fraction >= 0.9 ? Color.orange : tint)
                            .frame(width: max(3, proxy.size.width * min(1, fraction)))
                    }
                }
            }.frame(height: 4)
        }.accessibilityElement(children: .combine)
    }
}

struct ServerCard: View {
    @ObservedObject var model: Monitor
    let vm: Instance
    var source: ReadConnection? = nil
    @State private var extraOpen = false
    private var qqg: Bool { source?.account.provider == QQGPlugin.pluginID }
    private var price: String {
        if qqg { return vm.renewalPrice ?? "续费价未知" }
        return vm.priceMonthly == nil ? "月价未知" : usd(vm.priceMonthly) + "/月"
    }
    private func delayed(_ sample: Date?) -> Bool {
        sample.map { model.now.timeIntervalSince($0) > 600 } ?? false
    }
    private var metrics: Bool { source?.account.metrics ?? model.options.allows("metrics.read") }
    private var usage: Bool { source?.account.traffic ?? model.options.allows("traffic.read") }
    @AppStorage("monthlyScale") private var scale = TrafficScale.binary
    @State private var copied = ""
    @State private var hover = false
    private var isOpen: Bool { source == nil ? model.expanded == vm.id : extraOpen }
    private var flag: String {
        let letters = vm.region.unicodeScalars
        guard letters.count == 2, letters.allSatisfy({ (65...90).contains($0.value) }) else { return "🌐" }
        return letters.compactMap { UnicodeScalar(127397 + $0.value).map(String.init) }.joined()
    }
    private var color: Color {
        switch vm.power {
        case .running: mintInk
        case .error: .red
        case .unknown, .stopped: .secondary
        default: .orange
        }
    }
    private var expiry: String {
        guard let date = vm.expiry else { return "到期时间未知" }
        if date <= model.now { return "已到期" }
        let days = Calendar.current.dateComponents([.day], from: Calendar.current.startOfDay(for: model.now),
                                                    to: Calendar.current.startOfDay(for: date)).day ?? 0
        if days == 0 { return "今天到期" }
        if days == 1 { return "明天到期" }
        if days <= 7 { return "\(days) 天后到期" }
        return date.formatted(.dateTime.year().month(.twoDigits).day(.twoDigits).locale(Locale(identifier: "zh_CN"))) + " 到期"
    }
    private var traffic: Double? {
        vm.trafficGB(divisor: model.mode == .demo ? TrafficScale.binary.divisor : scale.divisor)
    }
    private func gb(_ n: Double) -> String {
        n.formatted(.number.precision(.fractionLength(0...2)))
    }
    private var trafficText: String {
        let limit = vm.monthlyTrafficGb.map { $0 == 0 ? "不限" : gb($0) + " GB" } ?? "—"
        let used = traffic.map { gb($0) + ((vm.monthlyTrafficGb ?? 0) > 0 ? "" : " GB") } ?? "—"
        return "\(used) / \(limit)"
    }
    private func pct(_ value: Double?) -> String {
        guard let value, value >= 0 else { return "—" }
        return value.formatted(.number.precision(.fractionLength(0...1))) + "%"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    if source == nil { model.expanded = isOpen ? nil : vm.id } else { extraOpen.toggle() }
                }
            } label: {
                VStack(spacing: 12) {
                    HStack(spacing: 8) {
                        if source == nil && model.pending[vm.id] != nil {
                            Image(systemName: "clock").foregroundStyle(.orange).help("有操作待核对")
                        }
                        Text(flag).font(.system(size: 19))
                        Text(vm.name).font(.system(size: 14, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 2)
                        HStack(spacing: 5) {
                            Circle().fill(color).frame(width: 6, height: 6)
                            Text(vm.power.label).font(.system(size: 11, weight: .medium))
                        }.foregroundStyle(color).padding(.horizontal, 8).padding(.vertical, 4)
                            .background(color.opacity(0.11), in: Capsule()).fixedSize()
                        Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary).rotationEffect(.degrees(isOpen ? 90 : 0))
                    }
                    if metrics && !model.options.hiddenFields.contains("CPU 与内存") {
                        HStack(spacing: 18) {
                            Meter(title: "CPU", value: pct(vm.cpuPct), fraction: vm.cpuPct.map { $0 / 100 }, tint: .blue)
                            Meter(title: "内存", value: pct(vm.memoryPercent), fraction: vm.memoryPercent.map { $0 / 100 }, tint: .indigo)
                        }
                        if delayed(vm.cpuSample) || delayed(vm.memorySample) {
                            let names = [delayed(vm.cpuSample) ? "CPU" : nil, delayed(vm.memorySample) ? "内存" : nil]
                            Text(names.compactMap { $0 }.joined(separator: "、") + "采样延迟 · 展开查看时间")
                                .font(.caption).foregroundStyle(.orange)
                        }
                    }
                    if let notice = vm.monitorNotice { Text(notice).font(.caption).foregroundStyle(.orange) }
                    if usage && !model.options.hiddenFields.contains("月流量") {
                        Meter(title: "月流量", value: trafficText,
                              fraction: vm.monthlyTrafficGb.flatMap { cap in cap > 0 ? traffic.map { $0 / cap } : nil }, tint: .teal)
                    }
                    HStack(spacing: 5) {
                        if !model.options.hiddenFields.contains("到期日") {
                            Group {
                                Image(systemName: "calendar")
                                Text(expiry)
                            }.foregroundStyle(vm.due(model.now) ? Color.orange : Color.secondary)
                        }
                        Spacer(minLength: 4)
                        if !model.options.hiddenFields.contains("价格") {
                            Text(price)
                                .foregroundStyle(.secondary)
                        }
                        if vm.autoRenew == true {
                            Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(mintInk).help("已开启自动续费")
                        }
                    }.font(.system(size: 11.5))
                        .lineLimit(1).minimumScaleFactor(0.85)
                }.padding(.horizontal, 14).padding(.vertical, 13).contentShape(Rectangle())
            }.buttonStyle(.plain).onHover { hover = $0 }
                .accessibilityHint(isOpen ? "收起详情" : "展开详情")
            if isOpen {
                VStack(spacing: 8) {
                    Divider()
                    if source == nil {
                        if model.options.allows("console.connect") { InstanceTabs(model: model, vm: vm) }
                        if let record = model.pending[vm.id] {
                            Button {
                                model.begin(record.kind, id: vm.id)
                            } label: {
                                Label("核对\(record.kind.label)结果…", systemImage: "clock.badge.questionmark")
                                    .frame(maxWidth: .infinity)
                            }.disabled(model.busy || model.logError != nil)
                            Text(record.note).font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            HStack(spacing: 10) {
                                if model.allows(.renew) {
                                    Button { model.begin(.renew, id: vm.id) } label: {
                                        Label("续费…", systemImage: "creditcard").frame(maxWidth: .infinity)
                                    }.disabled(![.running, .stopped].contains(vm.power))
                                }
                                if model.allows(.restart) {
                                    Button { model.begin(.restart, id: vm.id) } label: {
                                        Label("重启…", systemImage: "arrow.clockwise").frame(maxWidth: .infinity)
                                    }.disabled(vm.power != .running)
                                }
                            }.controlSize(.large).disabled(!model.canOperate)
                        }
                        Divider()
                    } else { Text("仅监控 · " + (source?.label ?? "")) }
                    if qqg, let id = vm.externalID, let url = URL(string: "https://www.qqg.net/productdetail.htm?id=" + id) {
                        Link("在 QQG 查看此实例 ↗", destination: url).foregroundStyle(ocean)
                    }
                    detail("实例 ID", vm.shortID, copy: vm.displayID)
                    if let host = vm.machineEntryHost, !host.isEmpty { detail("入口地址", host, copy: host) }
                    detail("系统", vm.osName ?? vm.osImage ?? "—")
                    let config = [vm.cpu.map { "\($0) 核" }, vm.ramMb.map { "\($0) MB 内存" }, vm.diskGb.map { "\($0) GB 硬盘" }].compactMap { $0 }
                    detail("配置", config.isEmpty ? "—" : config.joined(separator: " · "))
                    if metrics {
                        detail("已用内存", vm.ramUsedMb.map { "\($0) MB" } ?? "—")
                        detail("CPU", pct(vm.cpuPct))
                        if let date = vm.cpuSample { detail("CPU 采样", date.formatted(date: .numeric, time: .standard)) }
                        if let date = vm.memorySample { detail("内存采样", date.formatted(date: .numeric, time: .standard)) }
                    }
                    if usage { detail("月流量", trafficText) }
                    detail(qqg ? "续费价" : "月价", qqg ? price : usd(vm.priceMonthly))
                    if !qqg { detail("带宽", vm.bandwidthMbps.map { $0 == 0 ? "不限" : "\($0) Mbps" } ?? "—") }
                    detail("到期时间", vm.expiry?.formatted(date: .numeric, time: .standard) ?? "—")
                    if !qqg { detail("自动续费", vm.autoRenew.map { $0 ? "已开启" : "已关闭" } ?? "未知") }
                }.padding(.horizontal, 14).padding(.bottom, 14).font(.system(size: 12))
            }
        }
        .background(Color(nsColor: .controlBackgroundColor).opacity(hover ? 1 : 0.77), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(hover ? ocean.opacity(0.5) : Color.primary.opacity(0.08)))
        .shadow(color: .black.opacity(0.035), radius: 4, y: 2)
    }
    private func detail(_ label: String, _ value: String, copy: String? = nil) -> some View {
        HStack {
            Text(label).foregroundStyle(.secondary).fixedSize()
            Spacer()
            Text(value).lineLimit(1).truncationMode(.middle).help(value)
            if let copy {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(copy, forType: .string)
                    copied = label
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        if copied == label { copied = "" }
                    }
                } label: { Image(systemName: copied == label ? "checkmark" : "doc.on.doc") }
                    .buttonStyle(.plain).help("复制完整" + label).accessibilityLabel("复制" + label)
            }
        }
    }
}

