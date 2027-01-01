import Foundation

/// Infrared learning and sending, as in the original Cloud Rover IV app. Codes are mark/space times in microseconds.
enum InfraredCode {
    static func command(_ body: [UInt8]) -> Data {
        let all = [9] + body + [UInt8](repeating: 0, count: max(0, 6 - body.count))
        return Data([1, 0x55, 0x92] + all + [all.reduce(0, ^)])
    }
    static let learn = command([4, 3, 1])
    static let cancel = command([4, 3, 2])

    /// A seven-byte reply: length, group 4, kind, two values, checksum.
    static func reply(_ kind: UInt8, _ a: UInt8, _ b: UInt8) -> Data {
        Data([0x92, 7, 4, kind, a, b, 7 ^ 4 ^ kind ^ a ^ b])
    }

    /// 38 kHz half periods (13 us), big endian, in packets of up to 252 bytes.
    static func packets(_ times: [Int]) -> (header: Data, packets: [Data], count: Int) {
        let bytes = times.flatMap { [UInt8(($0 / 13) >> 8 & 255), UInt8(($0 / 13) & 255)] }
        let header = command([4, 1, 38, UInt8(bytes.count >> 8), UInt8(bytes.count & 255)])
        let parts = stride(from: 0, to: bytes.count, by: 252).map { start -> Data in
            let part = bytes[start..<min(start + 252, bytes.count)]
            let size = UInt8(part.count + 3)
            return Data([1, 0x55, 0x92, size] + part + [part.reduce(size, ^)])
        }
        return (header, parts, bytes.count)
    }

    /// Learned data follows 01 55 as 16-bit units of 16 us and stops at zero; 01 55 92 starts an ordinary reply.
    static func decode(_ raw: Data) -> [Int]? {
        let b = [UInt8](raw)
        var i = 0
        while i + 3 < b.count {
            if b[i] == 1, b[i + 1] == 0x55 {
                if b[i + 2] == 0x92 { i += 9; continue }
                var times = [Int]()
                var j = i + 2
                while j + 1 < b.count, times.count < 511 {
                    let value = (Int(b[j]) << 8 | Int(b[j + 1])) * 16
                    if value == 0 { break }
                    times.append(value)
                    j += 2
                }
                return (10..<511).contains(times.count) ? times : nil
            }
            i += 1
        }
        return nil
    }
}

final class Infrared: ObservableObject {
    private enum Phase { case idle, asking, waiting, header, sending(Int), confirming }
    @Published private(set) var status = ""
    @Published private(set) var busy = false
    @Published private(set) var codes: [String: [Int]] = (UserDefaults.standard.dictionary(forKey: "infrared") as? [String: [Int]]) ?? [:] {
        didSet { UserDefaults.standard.set(codes, forKey: "infrared") }
    }
    private(set) var log = ""
    var write: (Data) -> Void = { _ in }
    /// Ordinary frames must not interrupt a code being sent.
    private(set) var holdsLine = false
    private var phase = Phase.idle
    private var name = ""
    private var heard = Data()
    private var outgoing = (header: Data(), packets: [Data](), count: 0)
    private var ticket = 0

    func learn(_ name: String) {
        guard !busy, !name.isEmpty else { return }
        self.name = name
        begin(.asking, "正在询问小车是否支持红外…", timeout: 4, "小车没有回应红外学习指令，可能没有红外功能")
        write(InfraredCode.learn)
    }

    func send(_ name: String) {
        guard !busy, let times = codes[name] else { return }
        outgoing = InfraredCode.packets(times)
        holdsLine = true
        begin(.header, "正在发送“\(name)”…", timeout: 5, "小车没有确认红外发送")
        // Let an ordinary frame already on its way be answered first.
        let mine = ticket
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [self] in if ticket == mine { write(outgoing.header) } }
    }

    func delete(_ name: String) { codes[name] = nil }

    func cancel() {
        if case .waiting = phase { write(InfraredCode.cancel) }
        finish("")
    }

    func feed(_ data: Data) {
        guard busy else { return }
        heard += data
        if heard.count > 8192 { finish("收到的数据过多，请重试"); return }
        switch phase {
        case .asking:
            guard let hit = heard.range(of: InfraredCode.reply(3, 1, 0)) else { return }
            heard = Data(heard[hit.upperBound...])
            begin(.waiting, "小车支持红外学习。请把遥控器对准车尾灯正中，按一下按键", timeout: 20, "没有学到按键，请靠近一些再试")
        case .waiting:
            guard let end = heard.range(of: InfraredCode.reply(3, 2, 0)) else { return }
            let raw = Data(heard[..<end.lowerBound])
            if let times = InfraredCode.decode(raw) {
                codes[name] = times
                finish("学习成功：“\(name)”，\(times.count) 个脉冲")
            } else {
                finish("收到的红外码不完整，请重试")
            }
            log = raw.prefix(600).map { String(format: "%02X", $0) }.joined()
        case .header, .sending:
            guard let hit = heard.range(of: InfraredCode.reply(1, 1, 0)) else { return }
            heard = Data(heard[hit.upperBound...])
            var next = 0
            if case .sending(let index) = phase { next = index + 1 }
            if next < outgoing.packets.count {
                phase = .sending(next)
                write(outgoing.packets[next])
            } else {
                phase = .confirming
                feed(Data())
            }
        case .confirming:
            let count = outgoing.count
            if heard.range(of: InfraredCode.reply(1, UInt8(count >> 8), UInt8(count & 255))) != nil { finish("已发送") }
        case .idle: break
        }
    }

    private func begin(_ next: Phase, _ text: String, timeout: Double, _ failure: String) {
        phase = next
        status = text
        busy = true
        if case .waiting = next {} else { heard = Data() }
        ticket += 1
        let mine = ticket
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
            guard let self, self.ticket == mine, self.busy else { return }
            if case .waiting = self.phase { self.write(InfraredCode.cancel) }
            self.finish(failure)
        }
    }

    private func finish(_ text: String) {
        if !heard.isEmpty { log = heard.prefix(600).map { String(format: "%02X", $0) }.joined() }
        ticket += 1
        phase = .idle
        busy = false
        holdsLine = false
        heard = Data()
        status = text
    }
}
