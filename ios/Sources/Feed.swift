import MobileVLCKit
import SwiftUI

/// Keeps recent player messages that explain a black screen. Called from player threads.
final class PlayerLog: NSObject, VLCLogging {
    var level = VLCLogLevel(rawValue: 3)!
    private let lock = NSLock()
    private var lines = [String]()

    func handleMessage(_ message: String, logLevel: VLCLogLevel, context: VLCLogContext?) {
        guard logLevel.rawValue <= 1 || message.contains("live555") || message.contains("RTP subsession") else { return }
        guard !["uthorization", "does not exist", "too late", "too early", "DEPRECATED", "configured with"].contains(where: message.contains) else { return }
        let safe = message.replacingOccurrences(of: "//[^@/ ]*@", with: "//", options: .regularExpression)
        add("vlc: \(safe)")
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

/// Opens the car's video: our own RTSP-over-TCP player first, VLC over UDP as a fallback, then the VGA stream.
final class Feed: ObservableObject {
    private enum Way: String, CaseIterable {
        case native = "原生 720P", vlc = "VLC 720P", nativeSmall = "原生 VGA", vlcSmall = "VLC VGA"
        var usesVLC: Bool { self == .vlc || self == .vlcSmall }
        var path: String { self == .native || self == .vlc ? "/cam1/h264" : "/cam1/h264-1" }
    }

    @Published var message = ""
    @Published var needsPassword = false
    let view = UIView()
    private let picture = PictureView()
    private let canvas = UIView()
    private let speaker = Speaker()
    private let log = PlayerLog()
    private var player: VLCMediaPlayer?
    private var client: RtspClient?
    private var timer: Timer?
    private var host = ""
    private var password = ""
    private var muted = true
    private var way = Way.native
    private var waited = 0
    private var bytes = 0
    private var lastShown = 0
    private var sdp = ""

    init() {
        view.backgroundColor = .black
        view.clipsToBounds = true
        for part in [canvas, picture] {
            part.frame = view.bounds
            part.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.addSubview(part)
        }
        VLCLibrary.shared().loggers = [log]
    }

    var report: String {
        "视频 \(message.isEmpty ? "正常" : message)\n\(way.rawValue) \(traffic)\n\(sdp)\n\(log.text)"
    }

    private var traffic: String {
        if let stats = player?.media?.statistics {
            return "解码 \(stats.decodedVideo)，显示 \(stats.displayedPictures)"
        }
        return "收到 \(bytes / 1024) KB，显示 \(picture.shown) 帧"
    }

    func start(_ host: String, _ password: String) {
        stop()
        self.host = host
        self.password = password
        open(.native)
    }

    func stop() {
        halt()
        message = ""
        needsPassword = false
    }

    func mute(_ value: Bool) {
        muted = value
        player?.audio?.volume = value ? 0 : 100
        speaker.set(!value && client != nil)
    }

    private func halt() {
        timer?.invalidate()
        timer = nil
        client?.cancel()
        client = nil
        speaker.set(false)
        player?.stop()
        player?.drawable = nil
        player = nil
    }

    private func open(_ next: Way) {
        halt()
        way = next
        waited = 0
        bytes = 0
        lastShown = 0
        log.add("== \(way.rawValue)")
        picture.reset()
        picture.isHidden = way.usesVLC
        if way.usesVLC { playVLC() } else { playNative() }
        progress()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
    }

    private func playNative() {
        let next = RtspClient(host: host, path: way.path, password: password, plays: true) { [weak self] result in
            self?.checked(result)
        }
        client = next
        next.onLog = { [log] in log.add($0) }
        next.onEnd = { [weak self, weak next] reason in
            guard let self, let next, self.client === next else { return }
            self.log.add("end \(reason)")
            self.advance()
        }
        var pictures = H264Assembler()
        next.onPacket = { [weak self, weak next] track, packet in
            let ready = track.video ? pictures.add(packet) : []
            DispatchQueue.main.async {
                guard let self, let next, self.client === next else { return }
                self.bytes += packet.payload.count
                if track.video {
                    ready.forEach(self.picture.show)
                } else if packet.type == track.type {
                    self.speaker.play(packet.payload, alaw: track.codec == "PCMA")
                }
            }
        }
        next.start()
    }

    private func checked(_ result: RtspResult) {
        switch result {
        case .ok:
            sdp = client?.sdp ?? ""
            picture.reset(RtspClient.tracks(sdp).first(where: \.video)?.sets ?? [])
            speaker.set(!muted)
        case .needsPassword, .wrongPassword:
            halt()
            message = result == .needsPassword ? "视频需要小车 admin 密码" : "视频密码不正确"
            needsPassword = true
        case .noVideo: retry("小车没有提供视频轨道")
        case .refused(let code): retry("小车拒绝视频请求（\(code)）")
        case .closed: retry("小车的视频服务没有启动（554 拒绝连接）")
        case .timeout: retry("视频端口 554 超时")
        case .dropped: retry("小车中断了视频连接")
        case .garbled: advance()
        }
    }

    /// The camera may still be starting, so keep asking without hammering it.
    private func retry(_ reason: String) {
        halt()
        log.add(reason)
        message = reason + "，5 秒后重试"
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.open(self.way == .nativeSmall ? .native : self.way)
        }
    }

    private func advance() {
        log.add(traffic)
        let all = Way.allCases
        open(all[(all.firstIndex(of: way)! + 1) % all.count])
    }

    private func playVLC() {
        var url = URLComponents()
        url.scheme = "rtsp"
        url.host = host
        url.port = 554
        url.path = way.path
        if !password.isEmpty { url.user = "admin"; url.password = password }
        let media: VLCMedia = VLCMedia(url: url.url!)
        media.addOption(":network-caching=300")
        let next = VLCMediaPlayer()
        next.drawable = canvas
        next.media = media
        player = next
        next.play()
    }

    private func progress() {
        message = "正在打开视频（\(way.rawValue)）\n\(traffic)"
    }

    private func tick() {
        let good: Bool
        if let player {
            good = player.hasVideoOut && ![.error, .ended, .stopped].contains(player.state)
            if good { player.audio?.volume = muted ? 0 : 100 }
        } else {
            good = picture.shown > lastShown
            lastShown = picture.shown
        }
        if good {
            waited = 0
            if !message.isEmpty { message = "" }
            return
        }
        waited += 1
        if waited > 3 { progress() }
        // A picture that was playing and froze restarts the same way; one that never came tries the next.
        if waited >= 12 { picture.shown > 0 ? open(way) : advance() }
    }
}

struct Camera: UIViewRepresentable {
    let feed: Feed
    func makeUIView(context: Context) -> UIView { feed.view }
    func updateUIView(_ view: UIView, context: Context) {}
}
