import SwiftUI
import NarwhalCore

struct ActionPage: View {
    @ObservedObject var model: Monitor
    let flow: ActionFlow
    @State private var ready = false
    private var vm: Instance { flow.vm }
    private var renew: Bool { flow.kind == .renew }
    private var demo: Bool { model.mode == .demo }
    private var tint: Color { renew ? ocean : .orange }
    private var title: String {
        switch flow.phase {
        case .resolve: return "核对\(flow.kind.label)结果"
        case .unlock: return "解除操作限制？"
        case .failed: return "\(flow.kind.label)未提交"
        case .sending: return "正在提交\(flow.kind.label)"
        default: return "确认\(flow.kind.label)此 VPS？"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: renew ? "creditcard" : "arrow.clockwise")
                    .font(.title2.weight(.semibold)).foregroundStyle(tint)
                    .frame(width: 39, height: 39).background(tint.opacity(0.12), in: Circle())
                Text(title).font(.system(size: 19, weight: .bold))
                Spacer()
                if demo { Text("离线演示").font(.caption.bold()).foregroundStyle(.orange) }
            }.padding(20)
            ScrollView {
                VStack(alignment: .leading, spacing: 15) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(vm.name).font(.headline).lineLimit(1).truncationMode(.middle).help(vm.name)
                            Spacer()
                            Text([vm.region, vm.power.label].filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary).fixedSize()
                        }
                        Text(vm.id.uuidString.lowercased()).font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(.secondary).textSelection(.enabled)
                    }.padding(14).background(.background, in: RoundedRectangle(cornerRadius: 12))
                    content
                }.padding(.horizontal, 20).padding(.bottom, 12)
            }
            Divider()
            HStack(spacing: 12) {
                if flow.phase != .sending {
                    Button(backLabel, action: model.cancelOperation)
                        .keyboardShortcut(.cancelAction)
                }
                Spacer()
                controls
            }.controlSize(.large).padding(18)
        }
    }

    private var backLabel: String {
        switch flow.phase {
        case .failed, .resolve: return "返回"
        default: return "取消"
        }
    }

    private func field(_ label: String, value: String, emphasized: Bool = false) -> some View {
        HStack {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Text(value).font(emphasized ? .title2.bold() : .body.weight(.medium))
                .foregroundStyle(emphasized ? ocean : Color.primary)
        }.accessibilityElement(children: .combine)
    }

    @ViewBuilder private var content: some View {
        switch flow.phase {
        case .loading: progress("正在核对最新信息…")
        case .failed(let message):
            warning(message)
            console
        case .review, .validating, .sending:
            if renew {
                VStack(spacing: 11) {
                    field("预估扣款（美元，按月价）", value: usd(vm.priceMonthly), emphasized: true)
                    field("可用余额", value: usd(flow.balance))
                    field("当前到期", value: vm.expiry?.formatted(date: .numeric, time: .standard) ?? "未知")
                    if let limit = vm.hostExpiry {
                        field("最晚可续至", value: limit.formatted(date: .numeric, time: .standard))
                    }
                    field("自动续费", value: vm.autoRenew.map { $0 ? "已开启" : "已关闭" } ?? "未知")
                }.monospacedDigit()
                warning("按默认周期续费一次，从余额扣款。实际扣款和续期时长以平台结算为准。自动续费设置不变。")
            } else {
                warning("重启将中断网络连接和正在运行的服务。未保存的数据可能丢失，请先保存工作并确认可以停机。")
            }
            if demo {
                Text("演示不会发送请求、扣款或重启实例。").foregroundStyle(.secondary)
            }
            if let problem = flow.problem(), flow.phase == .review {
                Text(problem).foregroundStyle(.red)
                console
            }
        case .resolve:
            if let item = model.pending[vm.id] {
                field("提交时间", value: item.created.formatted(date: .numeric, time: .standard))
                if renew {
                    field("当前到期", value: vm.expiry?.formatted(date: .numeric, time: .standard) ?? "未知")
                }
                warning(item.note)
                Text("刷新可核对最新状态。若已在官网核实结果，可手动解除本机限制。")
                console
                Button("已在官网核实…") { model.acknowledge(flow.id) }.buttonStyle(.link)
            }
        case .unlock:
            warning("解除限制后可以再次\(flow.kind.label)。请确认已在官网核实上次操作结果，避免重复\(renew ? "扣款" : "重启")。")
            Text("此步骤只清除本机的待核对记录，不会再向平台提交操作。").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var controls: some View {
        switch flow.phase {
        case .review:
            if flow.problem() == nil {
                Button(demo ? "模拟\(flow.kind.label)" : (renew ? "确认续费并扣款" : "确认重启")) {
                    model.confirm(flow.id)
                }.buttonStyle(.borderedProminent).tint(tint)
                    // Ignore the second click of a double-click on the instance card.
                    .disabled(!ready)
                    .task(id: flow.id) {
                        ready = false
                        try? await Task.sleep(for: .seconds(NSEvent.doubleClickInterval))
                        if !Task.isCancelled { ready = true }
                    }
            }
        case .validating: progress("正在再次核对…")
        case .sending: progress("等待平台响应，请勿重复操作…")
        case .resolve:
            Button("刷新核对") { model.recheck(flow.id) }.buttonStyle(.borderedProminent)
        case .unlock:
            Button("确认解除限制") { model.acknowledge(flow.id) }.buttonStyle(.borderedProminent)
        default: EmptyView()
        }
    }

    private var console: some View {
        Group { if let site = model.primaryWebsite { Link("打开官网控制台 ↗", destination: site) } }
    }
    private func progress(_ message: String) -> some View {
        HStack {
            ProgressView().controlSize(.small)
            Text(message).foregroundStyle(.secondary)
        }
    }
    private func warning(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(message).lineSpacing(4).fixedSize(horizontal: false, vertical: true)
        }.frame(maxWidth: .infinity, alignment: .leading)
            .padding(12).background(.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
    }
}
