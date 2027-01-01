import CryptoKit
import Foundation
import Network

enum RtspResult: Equatable { case ok, needsPassword, wrongPassword, noVideo, refused(Int), closed, timeout, dropped, garbled }

/// Asks the car to describe its stream, so a black screen has a stated reason.
final class RtspProbe {
    private let socket: NWConnection
    private let url: String
    private let password: String
    private var done: ((RtspResult) -> Void)?
    private var buffer = Data()
    private var tried = false
    private(set) var description = ""

    init(host: String, port: UInt16 = 554, password: String, done: @escaping (RtspResult) -> Void) {
        socket = NWConnection(host: .init(host), port: .init(rawValue: port)!, using: .tcp)
        url = "rtsp://\(host):\(port)/cam1/h264"
        self.password = password
        self.done = done
    }

    func start() {
        socket.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: self?.describe(nil)
            case .waiting(let error), .failed(let error):
                if case .posix(.ECONNREFUSED) = error { self?.finish(.closed) }
                else if case .failed = state { self?.finish(.dropped) }
            default: break
            }
        }
        socket.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in self?.finish(.timeout) }
    }

    func cancel() { done = nil; socket.cancel() }

    private func finish(_ result: RtspResult) {
        let callback = done
        cancel()
        callback?(result)
    }

    private func describe(_ authorization: String?) {
        buffer = Data()
        var text = "DESCRIBE \(url) RTSP/1.0\r\nCSeq: \(tried ? 2 : 1)\r\nAccept: application/sdp\r\n"
        if let authorization { text += "Authorization: \(authorization)\r\n" }
        socket.send(content: Data((text + "\r\n").utf8), completion: .idempotent)
        receive()
    }

    private func receive() {
        socket.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, end, error in
            guard let self, self.done != nil else { return }
            self.buffer += data ?? Data()
            if let (code, headers, body) = Self.parse(self.buffer) { self.handle(code, headers, body) }
            else if end || error != nil { self.finish(self.buffer.isEmpty ? .dropped : .garbled) }
            else if self.buffer.count > 65536 { self.finish(.garbled) }
            else { self.receive() }
        }
    }

    private func handle(_ code: Int, _ headers: [String], _ body: String) {
        if code == 200 { description = body }
        if code == 200 { return finish(body.contains("m=video") ? .ok : .noVideo) }
        guard code == 401 else { return finish(.refused(code)) }
        if password.isEmpty { return finish(.needsPassword) }
        let offers = headers.filter { $0.lowercased().hasPrefix("www-authenticate:") }
            .map { $0.dropFirst(17).trimmingCharacters(in: .whitespaces) }
        guard !tried, let answer = Self.authorize(offers, password: password, url: url) else {
            return finish(.wrongPassword)
        }
        tried = true
        describe(answer)
    }

    /// Returns nil until the headers and the whole body have arrived.
    static func parse(_ data: Data) -> (Int, [String], String)? {
        guard let split = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let lines = String(decoding: data[..<split.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let first = lines[0].split(separator: " ")
        guard first.count > 1, let code = Int(first[1]) else { return (0, [], "") }
        let length = lines.first { $0.lowercased().hasPrefix("content-length:") }
            .flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
        let body = data[split.upperBound...]
        guard body.count >= length else { return nil }
        return (code, Array(lines.dropFirst()), String(decoding: body, as: UTF8.self))
    }

    static func authorize(_ offers: [String], password: String, url: String) -> String? {
        if let digest = offers.first(where: { $0.lowercased().hasPrefix("digest") }) {
            func field(_ name: String) -> String? {
                guard let start = digest.range(of: name + "=\"", options: .caseInsensitive),
                      let end = digest[start.upperBound...].firstIndex(of: "\"") else { return nil }
                return String(digest[start.upperBound..<end])
            }
            func md5(_ text: String) -> String {
                Insecure.MD5.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
            }
            guard let realm = field("realm"), let nonce = field("nonce") else { return nil }
            let response = md5("\(md5("admin:\(realm):\(password)")):\(nonce):\(md5("DESCRIBE:\(url)"))")
            return "Digest username=\"admin\", realm=\"\(realm)\", nonce=\"\(nonce)\", uri=\"\(url)\", response=\"\(response)\""
        }
        guard offers.contains(where: { $0.lowercased().hasPrefix("basic") }) else { return nil }
        return "Basic " + Data("admin:\(password)".utf8).base64EncodedString()
    }
}
