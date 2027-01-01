import CryptoKit
import Foundation
import Network

enum RtspResult: Equatable { case ok, needsPassword, wrongPassword, noVideo, refused(Int), closed, timeout, dropped, garbled }

/// Minimal RTSP client that carries RTP inside the TCP connection, as ffmpeg does for the web version.
/// It always checks access with DESCRIBE, and goes on to SETUP and PLAY only when `plays` is set.
final class RtspClient {
    struct Track { var video: Bool; var control: String; var codec: String; var type: Int; var sets: [Data] }

    /// Called on the client's own queue.
    var onPacket: ((Track, Rtp) -> Void)?
    /// Called on the main queue once playing has failed or stopped.
    var onEnd: ((String) -> Void)?
    var onLog: ((String) -> Void)?
    private(set) var sdp = ""

    private let queue = DispatchQueue(label: "rtsp")
    private let socket: NWConnection
    private let url: String
    private let password: String
    private let plays: Bool
    private var done: ((RtspResult) -> Void)?
    private var buffer = Data()
    private var live = true
    private var cseq = 0
    private var request = (method: "", url: "", extra: "")
    private var retried = false
    private var offers = [String]()
    private var session = ""
    private var tracks = [Track]()
    private var base = ""
    private var setups = 0
    private var channels = [Int]()
    private var playing = false
    private var keepAlive: DispatchSourceTimer?

    init(host: String, port: UInt16 = 554, path: String = "/cam1/h264", password: String, plays: Bool = false,
         done: @escaping (RtspResult) -> Void) {
        socket = NWConnection(host: .init(host), port: .init(rawValue: port)!, using: .tcp)
        url = "rtsp://\(host):\(port)\(path)"
        self.password = password
        self.plays = plays
        self.done = done
    }

