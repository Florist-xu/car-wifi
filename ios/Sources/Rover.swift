import SwiftUI

@main
struct Rover: App {
    var body: some Scene { WindowGroup { Console() } }
}

struct Console: View {
    @StateObject private var car = Car()
    @StateObject private var feed = Feed()
    @AppStorage("ip") var ip = "192.168.100.1"
    @State private var password = "admin"  // factory default
    @State private var muted = true
    @State private var settings = false
    @State private var asking = false
    @GestureState private var throttle = CGSize.zero
    @GestureState private var steering = CGSize.zero
    @Environment(\.scenePhase) var phase

    var body: some View {
        GeometryReader { geo in
            let size = min(212, geo.size.width * 0.22, geo.size.height - 142)
            VStack(spacing: 8) {
                HStack(spacing: 10) {
                    Circle().fill(car.ready ? Color.mint : .orange).frame(width: 7)
                    Text(car.status)
                    Text(car.battery).monospacedDigit().frame(width: 80, alignment: .leading)
                    Spacer()
                    Button { muted.toggle() } label: {
                        Image(systemName: muted ? "speaker.slash" : "speaker.wave.2").frame(width: 42,height: 44)
                    }.disabled(!car.ready).accessibilityLabel(muted ? "开启监听" : "静音")
                    Button { car.light.toggle(); car.send() } label: {
                        Image(systemName: car.light ? "lightbulb.fill" : "lightbulb").frame(width: 42,height: 44)
                    }.disabled(!car.ready).accessibilityLabel("车灯")
                    Button { settings = true } label: {
                        Image(systemName: "slider.horizontal.3").frame(width: 42,height: 44)
                    }.accessibilityLabel("设置")
                }.font(.subheadline)
                HStack(spacing: 14) {
                    stick(size, left: true)
                    display
                    stick(size, left: false)
                }
                HStack {
                    if car.sharing {
                        Text("网页遥控 · \(car.token)").monospaced()
                    } else {
                        Toggle("解锁驾驶", isOn: $car.armed).fixedSize()
                    }
                    Spacer()
                    Button(role: .destructive) { reset() } label: {
                        Label("急停", systemImage: "stop.fill").bold().frame(minWidth: 82,minHeight: 30)
                    }.buttonStyle(.borderedProminent).tint(.red)
                }.disabled(!car.ready)
            }.padding(.horizontal, 12).padding(.bottom, 6)
            .onChange(of: geo.size) { _ in car.armed = false; car.stop() }
        }
        .background(Color(red: 0.045, green: 0.08, blue: 0.095).ignoresSafeArea())
        .preferredColorScheme(.dark).tint(.mint)
        .onChange(of: car.armed) { if !$0 { car.stop() } }
        .onChange(of: car.ready) { if $0 { feed.start(car.host, password) } else { feed.stop() } }
        #if DEBUG
        .onAppear {     // used by the simulator check in the workflow
            guard UserDefaults.standard.bool(forKey: "autoconnect") else { return }
            car.connect(ip)
            Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
                let file = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                try? feed.report.write(to: file.appendingPathComponent("report.txt"), atomically: true, encoding: .utf8)
            }
        }
        #endif
        .onChange(of: muted) { feed.mute($0) }
        .onChange(of: asking) { if $0 { car.armed = false; car.stop() } }
        .alert("小车 admin 密码", isPresented: $asking) {
            SecureField("密码", text: $password)
            Button("打开视频") { if car.ready { feed.start(car.host, password) } }
            Button("取消", role: .cancel) {}
        } message: { Text("出厂默认是 admin。改过请填新密码，仅本次运行保留") }
        .onChange(of: throttle) { _ in drive() }
        .onChange(of: steering) { _ in drive() }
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
                    Section("红外遥控（实验）") {
                        NavigationLink("学习和发射家电遥控码") { InfraredPage(infrared: car.infrared) }.disabled(!car.ready)
                    }
                    Section("诊断") {
                        LabeledContent("小车原始电量", value: car.rawLevel)
                        LabeledContent("原始数据帧", value: car.rawFrame).monospaced()
                        LabeledContent("视频", value: !car.ready ? "未连接" : feed.message.isEmpty ? "正常" : feed.message)
                        Picker("空闲指令", selection: $car.idlePace) {
                            Text("0.2 秒").tag(0.2)
                            Text("0.3 秒").tag(0.3)
                            Text("暂停").tag(0.0)
                        }.pickerStyle(.segmented)
                        Text("排查小车异响用：未解锁时发送停止指令的间隔。解锁驾驶后照常发送。").font(.footnote)
                        ForEach(car.drops, id: \.self) { Text($0).font(.footnote) }
                        Button("复制诊断信息") {
                            UIPasteboard.general.string = "空闲指令 \(car.idlePace)\n电量 \(car.rawLevel)\n数据帧 \(car.rawFrame)\n\(car.drops.joined(separator: "\n"))\n\(feed.report)\n红外 \(car.infrared.status) \(car.infrared.log)"
                        }
                        Text("小车只上报百分比，不上报电压。与原厂 App 一样，行驶时不更新电量。").font(.footnote)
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

    private var display: some View {
        ZStack {
            Color.black
            if car.ready {
                Camera(feed: feed)
                if !feed.message.isEmpty {
                    VStack(spacing: 12) {
                        Text(feed.message).font(.callout).multilineTextAlignment(.center)
                        if feed.needsPassword {
                            Button("输入密码") { asking = true }.buttonStyle(.borderedProminent)
                        } else {
                            Button("重试") { feed.start(car.host, password) }.buttonStyle(.bordered)
                        }
                    }
                }
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "viewfinder").font(.title)
                    Text(ip).font(.system(.caption, design: .monospaced))
                    Button("连接小车") { car.connect(ip) }.buttonStyle(.borderedProminent)
                }
            }
        }.clipShape(RoundedRectangle(cornerRadius: 18))
         .overlay(RoundedRectangle(cornerRadius: 18).stroke(.white.opacity(0.14)))
    }

    func reset() { car.share(false) }

    private func drive() {
        guard car.armed, !car.sharing else { return }
        func axis(_ value: CGFloat) -> Int { value < -0.32 ? -1 : value > 0.32 ? 1 : 0 }
        let directions = [[4,3,2], [5,0,1], [6,7,8]]
        let d = directions[axis(throttle.height)+1][axis(steering.width)+1]
        let t = [1,0,2][axis(steering.height)+1]
        if car.direction != d || car.tilt != t {
            car.direction = d
            car.tilt = t
            car.send()
        }
    }

    private func stick(_ diameter: CGFloat, left: Bool) -> some View {
        let size = max(84, diameter)
        let input = left ? throttle : steering
        let travel = size * 0.29
        let color: Color = car.armed ? .mint : .gray
        return VStack(spacing: 8) {
            ZStack {
                Circle().fill(.white.opacity(0.055))
                Circle().stroke(.white.opacity(0.25), style: StrokeStyle(lineWidth: 4, dash: [1,6]))
                Capsule().fill(.black.opacity(0.55)).frame(width: size*0.13,height: size*0.62)
                if !left {
                    Capsule().fill(.black.opacity(0.55)).frame(width: size*0.62,height: size*0.13)
                }
                ForEach(0..<4) { i in
                    if !left || i.isMultiple(of: 2) {
                        Image(systemName: "chevron.up").font(.caption.bold())
                            .offset(y: -size*0.4).rotationEffect(.degrees(Double(i)*90))
                    }
                }
                Circle().fill(color.gradient).frame(width: size*0.38)
                    .overlay(Image(systemName: car.armed ? (left ? "arrow.up.and.down" : "move.3d") : "lock.fill").foregroundStyle(.black))
                    .shadow(color: .black.opacity(0.5), radius: 6, y: 4)
                    .offset(x: input.width*travel, y: input.height*travel)
                    .animation(input == .zero ? .easeOut(duration: 0.12) : nil, value: input)
            }.frame(width: size,height: size).contentShape(Circle())
            .gesture(DragGesture(minimumDistance: 0).updating(left ? $throttle : $steering) { event, value, _ in
                guard car.armed else { return }
                let x: CGFloat = left ? 0 : event.translation.width / travel
                let y = event.translation.height / travel
                let scale = max(1, hypot(x,y))
                value = CGSize(width: x/scale, height: y/scale)
            }).disabled(!car.armed)
            Text(left ? "↑ 前进   ↓ 后退" : "↔ 转向   ↕ 镜头").font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct InfraredPage: View {
    @ObservedObject var infrared: Infrared
    @State private var name = ""

    var body: some View {
        Form {
            Section {
                TextField("按键名称，例如 电视电源", text: $name)
                Button("学习") { infrared.learn(name.trimmingCharacters(in: .whitespaces)) }.disabled(name.isEmpty || infrared.busy)
                if infrared.busy { Button("取消", role: .cancel) { infrared.cancel() } }
                if !infrared.status.isEmpty { Text(infrared.status) }
            } footer: { Text("点“学习”后，小车会先回答是否支持红外。") }
            Section("已学按键，点一下发射") {
                ForEach(infrared.codes.keys.sorted(), id: \.self) { key in
                    Button(key) { infrared.send(key) }.disabled(infrared.busy)
                }.onDelete { rows in
                    let keys = infrared.codes.keys.sorted()
                    rows.forEach { infrared.delete(keys[$0]) }
                }
            }
        }.navigationTitle("红外遥控").onDisappear { infrared.cancel() }
    }
}
