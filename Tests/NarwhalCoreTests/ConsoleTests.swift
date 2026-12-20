import XCTest
@testable import NarwhalCore
@testable import WhaleDock

@MainActor private final class LocalChannel: ConsoleChannel {
    let stream = AsyncStream<Data>.makeStream()
    var opened = 0
    var closed = false
    var reject = false
    var writes = [Data]()

    func open() async throws { opened += 1 }
    func read() async throws -> Data {
        var it = stream.stream.makeAsyncIterator()
        guard let data = await it.next() else { throw CloudFailure.network }
        return data
    }
    func write(_ data: Data) async throws {
        writes.append(data)
        if reject { throw CloudFailure.network }
    }
    func close() {
        closed = true
        stream.continuation.finish()
    }
}

@MainActor final class ConsoleTests: XCTestCase {
    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Console did not reach the expected state")
    }

    private func make(_ mock: LocalChannel) -> CommandSession {
        CommandSession(target: Snapshot.example(.now).instances[0], demo: false) { mock }
    }

    func testFixedSocketEndpointAndEncodedToken() async throws {
        let id = UUID()
        let url = try ConsoleSocket.endpoint(vmID: id, key: "sample+&=#?%")
        XCTAssertEqual(url.scheme, "wss")
        XCTAssertEqual(url.host, "api.fuckip.me")
        XCTAssertEqual(url.path, "/api/v1/vms/\(id.uuidString.lowercased())/console")
        XCTAssertFalse(url.absoluteString.contains("+"))
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        XCTAssertEqual(items?.first, URLQueryItem(name: "token", value: "sample+&=#?%"))
        XCTAssertEqual(items?.count, 3)
        XCTAssertThrowsError(try ConsoleSocket.endpoint(vmID: id, key: "\n"))
    }

    func testNoWriteUntilConfirmationAndExactlyOneFrame() async throws {
        let socket = LocalChannel()
        let s = make(socket)
        s.connect()
        s.connect()
        try await wait { s.connected }
        XCTAssertEqual(socket.opened, 1)
        s.draft = "  echo '你好' "
        s.preview()
        let old = try XCTUnwrap(s.review?.id)
        s.cancelPreview()
        XCTAssertTrue(socket.writes.isEmpty)
        s.preview()
        s.confirm(old)
        let token = try XCTUnwrap(s.review?.id)
        XCTAssertTrue(socket.writes.isEmpty)
        s.confirm(token)
        s.confirm(token)
        try await wait { s.sent }
        XCTAssertEqual(socket.writes, [Data("  echo '你好' \r".utf8)])
        XCTAssertTrue(s.draft.isEmpty)
        socket.stream.continuation.yield(Data("hello\r\n".utf8))
        try await wait { s.output == "hello\n" }
        s.end()
        XCTAssertTrue(socket.closed)
        XCTAssertTrue(s.output.isEmpty)
    }

    func testNoControlCharactersOrMultiLine() async throws {
        let socket = LocalChannel()
        let s = make(socket)
        s.connect()
        try await wait { s.connected }
        for line in ["   ", "\u{1B}[A", "a\nb", "a\rb", "a\u{202E}", "a\u{2028}b", "a\u{0}b", String(repeating: "a", count: 4097)] {
            s.draft = line
            s.preview()
            XCTAssertNil(s.review)
        }
        XCTAssertTrue(socket.writes.isEmpty)
        s.end()
    }

    func testSendFailureNoReplay() async throws {
        let socket = LocalChannel()
        socket.reject = true
        let s = make(socket)
        s.connect()
        try await wait { s.connected }
        s.draft = "uptime"
        s.preview()
        let token = try XCTUnwrap(s.review?.id)
        s.confirm(token)
        try await wait { socket.closed }
        s.confirm(token)
        XCTAssertEqual(socket.writes.count, 1)
        XCTAssertFalse(s.sent)
        XCTAssertFalse(s.connected)
        s.end()
    }

    func testClosingCancelsPendingSendAndReview() async throws {
        let socket = LocalChannel()
        let s = make(socket)
        s.connect()
        try await wait { s.connected }
        s.draft = "date"
        s.preview()
        let id = try XCTUnwrap(s.review?.id)
        s.confirm(id)
        s.end()
        s.confirm(id)
        s.connect()
        await Task.yield()
        XCTAssertNil(s.review)
        XCTAssertEqual(socket.opened, 1)
        XCTAssertTrue(socket.writes.isEmpty)
        XCTAssertTrue(socket.closed)
    }

    func testTranscriptFormattingAndMemoryLimit() async throws {
        var t = Transcript()
        let bytes = Data("\u{1B}[31m你好\u{1B}[0m\r\n\u{1B}]0;title\u{7}abc\u{8}x".utf8)
        for b in bytes { t.append(Data([b])) }
        XCTAssertEqual(t.text, "你好\nabx")
        t.append(Data("\rnew".utf8))
        XCTAssertEqual(t.text, "你好\nnew")
        t.append(Data(repeating: 65, count: 30_000))
        XCTAssertTrue(t.truncated)
        XCTAssertEqual(t.text.utf8.count, Transcript.limit)
    }

    func testDemoAndSwitchInstance() async throws {
        let model = Monitor(api: CloudAPI { _ in XCTFail("offline"); throw CloudFailure.network },
                            defaults: isolatedDefaults(), makeChannel: { _,_ in XCTFail("offline"); throw CloudFailure.network })
        model.demo()
        model.panelOpened()
        let first = model.all[0]
        model.expanded = first.id
        model.openConsole(model.all[1])
        XCTAssertNil(model.console)
        model.openConsole(first)
        let s = try XCTUnwrap(model.console)
        s.connect()
        s.draft = "uptime"
        s.preview()
        s.confirm(try XCTUnwrap(s.review?.id))
        XCTAssertTrue(s.output.contains("模拟"))
        model.begin(.restart, id: first.id)
        XCTAssertNil(model.operation)
        model.expanded = model.all[1].id
        XCTAssertTrue(s.output.isEmpty)
        XCTAssertNil(model.console)
        model.openConsole(model.all[1])
        XCTAssertNotNil(model.console)
        model.panelClosed()
        XCTAssertNil(model.console)
    }
}