    func start() {
        socket.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.send("DESCRIBE", self.url, "Accept: application/sdp\r\n")
                self.receive()
            case .waiting(let error), .failed(let error):
                if case .posix(.ECONNREFUSED) = error { self.finish(.closed) }
                else if case .failed = state { self.finish(.dropped) }
            default: break
            }
        }
        socket.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 6) { [weak self] in
            guard let self, self.done != nil else { return }
            self.finish(.timeout)
        }
    }

    func cancel() {
        queue.async { [self] in
            if playing { send("TEARDOWN", base, "") }
            shut()
        }
    }

    private func shut() {
        live = false
        done = nil
        keepAlive?.cancel()
        keepAlive = nil
        onPacket = nil
        socket.send(content: nil, contentContext: .finalMessage, isComplete: true,
                    completion: .contentProcessed { [socket] _ in socket.cancel() })
    }

    /// Before the check has finished this reports its result; afterwards it reports why playing ended.
    private func finish(_ result: RtspResult) {
        guard live else { return }
        let first = done
        let end = onEnd
        if !(result == .ok && plays) { shut() }
        done = nil
        DispatchQueue.main.async {
            if let first { first(result) } else { end?("\(result)") }
        }
    }

    private func send(_ method: String, _ target: String, _ extra: String) {
        request = (method, target, extra)
        cseq += 1
        var text = "\(method) \(target) RTSP/1.0\r\nCSeq: \(cseq)\r\nUser-Agent: Rover\r\n\(extra)"
        if !session.isEmpty { text += "Session: \(session)\r\n" }
        if let auth = Self.authorize(offers, password: password, method: method, url: target) {
            text += "Authorization: \(auth)\r\n"
        }
        onLog?("> \(method) \(target)")
        socket.send(content: Data((text + "\r\n").utf8), completion: .idempotent)
    }

    private func receive() {
        socket.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, end, error in
            guard let self, self.live else { return }
            self.buffer += data ?? Data()
            self.consume()
            guard self.live else { return }
            if end || error != nil { self.finish(self.buffer.isEmpty ? .dropped : .garbled) }
            else if self.buffer.count > 2_000_000 { self.finish(.garbled) }
            else { self.receive() }
        }
    }

    private func consume() {
        var rest = buffer[...]
        while live, let first = rest.first {
            if first == 0x24 {          // "$", channel, length: one RTP packet
                guard rest.count >= 4 else { break }
                let i = rest.startIndex
                let size = Int(rest[i + 2]) << 8 | Int(rest[i + 3])
                guard rest.count >= 4 + size else { break }
                let channel = Int(rest[i + 1])
                if let track = channels.firstIndex(of: channel), let packet = Rtp(Data(rest[(i + 4)..<(i + 4 + size)])) {
                    onPacket?(tracks[track], packet)
                }
                rest = rest.dropFirst(4 + size)
            } else {
                guard let reply = Self.parse(Data(rest)) else {
                    // Lost framing would otherwise stall the stream for good.
                    if playing, rest.count > 8192, let next = rest.firstIndex(of: 0x24) { rest = rest[next...]; continue }
                    break
                }
                rest = rest.dropFirst(reply.size)
                handle(reply)
            }
        }
        buffer = Data(rest)
    }

    private func handle(_ reply: Reply) {
        onLog?("< \(reply.code) \(request.method)")
        if request.method == "OPTIONS" {        // keep-alive; only refresh the login
            if reply.code == 401 { offers = reply.values("www-authenticate") }
            return
        }
        if reply.code == 401 {
            if password.isEmpty { return finish(.needsPassword) }
            offers = reply.values("www-authenticate")
            guard !retried, Self.authorize(offers, password: password, method: "", url: "") != nil else {
                return finish(.wrongPassword)
            }
            retried = true
            return send(request.method, request.url, request.extra)
        }
        guard reply.code == 200 else { return finish(.refused(reply.code)) }
        retried = false
        switch request.method {
        case "DESCRIBE":
            sdp = reply.body
            base = reply.values("content-base").first ?? url
            let all = Self.tracks(sdp)
            tracks = Array(all.filter(\.video).prefix(1) + all.filter { !$0.video && ["PCMU", "PCMA"].contains($0.codec) }.prefix(1))
            guard tracks.first?.video == true else { return finish(.noVideo) }
            finish(.ok)
            if plays { setup() }
        case "SETUP":
            session = (reply.values("session").first ?? session).components(separatedBy: ";")[0]
            let given = reply.values("transport").first?.components(separatedBy: "interleaved=").dropFirst().first
            channels.append(given.flatMap { Int($0.prefix { $0.isNumber }) } ?? setups * 2)
            setups += 1
            setup()
        case "PLAY":
            playing = true
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 20, repeating: 20)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                self.send("OPTIONS", self.base, "")
            }
            timer.resume()
            keepAlive = timer
        default: break
        }
    }

    private func setup() {
        guard setups < tracks.count else { return send("PLAY", base, "Range: npt=0.000-\r\n") }
        let control = tracks[setups].control
        let target = control.hasPrefix("rtsp://") ? control
            : control.isEmpty || control == "*" ? base : base + (base.hasSuffix("/") ? "" : "/") + control
        send("SETUP", target, "Transport: RTP/AVP/TCP;unicast;interleaved=\(setups * 2)-\(setups * 2 + 1)\r\n")
    }

    struct Reply {
        var code: Int, headers: [String], body: String, size: Int
        func values(_ name: String) -> [String] {
            headers.filter { $0.lowercased().hasPrefix(name + ":") }
                .map { $0.dropFirst(name.count + 1).trimmingCharacters(in: .whitespaces) }
        }
    }

    /// Returns nil until the headers and the whole body have arrived.
    static func parse(_ data: Data) -> Reply? {
        guard let split = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let lines = String(decoding: data[..<split.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let first = lines[0].split(separator: " ")
        var reply = Reply(code: first.count > 1 ? Int(first[1]) ?? 0 : 0, headers: Array(lines.dropFirst()), body: "", size: 0)
        let length = reply.values("content-length").first.flatMap { Int($0) } ?? 0
        let body = data[split.upperBound...]
        guard length >= 0, body.count >= length else { return nil }
        reply.body = String(decoding: body.prefix(length), as: UTF8.self)
        reply.size = split.upperBound - data.startIndex + length
        return reply
    }

    static func tracks(_ sdp: String) -> [Track] {
        var found = [Track]()
        for line in sdp.components(separatedBy: .newlines) {
            if line.hasPrefix("m=") {
                let type = Int(line.split(separator: " ").last ?? "") ?? -1
                found.append(Track(video: line.hasPrefix("m=video"), control: "",
                                   codec: type == 0 ? "PCMU" : type == 8 ? "PCMA" : "", type: type, sets: []))
            }
            guard let last = found.indices.last else { continue }
            if line.hasPrefix("a=control:") { found[last].control = String(line.dropFirst(10)) }
            if line.hasPrefix("a=rtpmap:"), let name = line.split(separator: " ").last {
                found[last].codec = name.split(separator: "/")[0].uppercased()
            }
            if let sets = line.range(of: "sprop-parameter-sets=") {
                found[last].sets = line[sets.upperBound...].prefix { $0 != ";" && $0 != " " }
                    .split(separator: ",").compactMap { Data(base64Encoded: String($0)) }
            }
        }
        return found
    }

    static func authorize(_ offers: [String], password: String, method: String, url: String) -> String? {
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
            let response = md5("\(md5("admin:\(realm):\(password)")):\(nonce):\(md5("\(method):\(url)"))")
            return "Digest username=\"admin\", realm=\"\(realm)\", nonce=\"\(nonce)\", uri=\"\(url)\", response=\"\(response)\""
        }
        guard offers.contains(where: { $0.lowercased().hasPrefix("basic") }) else { return nil }
        return "Basic " + Data("admin:\(password)".utf8).base64EncodedString()
    }
}

