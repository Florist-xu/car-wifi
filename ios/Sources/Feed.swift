import MobileVLCKit
import SwiftUI

/// Keeps recent player messages that explain a black screen. Called from player threads.
final class PlayerLog: NSObject, VLCLogging {
    var level = VLCLogLevel(rawValue: 3)!
    private let lock = NSLock()
    private var lines = [String]()

    func handleMessage(_ message: String, logLevel: VLCLogLevel, context: VLCLogContext?) {
        let module = context?.module ?? ""
        guard logLevel.rawValue <= 1 || module.contains("live555") || module.contains("toolbox") else { return }
        guard !message.contains("uthorization") else { return }
        let safe = message.replacingOccurrences(of: "//[^@/ ]*@", with: "//", options: .regularExpression)
        add("\(module): \(safe)")
    }

    func add(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        if lines.last != line { lines.append(line) }
        if lines.count > 60 { lines.removeFirst() }
    }

    var text: String {
        lock.lock()
        defer { lock.unlock() }
        return lines.joined(separator: "\n")
    }
}

/// Owns the video player: checks access first, then plays over UDP
/// (what the original app uses on a local network) and falls back to TCP.
final class Feed: ObservableObject {
    @Published var message = ""
    @Published var needsPassword = false
    let view = UIView()
    private var player: VLCMediaPlayer?
    private var probe: RtspProbe?
    private var timer: Timer?
    private var host = ""
    private var password = ""
    private var muted = true
    private var udp = true
    private var waited = 0
    private var sub = false      // the smaller VGA stream
    private let log = PlayerLog()
    private var sdp = ""

    init() {
        view.backgroundColor = .black
        view.clipsToBounds = true
        VLCLibrary.shared().loggers = [log]
    }

    var report: String {
        "视频 \(message.isEmpty ? "正常" : message)\n\(traffic)\n\(sdp)\n\(log.text)"
    }

    private var traffic: String {
        guard let stats = player?.media?.statistics else { return "未开始播放" }
        return "收到 \(stats.readBytes / 1024) KB，解码 \(stats.decodedVideo)，显示 \(stats.displayedPictures)"
    }

    func start(_ host: String, _ password: String) {
        stop()
        self.host = host
        self.password = password
        udp = true
        sub = false
        check()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        probe?.cancel()
        probe = nil
        player?.stop()
        player?.drawable = nil
        player = nil
        message = ""
        needsPassword = false
    }

    func mute(_ value: Bool) {
        muted = value
        player?.audio?.volume = value ? 0 : 100
    }

    private func check(_ last: String? = nil) {
        message = last.map { $0 + "，正在重试…" } ?? "正在检查视频…"
        let next = RtspProbe(host: host, password: password) { [weak self] result in
            guard let self else { return }
            self.sdp = self.probe?.description ?? ""
            switch result {
            case .ok: self.play()
            case .needsPassword: self.message = "视频需要小车 admin 密码"; self.needsPassword = true
            case .wrongPassword: self.message = "视频密码不正确"; self.needsPassword = true
            case .noVideo: self.message = "小车没有提供视频轨道"
            case .refused(let code): self.message = "小车拒绝视频请求（\(code)）"
            case .closed: self.retry("小车的视频服务没有启动（554 拒绝连接）")
            case .timeout: self.retry("视频端口 554 超时")
            case .dropped: self.retry("小车中断了视频连接")
            case .garbled: self.play()     // let the player try an unusual reply
            }
        }
        probe = next
        next.start()
    }

    /// The camera may still be starting, so keep asking without hammering it.
    private func retry(_ reason: String) {
        message = reason + "，5 秒后重试"
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: false) { [weak self] _ in self?.check(reason) }
    }

    private func play() {
        timer?.invalidate()
        player?.stop()
        log.add("== \(udp ? "UDP" : "TCP") \(sub ? "VGA" : "720P")")
        progress()
        waited = 0
        var url = URLComponents()
        url.scheme = "rtsp"
        url.host = host
        url.port = 554
        url.path = sub ? "/cam1/h264-1" : "/cam1/h264"
        if !password.isEmpty { url.user = "admin"; url.password = password }
        let media: VLCMedia = VLCMedia(url: url.url!)
        if !udp { media.addOption(":rtsp-tcp") }
        media.addOption(":network-caching=300")
        let next = VLCMediaPlayer()
        next.drawable = view
        next.media = media
        player = next
        next.play()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
    }

    private func progress() {
        message = "正在打开视频（\(udp ? "UDP" : "TCP") \(sub ? "VGA" : "720P")）\n\(traffic)"
    }

    private func tick() {
        guard let player else { return }
        let broken = player.state == .error || player.state == .ended || player.state == .stopped
        if player.hasVideoOut && !broken {
            waited = 0
            if !message.isEmpty { message = "" }
            player.audio?.volume = muted ? 0 : 100
            return
        }
        waited += 1
        progress()
        if waited >= 15 || (broken && waited >= 4) {
            log.add(traffic)
            if !udp { sub.toggle() }     // UDP 720P, TCP 720P, UDP VGA, TCP VGA
            udp.toggle()
            play()
        }
    }
}

struct Camera: UIViewRepresentable {
    let feed: Feed
    func makeUIView(context: Context) -> UIView { feed.view }
    func updateUIView(_ view: UIView, context: Context) {}
}