extension ConsoleTests {
    private func preferences() -> UserDefaults {
        let suite = "QuickCommands.test.\(UUID())"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        return UserDefaults(suiteName: suite)!
    }

    func testTemplatesAndPersistencePerInstance() async throws {
        let prefs = preferences()
        let rows = Snapshot.example(.now).instances
        let commands = QuickCommands(vm: rows[0], demo: false, defaults: prefs)
        XCTAssertEqual(commands.items.first?.line, "systemctl restart xray.service")
        let item = QuickCommand(name: "  日期  ", line: "date")
        XCTAssertTrue(commands.save(item))
        XCTAssertEqual(commands.items.first?.name, "日期")
        let other = QuickCommands(vm: rows[1], demo: false, defaults: prefs)
        XCTAssertEqual(other.items.first?.line, "rc-service xray restart")
        XCTAssertFalse(other.items.contains(where: { $0.id == item.id }))
        let demo = QuickCommands(vm: rows[0], demo: true, defaults: prefs)
        XCTAssertFalse(demo.items.contains(where: { $0.id == item.id }))
        let reopened = QuickCommands(vm: rows[0], demo: false, defaults: prefs)
        XCTAssertEqual(reopened.items.first?.line, "date")
        var updated = item
        updated.line = "date -u"
        XCTAssertTrue(reopened.save(updated))
        XCTAssertEqual(reopened.items.count, 6)
        XCTAssertEqual(reopened.items.first?.line, "date -u")
        let last = try XCTUnwrap(reopened.items.last)
        XCTAssertTrue(reopened.moveToFront(last.id))
        XCTAssertEqual(reopened.items.first, last)
        let reordered = QuickCommands(vm: rows[0], demo: false, defaults: prefs)
        XCTAssertEqual(reordered.items, reopened.items)
        for command in reordered.items { XCTAssertTrue(reordered.remove(command.id)) }
        XCTAssertTrue(QuickCommands(vm: rows[0], demo: false, defaults: prefs).items.isEmpty)
    }

    func testShortcutValidation() async throws {
        let commands = QuickCommands(vm: Snapshot.example(.now).instances[0], demo: false, defaults: preferences())
        let initial = commands.items
        for bad in ["  ", "\n", "Xray 状态", "重启 xray ", "hidden\u{202E}", String(repeating: "x", count: 33)] {
            XCTAssertFalse(commands.save(.init(name: bad, line: "date")))
        }
        for bad in ["  ", "\n", "\r", "date\nid", "a\u{1B}", "a\u{202E}", String(repeating: "x", count: 4097)] {
            XCTAssertFalse(commands.save(.init(name: "test", line: bad)))
        }
        XCTAssertEqual(commands.items, initial)
    }

    func testShortcutRequiresConfirmationAndPreservesDraft() async throws {
        let socket = LocalChannel()
        let s = CommandSession(target: Snapshot.example(.now).instances[1], demo: false, defaults: preferences()) { socket }
        let command = try XCTUnwrap(s.shortcuts.items.first)
        s.draft = "unfinished"
        s.preview(command)
        XCTAssertNil(s.review)
        s.connect()
        try await wait { s.connected }
        s.preview(command)
        let cancelled = try XCTUnwrap(s.review?.id)
        XCTAssertEqual(s.review?.line, "rc-service xray restart")
        s.cancelPreview()
        XCTAssertEqual(s.draft, "unfinished")
        s.preview(command)
        let confirmed = try XCTUnwrap(s.review?.id)
        s.confirm(cancelled)
        XCTAssertTrue(socket.writes.isEmpty)
        s.confirm(confirmed)
        s.confirm(confirmed)
        try await wait { s.sent }
        XCTAssertEqual(socket.writes, [Data("rc-service xray restart\r".utf8)])
        XCTAssertEqual(s.draft, "unfinished")
        s.end()
    }

    func testChangedOrDeletedShortcutCannotExecute() async throws {
        let socket = LocalChannel()
        let s = CommandSession(target: Snapshot.example(.now).instances[0], demo: false, defaults: preferences()) { socket }
        s.connect()
        try await wait { s.connected }
        var command = QuickCommand(name: "日期", line: "date")
        s.preview(command)
        XCTAssertNil(s.review)
        XCTAssertTrue(s.shortcuts.save(command))
        s.preview(command)
        let initial = try XCTUnwrap(s.review?.id)
        command.line = "date -u"
        XCTAssertTrue(s.shortcuts.save(command))
        s.confirm(initial)
        XCTAssertNil(s.review)
        s.preview(command)
        let changed = try XCTUnwrap(s.review?.id)
        s.shortcuts.remove(command.id)
        s.confirm(changed)
        await Task.yield()
        XCTAssertNil(s.review)
        XCTAssertTrue(socket.writes.isEmpty)
        s.end()
    }
}
