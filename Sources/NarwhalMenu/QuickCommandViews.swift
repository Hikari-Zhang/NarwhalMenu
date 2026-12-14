import SwiftUI

struct QuickCommandBar: View {
    @ObservedObject var commands: QuickCommands
    let enabled: Bool
    let choose: (QuickCommand) -> Void
    let manage: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "bolt.fill").foregroundStyle(ocean).accessibilityLabel("快捷命令")
            if commands.items.isEmpty {
                Text("快捷命令").foregroundStyle(.secondary)
                Spacer()
            } else {
                Group {
                    ForEach(commands.items.prefix(2)) { command in
                        Button { choose(command) } label: {
                            Text(verbatim: command.name).lineLimit(1).truncationMode(.middle)
                                .frame(maxWidth: .infinity)
                        }.help(command.line).accessibilityHint("预览命令，确认后发送")
                    }
                    if commands.items.count > 2 {
                        Menu("更多") {
                            ForEach(commands.items.dropFirst(2)) { command in
                                Button { choose(command) } label: { Text(verbatim: command.name) }
                            }
                        }.menuStyle(.borderlessButton).fixedSize()
                    }
                }.disabled(!enabled)
            }
            Button("管理", action: manage).buttonStyle(.link).fixedSize()
                .help("新增、编辑、置顶或删除快捷命令")
        }.controlSize(.regular).font(.system(size: 12))
    }
}

struct QuickCommandManager: View {
    @ObservedObject var commands: QuickCommands
    let draft: String
    let done: () -> Void
    @State private var editing: QuickCommand?
    @State private var deleting: QuickCommand?

    var body: some View {
        if let current = editing {
            QuickCommandEditor(commands: commands, item: current) { editing = nil }
        } else if let current = deleting {
            VStack(alignment: .leading, spacing: 15) {
                Text("删除「\(current.name)」？").font(.headline)
                Text("只会移除此 VPS 在本机保存的快捷命令。").foregroundStyle(.secondary)
                ScrollView {
                    Text(verbatim: current.line).font(.system(.body, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.padding(12).background(.background, in: RoundedRectangle(cornerRadius: 10))
                HStack {
                    Button("取消") { deleting = nil }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button("确认删除", role: .destructive) {
                        commands.remove(current.id)
                        deleting = nil
                    }
                }.controlSize(.large)
            }
        } else {
            list
        }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("快捷命令").font(.headline)
                Spacer()
                Button { editing = QuickCommand(name: "", line: draft) } label: {
                    Label("新增", systemImage: "plus")
                }.disabled(commands.unreadable)
                Button("完成", action: done).keyboardShortcut(.cancelAction)
            }
            Text("仅保存在这台 Mac 上，前两条显示在命令栏。")
                .font(.caption).foregroundStyle(.secondary)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 7) {
                    if commands.unreadable {
                        Text("无法读取本机快捷命令，已保留原始数据。").foregroundStyle(.orange)
                    } else if commands.items.isEmpty {
                        Text("点击「新增」添加第一条快捷命令。").foregroundStyle(.secondary)
                    }
                    ForEach(commands.items) { command in
                        HStack(spacing: 3) {
                            Button { editing = command } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(verbatim: command.name).fontWeight(.medium).lineLimit(1)
                                    Text(verbatim: command.line).font(.system(.caption, design: .monospaced))
                                        .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                            }.buttonStyle(.plain).help("编辑快捷命令")
                            IconButton(symbol: "arrow.up.to.line", title: "置顶 " + command.name) {
                                commands.moveToFront(command.id)
                            }.disabled(commands.items.first?.id == command.id)
                            IconButton(symbol: "pencil", title: "编辑 " + command.name) { editing = command }
                            IconButton(symbol: "trash", title: "删除 " + command.name) { deleting = command }
                        }.padding(9).background(.background, in: RoundedRectangle(cornerRadius: 10))
                    }
                }
            }
            Text("Xray 预设按系统名称选择。请核对服务名和启动方式，尤其是容器内的实例。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct QuickCommandEditor: View {
    @ObservedObject var commands: QuickCommands
    @State var item: QuickCommand
    let back: () -> Void
    @FocusState private var focusName: Bool
    private var existing: Bool { commands.items.contains { $0.id == item.id } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(existing ? "编辑快捷命令" : "新增快捷命令").font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text("名称").fontWeight(.medium)
                    TextField("例如 重启 Xray", text: $item.name).focused($focusName)
                    Text("单行命令").fontWeight(.medium).padding(.top, 4)
                    TextField("输入完整命令", text: $item.line, axis: .vertical)
                        .lineLimit(2...6).font(.system(.body, design: .monospaced))
                        .disableAutocorrection(true)
                    if let problem = commands.problem(item), !item.name.isEmpty || !item.line.isEmpty {
                        Text(problem).font(.caption).foregroundStyle(.orange)
                    }
                    Label("以明文保存在本机。请勿保存密码、密钥或令牌。", systemImage: "lock")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }.padding(3)
            }
            HStack {
                Button("取消", action: back).keyboardShortcut(.cancelAction)
                Spacer()
                Button("保存") {
                    if commands.save(item) { back() }
                }.disabled(commands.problem(item) != nil).buttonStyle(.borderedProminent)
            }
        }.textFieldStyle(.roundedBorder).controlSize(.large).onAppear { focusName = true }
    }
}