struct Rtp {
    let type: Int, marker: Bool, time: UInt32, payload: Data

    init?(_ data: Data) {
        guard data.count > 12, data[0] >> 6 == 2 else { return nil }
        var start = 12 + Int(data[0] & 15) * 4
        if data[0] & 16 != 0 {
            guard data.count >= start + 4 else { return nil }
            start += 4 + (Int(data[start + 2]) << 8 | Int(data[start + 3])) * 4
        }
        let padding = data[0] & 32 != 0 ? Int(data[data.count - 1]) : 0
        guard data.count - padding > start else { return nil }
        type = Int(data[1] & 127)
        marker = data[1] & 128 != 0
        time = data[4..<8].reduce(0) { $0 << 8 | UInt32($1) }
        payload = Data(data[start..<(data.count - padding)])
    }
}

/// Rebuilds H.264 units from RTP (RFC 6184) and groups them into pictures.
struct H264Assembler {
    private var units = [Data]()
    private var partial = Data()
    private var time: UInt32?

    mutating func add(_ packet: Rtp) -> [[Data]] {
        var pictures = [[Data]]()
        if let time, time != packet.time, !units.isEmpty { pictures.append(units); units = [] }
        time = packet.time
        let p = packet.payload
        switch p[0] & 31 {
        case 1...23: units.append(p)
        case 24:                                        // several units in one packet
            var i = 1
            while i + 2 < p.count {
                let size = Int(p[i]) << 8 | Int(p[i + 1])
                guard size > 0, i + 2 + size <= p.count else { break }
                units.append(Data(p[(i + 2)..<(i + 2 + size)]))
                i += 2 + size
            }
        case 28 where p.count > 2:                      // one unit over several packets
            if p[1] & 128 != 0 { partial = Data([p[0] & 0xE0 | p[1] & 31]) }
            guard !partial.isEmpty else { break }
            partial += p[2...]
            if p[1] & 64 != 0 { units.append(partial); partial = Data() }
        default: break
        }
        if packet.marker, !units.isEmpty { pictures.append(units); units = [] }
        return pictures
    }
}
