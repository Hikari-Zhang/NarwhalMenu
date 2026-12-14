import Foundation
import NarwhalCore

@MainActor protocol ConsoleChannel: AnyObject {
    func open() async throws
    func read() async throws -> Data
    func write(_ bytes: Data) async throws
    func close()
}

// Do not use the raw error or URL in the UI or logs. The platform requires a query token.
private final class Upgrade: NSObject, URLSessionWebSocketDelegate, Sendable {
    let state = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingOldest(1))

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didOpenWithProtocol protocol: String?) {
        state.continuation.yield(true)
        state.continuation.finish()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        state.continuation.finish()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
        state.continuation.finish()
    }
}

@MainActor final class ConsoleSocket: ConsoleChannel {
    private let session: URLSession
    private let socket: URLSessionWebSocketTask
    private let upgrade = Upgrade()

    static func endpoint(vmID: UUID, key: String) throws -> URL {
        guard !key.isEmpty, key.utf8.allSatisfy({ (33...126).contains($0) }),
              let encoded = key.addingPercentEncoding(withAllowedCharacters: .alphanumerics),
              let url = URL(string: "wss://api.fuckip.me/api/v1/vms/\(vmID.uuidString.lowercased())/console?token=\(encoded)&cols=80&rows=24")
        else { throw CloudFailure.authentication }
        return url
    }

    init(vmID: UUID, key: String) throws {
        let url = try Self.endpoint(vmID: vmID, key: key)
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.timeoutIntervalForRequest = 15
        session = URLSession(configuration: config, delegate: upgrade, delegateQueue: nil)
        socket = session.webSocketTask(with: url)
        socket.maximumMessageSize = 256 * 1024
    }

    func open() async throws {
        socket.resume()
        var ready = upgrade.state.stream.makeAsyncIterator()
        guard await ready.next() == true else { throw CloudFailure.network }
    }

    func read() async throws -> Data {
        switch try await socket.receive() {
        case .data(let data): return data
        case .string(let text): return Data(text.utf8)
        @unknown default: throw CloudFailure.malformed
        }
    }

    func write(_ bytes: Data) async throws {
        try await socket.send(.data(bytes))
    }

    func close() {
        upgrade.state.continuation.finish()
        socket.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
    }
}

// Plain text transcript, not a terminal emulator. Retain bytes across frame boundaries.
struct Transcript {
    private enum Escape { case text, start, csi, string, terminator }
    private var escape = Escape.text
    private var bytes = [UInt8]()
    private var carriageReturn = false
    private(set) var truncated = false
    static let limit = 24 * 1024

    var text: String { String(decoding: bytes, as: UTF8.self) }

    mutating func append(_ data: Data) {
        for byte in data {
            switch escape {
            case .start:
                switch byte {
                case 91: escape = .csi
                case 93, 80, 94, 95: escape = .string
                default: escape = .text
                }
            case .csi:
                if (64...126).contains(byte) { escape = .text }
            case .string:
                if byte == 7 { escape = .text }
                if byte == 27 { escape = .terminator }
            case .terminator:
                escape = byte == 92 ? .text : .string
            case .text:
                if byte == 27 { escape = .start; continue }
                if byte == 13 { carriageReturn = true; continue }
                if carriageReturn && byte != 10 {
                    while let tail = bytes.last, tail != 10 { bytes.removeLast() }
                }
                carriageReturn = false
                if byte == 8 {
                    while let tail = bytes.last, tail & 0xc0 == 0x80 { bytes.removeLast() }
                    if let tail = bytes.last, tail != 10 { bytes.removeLast() }
                } else if byte == 9 || byte == 10 || (byte >= 32 && byte != 127) {
                    bytes.append(byte)
                }
            }
        }
        if bytes.count > Self.limit {
            bytes.removeFirst(bytes.count - Self.limit)
            while let head = bytes.first, head & 0xc0 == 0x80 { bytes.removeFirst() }
            truncated = true
        }
    }
}
