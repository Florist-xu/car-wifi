import SwiftUI
import MobileVLCKit

@main
struct Rover: App {
    var body: some Scene { WindowGroup { Console() } }
}

struct Console: View {
    @StateObject private var car = Car()
    @AppStorage("ip") var ip = "192.168.100.1"
    @State private var password = ""
    @State private var muted = true
    @State private var settings = false
    @State private var offset = CGSize.zero
    @Environment(\.scenePhase) var phase

    var body: some View {
        GeometryReader { geo in
            let wide = geo.size.width > geo.size.height
            VStack(spacing: 12) {
                HStack(spacing: 12) {
                    Image(systemName: "car.side.fill").foregroundStyle(.mint)
                    Text("小车遥控").bold()
                    Spacer()
                    Circle().fill(car.ready ? Color.mint : .orange).frame(width: 7)
                    Text(car.status)
                    Text(car.battery).monospacedDigit()
                    Button { settings = true } label: { Image(systemName: "slider.horizontal.3").frame(width: 44,height: 44) }
                }.font(.subheadline)
                let layout = wide ? AnyLayout(HStackLayout(spacing: 18)) : AnyLayout(VStackLayout(spacing: 18))
                layout {
                    ZStack {
                        Color.black
                        if car.ready {
                            Camera(host: car.host, password: password, muted: muted)
                        } else {
                            VStack(spacing: 16) {
                                Image(systemName: "viewfinder").font(.system(size: 44, weight: .thin))
                                Text(ip).font(.system(.body, design: .monospaced))
                                Button("连接小车") { car.connect(ip) }.buttonStyle(.borderedProminent)
                            }
                        }
                    }.clipShape(RoundedRectangle(cornerRadius: 22))
                    VStack(spacing: 12) {
                        HStack {
                            Button { muted.toggle() } label: { Label(muted ? "静音" : "监听", systemImage: muted ? "speaker.slash" : "speaker.wave.2") }
                            Spacer()
                            Button { car.light.toggle(); car.send() } label: { Label("车灯", systemImage: car.light ? "lightbulb.fill" : "lightbulb") }
                            Spacer()
                            Button("急停", role: .destructive) { reset() }.buttonStyle(.bordered)
                        }.disabled(!car.ready)
                        if car.sharing {
                            Text("网页遥控中 · \(car.token)").monospaced()
                            Button("收回控制权") { reset() }
                        } else {
                            HStack(spacing: 32) {
                                stick(wide ? min(160, max(96,geo.size.height - 190)) : min(212,geo.size.width * 0.54))
                                VStack {
                                    pitch(1)
                                    Text("镜头").font(.caption).foregroundStyle(.secondary)
                                    pitch(2)
                                }.background(.white.opacity(0.06), in: Capsule())
                            }.disabled(!car.armed)
                            Toggle("解锁驾驶", isOn: $car.armed).disabled(!car.ready)
                        }
                    }.frame(width: wide ? 265 : nil)
                }
            }.padding(.horizontal, 16).padding(.bottom, 10)
        }
        .background(Color(red: 0.045, green: 0.08, blue: 0.095).ignoresSafeArea())
        .preferredColorScheme(.dark).tint(.mint)
        .onChange(of: car.armed) { if !$0 { offset = .zero; car.stop() } }
        .onChange(of: phase) { if $0 != .active { reset() }; if $0 == .background { car.close() } }
        .onChange(of: settings) { if $0 { car.armed = false; car.stop() } }
        .sheet(isPresented: $settings) {
            NavigationStack {
                Form {
                    Section("小车连接") {
                        TextField("IPv4", text: $ip).keyboardType(.decimalPad)
                        SecureField("admin 密码（仅本次运行）", text: $password)
                    }.disabled(car.ready)
                    Button(car.ready ? "断开连接" : "连接") {
                        if car.ready { car.close() } else { car.connect(ip) }
                        settings = false
                    }
                    Section("仅限可信 Wi-Fi") {
                        Toggle("网页遥控 · 8090", isOn: Binding(get: { car.sharing }, set: car.share)).disabled(!car.ready)
                        if car.sharing {
                            Text("http://手机局域网IP:8090")
                            Text("访问码  \(car.token)").monospaced()
                        }
                        Text("开启后由网页接管驾驶。HTTP 明文传输，离开应用即关闭。").font(.footnote)
                    }
                }.navigationTitle("连接与共享").toolbar { Button("完成") { settings = false } }
            }
        }
    }

    func reset() { offset = .zero; car.share(false) }

    func pitch(_ t: Int) -> some View {
        Image(systemName: t == 1 ? "chevron.up" : "chevron.down").frame(width: 60,height: 44).contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { _ in
                if car.armed && car.tilt != t { car.tilt = t; car.send() }
            }.onEnded { _ in car.tilt = 0; car.send() })
    }

    func stick(_ size: CGFloat) -> some View {
        ZStack {
            Circle().fill(.white.opacity(0.045))
            Circle().stroke(.white.opacity(0.25), style: StrokeStyle(lineWidth: 5, dash: [1,6]))
            ForEach(0..<8) { i in
                Image(systemName: "chevron.up").font(.caption).offset(y: -size*0.39).rotationEffect(.degrees(Double(i)*45))
            }
            Circle().fill(car.armed ? Color.mint : .gray).frame(width: size*0.42)
                .overlay(Image(systemName: car.armed ? "scope" : "lock.fill").foregroundStyle(.black)).offset(offset)
        }.frame(width: size,height: size).contentShape(Circle())
        .gesture(DragGesture(minimumDistance: 0).onChanged { event in
            guard car.armed else { return }
            let x = event.location.x - size/2
            let y = event.location.y - size/2
            let length = hypot(x,y)
            let scale = min(1,size*0.28/max(1,length))
            offset = CGSize(width:x*scale,height:y*scale)
            let d = length < size*0.1 ? 0 : (Int(round(atan2(-y,x)*4 / CGFloat.pi))+8)%8+1
            if car.direction != d { car.direction = d; car.send() }
        }.onEnded { _ in
            withAnimation(.spring()) { offset = .zero }
            car.direction = 0
            car.send()
        })
    }
}

struct Camera: UIViewRepresentable {
    let host: String
    let password: String
    let muted: Bool
    func makeCoordinator() -> VLCMediaPlayer { VLCMediaPlayer() }
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.clipsToBounds = true
        let player = context.coordinator
        player.drawable = view
        var url = URLComponents(string: "rtsp://\(host):554/cam1/h264")!
        if !password.isEmpty { url.user = "admin"; url.password = password }
        let media: VLCMedia = VLCMedia(url: url.url!)
        media.addOption(":rtsp-tcp")
        media.addOption(":network-caching=250")
        player.media = media
        player.play()
        return view
    }
    func updateUIView(_ view: UIView, context: Context) {
        context.coordinator.audio?.volume = muted ? 0 : 100
    }
    static func dismantleUIView(_ view: UIView, coordinator: VLCMediaPlayer) {
        coordinator.stop()
        coordinator.drawable = nil
    }
}
