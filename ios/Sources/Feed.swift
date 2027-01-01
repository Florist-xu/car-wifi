import MobileVLCKit
import SwiftUI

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

    init() {
        view.backgroundColor = .black
        view.clipsToBounds = true
    }

    func start(_ host: String, _ password: String) {
        stop()
        self.host = host
        self.password = password
        udp = true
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
        message = "正在打开视频（\(udp ? "UDP" : "TCP")）…"
        waited = 0
        var url = URLComponents()
        url.scheme = "rtsp"
        url.host = host
        url.port = 554
        url.path = "/cam1/h264"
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
        if waited >= 12 || (broken && waited >= 3) {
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
