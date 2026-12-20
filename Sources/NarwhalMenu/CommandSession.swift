import Foundation
import Combine
import NarwhalCore

@MainActor final class CommandSession: ObservableObject {
    enum State: Equatable { case idle, connecting, ready, sending, stopped(String) }
    struct Review: Identifiable {
        let id = UUID()
        let line: String
        let shortcut: QuickCommand?
    }

    let target: Instance
    let demo: Bool
    let allowSend: Bool
    let shortcuts: QuickCommands
    @Published private(set) var state: State = .idle
    @Published private(set) var output = ""
    @Published private(set) var review: Review?
    @Published private(set) var sent = false
    @Published var draft = ""
    private var transcript = Transcript()
    private let prepare: () async throws -> ConsoleChannel
    private var channel: ConsoleChannel?
    private var reader: Task<Void, Never>?
    private var writer: Task<Void, Never>?
    private var redraw: Task<Void, Never>?
    private var generation = UUID()
    private var ended = false

    init(target: Instance, demo: Bool, defaults: UserDefaults = .standard, allowSend: Bool = true, prepare: @escaping () async throws -> ConsoleChannel) {
        self.allowSend = allowSend
        self.target = target
        self.demo = demo
        shortcuts = QuickCommands(vm: target, demo: demo, defaults: defaults)
        self.prepare = prepare
    }

    var connected: Bool { state == .ready || state == .sending }
    var truncated: Bool { transcript.truncated }
    var problem: String? { Self.lineProblem(draft) }

    static func lineProblem(_ draft: String) -> String? {
        if draft.utf8.count > 4096 { return "命令长度不能超过 4096 字节。" }
        if draft.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
                || $0.properties.generalCategory == .format
        }) { return "仅支持单行命令，请移除换行和隐藏控制字符。" }
        return nil
    }

    var canReview: Bool {
        allowSend && state == .ready && review == nil && problem == nil && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func connect() {
        guard !ended, !connected, state != .connecting, target.power == .running else { return }
        clear()
        sent = false
        if demo {
            state = .ready
            output = "离线演示 · 不连接服务器\n$ "
            return
        }
        state = .connecting
        let token = generation
        reader = Task { [weak self, prepare] in
            do {
                let connection = try await prepare()
                guard self?.generation == token else { connection.close(); return }
                self?.channel = connection
                try await connection.open()
                guard self?.generation == token else { return }
                self?.state = .ready
                while !Task.isCancelled {
                    let data = try await connection.read()
                    guard self?.generation == token else { return }
                    self?.receive(data)
                    await Task.yield()
                }
            } catch {
                guard let self, self.generation == token else { return }
                let note = self.state == .connecting
                    ? "未能连接，请检查实例状态和控制台权限，或到官网登录。"
                    : "连接已断开。已发送的命令可能仍在运行，请先核对结果。"
                self.stop(note)
            }
        }
    }

    private func receive(_ data: Data) {
        transcript.append(data)
        guard redraw == nil else { return }
        redraw = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(75))
            guard let self, !Task.isCancelled else { return }
            self.output = self.transcript.text
            self.redraw = nil
        }
    }

    func preview() {
        guard canReview else { return }
        review = Review(line: draft, shortcut: nil)
    }

    func preview(_ shortcut: QuickCommand) {
        guard allowSend, state == .ready, review == nil, !ended,
              shortcuts.items.contains(shortcut), shortcuts.problem(shortcut) == nil else { return }
        review = Review(line: shortcut.line, shortcut: shortcut)
    }

    func cancelPreview() { review = nil }

    func confirm(_ id: UUID) {
        guard allowSend, let item = review, item.id == id, state == .ready, !ended else { return }
        if let shortcut = item.shortcut {
            guard shortcuts.items.contains(shortcut), shortcuts.problem(shortcut) == nil else {
                cancelPreview()
                return
            }
        } else {
            guard item.line == draft, problem == nil else { return }
            draft = ""
        }
        review = nil
        state = .sending
        sent = false
        if demo {
            transcript.append(Data((item.line + "\n[模拟发送，未执行]\n$ ").utf8))
            output = transcript.text
            sent = true
            state = .ready
            return
        }
        guard let channel else { stop("控制台未连接。"); return }
        let token = generation
        writer = Task { [weak self] in
            guard self?.generation == token, !Task.isCancelled else { return }
            do {
                try await channel.write(Data((item.line + "\r").utf8))
                guard self?.generation == token else { return }
                self?.sent = true
                self?.state = .ready
            } catch {
                guard self?.generation == token else { return }
                self?.stop("发送结果未知，请先到官网核对。不会自动重发。")
            }
        }
    }

    func clear() {
        redraw?.cancel()
        redraw = nil
        transcript = Transcript()
        output = ""
    }

    func stop(_ reason: String = "已断开，已发送的命令可能仍在运行。") {
        generation = UUID()
        reader?.cancel()
        writer?.cancel()
        redraw?.cancel()
        reader = nil
        writer = nil
        redraw = nil
        channel?.close()
        channel = nil
        review = nil
        if !demo { output = transcript.text }
        state = .stopped(reason)
    }

    func end() {
        ended = true
        stop()
        clear()
        draft = ""
    }
}
