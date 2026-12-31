import Network
import Foundation

extension Car {
    func share(_ enabled: Bool) {
        listener?.cancel()
        listener = nil
        sharing = false
        armed = false
        owner = ""
        token = ""
        stop()
        guard enabled, ready else { return }
        let params = NWParameters.tcp
        params.requiredInterfaceType = .wifi
        do {
            let server = try NWListener(using: params, on: 8090)
            listener = server
            token = String(UUID().uuidString.prefix(8))
            sharing = true
            server.stateUpdateHandler = { [weak self, weak server] state in
                guard let self, let server, self.listener === server else { return }
                if case .failed = state {
                    self.share(false)
                    self.status = "端口不可用"
                }
            }
            server.newConnectionHandler = { [weak self, weak server] client in
                guard let self, let server, self.listener === server else { client.cancel(); return }
                client.start(queue: .main)
                self.request(client, server, "")
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { client.cancel() }
            }
            server.start(queue: .main)
        } catch { status = "端口不可用" }
    }

    private func request(_ client: NWConnection, _ server: NWListener, _ partial: String) {
        client.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, done, error in
            guard let self, self.listener === server, let data, error == nil else { client.cancel(); return }
            let raw = partial + String(decoding: data, as: UTF8.self)
            guard raw.contains("\r\n\r\n") else {
                if !done && raw.utf8.count < 8192 { self.request(client, server, raw) }
                else { client.cancel() }
                return
            }
            let line = raw.prefix { $0 != "\r\n" }.split(separator: " ")
            var result = "403 Forbidden"
            var body = ""
            if line.count == 3 && line[0] == "GET" && line[1] == "/" {
                result = "200 OK"
                body = page
            } else if line.count == 3 && line[0] == "POST" {
                let p = line[1].split(separator: "/").map(String.init)
                let now = ProcessInfo.processInfo.systemUptime
                if p.count == 4, p[0] == self.token, let d = Int(p[2]), (0...8).contains(d),
                   let t = Int(p[3]), (0...2).contains(t),
                   self.owner == p[1] || now >= self.deadline || self.owner.isEmpty {
                    self.owner = p[1]
                    self.deadline = now + 0.4
                    if self.direction != d || self.tilt != t {
                        self.direction = d
                        self.tilt = t
                        self.send()
                    }
                    result = "200 OK"
                    body = self.battery
                }
            }
            let response = "HTTP/1.1 \(result)\r\nContent-Type: text/html; charset=utf-8\r\nCache-Control: no-store\r\nX-Frame-Options: DENY\r\nConnection: close\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
            client.send(content: Data(response.utf8), completion: .contentProcessed { _ in client.cancel() })
        }
    }
}

private let page = """
<meta name=viewport content="width=device-width,initial-scale=1">
<style>body{background:#10181b;color:white;font:18px system-ui;text-align:center;margin:10vh auto}
button,input{background:#233137;color:#70f5c6;border:0;border-radius:16px;padding:15px;font-size:20px}
button{width:27vw;max-width:110px;height:12vh;margin:4px;touch-action:none;user-select:none;-webkit-user-select:none;-webkit-touch-callout:none}
button:active{background:#387966}</style>
<h2>小车遥控</h2><input placeholder="手机上的访问码" id=key size=14><p id=msg>按住行驶，松开停车</p>
<div id=pad></div>
<script>
let id=Math.random().toString(36).slice(2),timer,active
function send(d,t){fetch('/'+encodeURIComponent(key.value.trim().toUpperCase())+'/'+id+'/'+d+'/'+t,{method:'POST'}).then(r=>r.ok?r.text():'检查访问码或控制权').then(x=>msg.textContent=x).catch(()=>msg.textContent='连接中断')}
function halt(){clearInterval(timer);active=false;send(0,0)}
Array.from('↖↑↗←■→↙↓↘').concat(['仰','俯']).forEach((label,i)=>{
let b=document.createElement('button');b.textContent=label;pad.append(b)
if(i%3===2)pad.append(document.createElement('br'))
b.onpointerdown=e=>{if(active)return;b.setPointerCapture(e.pointerId);active=true;let go=()=>send([4,3,2,5,0,1,6,7,8,0,0][i],Math.max(0,i-8));go();timer=setInterval(go,150)}
b.onlostpointercapture=halt})
window.onblur=halt;document.onvisibilitychange=halt
</script>
"""
