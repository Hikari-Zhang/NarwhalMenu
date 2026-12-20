import SwiftUI
import NarwhalCore

struct InstanceTabs: View {
    @ObservedObject var model: Monitor
    let vm: Instance

    var body: some View {
        Picker("实例页签", selection: Binding(
            get: { model.console != nil },
            set: { commands in
                if commands { model.openConsole(vm) } else { model.closeConsole() }
            }
        )) {
            Text("详情").tag(false)
            Text("命令").tag(true)
        }.labelsHidden().pickerStyle(.segmented)
            .disabled(model.console == nil && !model.canUseConsole(vm))
            .help(model.canUseConsole(vm) ? "切换页签会关闭控制台连接" : "仅可连接状态正常、无待核对操作的运行中实例")
    }
}

struct CommandPage: View {
    @ObservedObject var model: Monitor
    @ObservedObject var session: CommandSession
    @FocusState private var editing: Bool
    @State private var readyToken: UUID?
    @State private var managing = false
    private var vm: Instance { session.target }
    private var status: String {
        switch session.state {
        case .idle: "未连接"
        case .connecting: "连接中"
        case .ready: session.demo ? "离线演示" : "已连接"
        case .sending: "发送中"
        case .stopped: "已断开"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "terminal.fill").font(.title2).foregroundStyle(ocean)
                VStack(alignment: .leading, spacing: 3) {
                    Text(vm.name).font(.headline).lineLimit(1).truncationMode(.middle).help(vm.name)
                    Text("\(vm.region) · \(vm.shortID)").font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                }
                Spacer()
                HStack(spacing: 5) {
                    Circle().fill(session.connected ? mintInk : .secondary).frame(width: 7, height: 7)
                    Text(status).font(.caption)
                }.fixedSize()
            }
            InstanceTabs(model: model, vm: vm)
            if let item = session.review {
                confirmation(item)
            } else if managing {
                QuickCommandManager(commands: session.shortcuts, draft: session.draft) { managing = false }
            } else {
                HStack(spacing: 8) {
                    Text("控制台输出").font(.subheadline.bold())
                    if session.truncated { Text("仅显示最近输出").font(.caption).foregroundStyle(.secondary) }
                    Spacer()
                    IconButton(symbol: "trash", title: "清空输出") { session.clear() }
                        .disabled(session.output.isEmpty)
                    if session.connected || session.state == .connecting {
                        Button(session.state == .connecting ? "取消连接" : "断开") { session.stop() }
                    } else {
                        Button(session.demo ? "开始演示" : "连接") { session.connect() }
                            .disabled(!model.canUseConsole(vm)).buttonStyle(.borderedProminent)
                    }
                }
                transcript
                if case .stopped(let note) = session.state {
                    Text(note).foregroundStyle(.orange).font(.caption).fixedSize(horizontal: false, vertical: true)
                } else if session.sent {
                    Text(session.demo ? "已模拟发送，未执行命令。" : "已发送。请查看输出确认执行结果。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                QuickCommandBar(commands: session.shortcuts,
                                enabled: session.allowSend && session.state == .ready && model.canUseConsole(vm)) { command in
                    guard model.console === session, model.canUseConsole(vm) else { return }
                    editing = false
                    session.preview(command)
                } manage: {
                    editing = false
                    managing = true
                }
                HStack {
                    TextField("输入单行命令，例如 uptime", text: $session.draft, axis: .vertical)
                        .font(.system(.body, design: .monospaced))
                        .lineLimit(1...3).textFieldStyle(.roundedBorder).focused($editing)
                        .disableAutocorrection(true)
                        .onSubmit { preview() }
                    Button("发送…") { preview() }.disabled(!session.canReview || !model.canUseConsole(vm))
                        .buttonStyle(.borderedProminent)
                }.controlSize(.large).disabled(!session.allowSend)
                if !session.allowSend { Text("未授权发送命令。").font(.caption) }
                if let problem = session.problem {
                    Text(problem).font(.caption).foregroundStyle(.red)
                }
                HStack {
                    Text("离开会断开连接并清空草稿和输出。").foregroundStyle(.secondary)
                    Spacer()
                    if let site = model.primaryWebsite { Link("官网控制台 ↗", destination: site) }
                }.font(.caption)
            }
        }.padding(17)
    }

    private func preview() {
        guard model.canUseConsole(vm) else { return }
        editing = false
        session.preview()
    }

    @ViewBuilder private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                if session.output.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "chevron.left.forwardslash.chevron.right").font(.title)
                        if session.state == .connecting {
                            ProgressView().controlSize(.small)
                            Text("正在检查实例并连接控制台…")
                        } else if session.connected {
                            Text("等待终端输出")
                        } else {
                            Text(session.demo ? "离线模拟，不会访问服务器" : "连接后可发送命令并查看输出")
                                .fontWeight(.medium)
                        }
                        Text("请勿输入密码、密钥等敏感信息。\n如需交互登录，请使用官网控制台。")
                            .font(.caption).foregroundStyle(.white.opacity(0.65))
                    }.multilineTextAlignment(.center).frame(maxWidth: .infinity).padding(.top, 27)
                } else {
                    Text(verbatim: session.output).font(.system(size: 12, design: .monospaced))
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Color.clear.frame(height: 1).id("bottom")
            }.padding(12).foregroundStyle(Color(red: 0.82, green: 0.94, blue: 0.93))
                .background(Color(red: 0.065, green: 0.105, blue: 0.15), in: RoundedRectangle(cornerRadius: 12))
                .onChange(of: session.output) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
        }
    }

    private func confirmation(_ item: CommandSession.Review) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(item.shortcut.map { "确认发送「\($0.name)」？" } ?? "确认向此 VPS 发送命令？")
                .font(.title3.bold()).lineLimit(2)
            Text(vm.id.uuidString.lowercased()).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
            ScrollView {
                Text(verbatim: item.line).font(.system(.body, design: .monospaced))
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }.padding(12).background(.background, in: RoundedRectangle(cornerRadius: 10))
            if !session.demo && ["rc-service xray restart", "systemctl restart xray.service"].contains(item.line) {
                Text("重启 Xray 会中断现有连接，请确认服务管理方式和服务名正确。")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            Label(session.demo ? "演示模式只在本机模拟发送。" : "命令将以当前终端用户的权限执行。断开连接无法撤销已发送的命令。", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("取消") { session.cancelPreview() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(session.demo ? "模拟发送" : "确认发送") {
                    guard model.console === session, model.canUseConsole(vm) else { return }
                    session.confirm(item.id)
                }.buttonStyle(.borderedProminent)
                    .disabled(!model.canUseConsole(vm) || readyToken != item.id)
                    .task(id: item.id) {
                        try? await Task.sleep(for: .seconds(NSEvent.doubleClickInterval))
                        if !Task.isCancelled { readyToken = item.id }
                    }
            }.controlSize(.large)
        }.padding(.top, 4)
    }
}
