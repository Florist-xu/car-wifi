import SwiftUI
import Network

final class Car: ObservableObject {
    @Published var status = "未连接"
    @Published var ready = false
    @Published var battery = "—"
    @Published var rawLevel = "—"
    @Published var rawFrame = "—"
    @Published var drops = [String]()
    /// Seconds between idle frames. Cloud Companion uses 0.2, Cloud Rover IV 0.3; 0 sends none.
    @Published var idlePace = 0.3
    private var heardAt = 0.0
    private var sentAt = 0.0
    @Published var armed = false
    @Published var light = false
    @Published var sharing = false
    @Published var token = ""
    @Published var host = ""
    let infrared = Infrared()
    var direction = 0
    var tilt = 0
    var owner = ""
    var deadline = 0.0
    var listener: NWListener?
    private var connection: NWConnection?
    private var timer: Timer?
    private var buffer = [UInt8]()
    private var gauge = BatteryGauge()
    private var step = 0
    private var moving = false

    func connect(_ ip: String) {
        close()
        guard IPv4Address(ip) != nil else { status = "IP 格式错误"; return }
        host = ip
        status = "连接中"
        let socket = NWConnection(host: .init(ip), port: 80, using: .tcp)
        connection = socket
        socket.stateUpdateHandler = { [weak self, weak socket] state in
            guard let self, let socket, self.connection === socket else { return }
            switch state {
            case .ready:
                self.ready = true
                self.heardAt = ProcessInfo.processInfo.systemUptime
                self.status = "已连接"
                self.infrared.write = { [weak socket] in socket?.send(content: $0, completion: .idempotent) }
                self.read(socket)
                let tick = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in self?.tick() }
                self.timer = tick
                RunLoop.main.add(tick, forMode: .common)
            case .waiting(_), .failed(_): self.lost("控制连接失败")
            default: break
            }
        }
        socket.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
            if self.connection === socket && !self.ready { self.lost("控制端口 80 超时") }
        }
    }

    private func read(_ socket: NWConnection) {
        socket.receive(minimumIncompleteLength: 1, maximumLength: 512) { [weak self] data, _, done, error in
            guard let self, self.connection === socket else { return }
            guard !done, error == nil, let data else { self.lost("小车断开控制连接"); return }
            self.infrared.feed(data)
            self.buffer += data
            while self.buffer.count >= 9 {
                if self.buffer.starts(with: [1,85,146,7,1]) {
                    let label = self.gauge.sample(Int(self.buffer[5]), Int(self.buffer[6]),
                                                  moving: self.moving, at: ProcessInfo.processInfo.systemUptime)
                    if label != self.battery { self.battery = label }
                    let level = "\(self.buffer[5])%"
                    if level != self.rawLevel { self.rawLevel = level }
                    let frame = self.buffer.prefix(9).map { String(format: "%02X", $0) }.joined(separator: " ")
                    if frame != self.rawFrame { self.rawFrame = frame }
                    self.heardAt = ProcessInfo.processInfo.systemUptime
                    self.buffer.removeFirst(9)
                } else { self.buffer.removeFirst() }
            }
            self.read(socket)
        }
    }

    private func tick() {
        // A car that reboots may never close the socket; five silent seconds count as lost.
        let now = ProcessInfo.processInfo.systemUptime
        if idlePace == 0 && !armed && !sharing { heardAt = now; return }
        if rawFrame != "—" && now - heardAt > 5 {
            lost("小车 5 秒没有回传")
            return
        }
        let idle = direction == 0 && tilt == 0 && !sharing
        if now - sentAt >= (idle ? max(idlePace, 0.2) : 0.2) - 0.02 { send() }
    }

    /// Keeps the reason and time, so repeated restarts of the car can be seen.
    private func lost(_ reason: String) {
        close()
        status = reason
        drops = Array((drops + [Date().formatted(date: .omitted, time: .standard) + " " + reason]).suffix(5))
    }

    func stop() {
        direction = 0
        tilt = 0
        step = 0
        send()
    }

    func send() {
        guard ready, !infrared.holdsLine else { return }
        if sharing && ProcessInfo.processInfo.systemUptime >= deadline {
            direction = 0
            tilt = 0
            owner = ""
        }
        sentAt = ProcessInfo.processInfo.systemUptime
        let wheels: [(UInt8,UInt8)] = [(0,0),(1,2),(0,0),(1,1),(0,0),(2,1),(0,0),(2,2),(0,0)]
        let straight = [0,1,3,3,3,5,7,7,7]
        let turn = [0,1,1,3,5,5,5,7,1]
        let active = armed || sharing
        let d = active ? direction : 0
        let (l,r) = wheels[(step % 4 == 3 ? turn : straight)[d]]
        step = d == 0 ? 0 : step + 1
        moving = d != 0
        var bytes: [UInt8] = [1,85,146,9,1,l,active ? UInt8(tilt) : 0,r,0,light ? 1 : 0]
        bytes.append(bytes.dropFirst(3).reduce(0, ^))
        connection?.send(content: Data(bytes), completion: .idempotent)
    }

    func close() {
        timer?.invalidate()
        armed = false
        infrared.cancel()
        infrared.write = { _ in }
        light = false
        share(false)
        let old = connection
        connection = nil
        ready = false
        old?.send(content: nil, contentContext: .finalMessage, isComplete: true,
                  completion: .contentProcessed { _ in old?.cancel() })
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { old?.cancel() }
        buffer = []
        gauge = BatteryGauge()
        status = "未连接"
        battery = "—"
        rawLevel = "—"
        rawFrame = "—"
        moving = false
    }
}
