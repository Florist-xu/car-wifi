# -*- coding: utf-8 -*-
"""Cloud Rover / Cloud Companion 小车 局域网本地控制 (不联网, 不刷固件)

  python car.py test    检测: 端口 / 电量 / 视频 / 声音, 截图存为 snapshot.jpg (车不会动)
  python car.py         启动控制网页 http://127.0.0.1:8090
  python car.py find    在局域网里找小车
  可选: --ip 192.168.1.6 (或 auto 自动找)   --port 8090
        --lan    允许同一网络的其他设备打开, 需要访问密码 (手机当服务器用)
                 同时提供 https (端口 +1), 其他设备用对讲时要用它

控制协议 (TCP 80, 每 200ms 一帧, 共 11 字节):
  01 55 92 09 01 左轮 云台 右轮 00 灯 校验
  轮: 0停 1前 2后   云台: 0停 1上 2下   灯: 0关 1开   校验: 第4~10字节异或
小车回传 9 字节: 01 55 92 07 01 电量 充电中 ...
听声音: RTSP 里的音频轨   对讲: POST /audio.input, 内容为 8000Hz 单声道 u-law
"""
import argparse, array, base64, getpass, hashlib, hmac, json, os, queue, re, secrets, shutil, socket, ssl, struct, subprocess, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from concurrent.futures import ThreadPoolExecutor
from urllib.parse import parse_qs, quote

USER = "admin"
RTSP_PATH = "/cam1/h264"
DEADMAN = 0.6          # 超过这么多秒没收到网页指令就自动停车
HERE = os.path.dirname(os.path.abspath(__file__))
DATA = os.path.join(HERE, "data")      # 密码 / 证书 / 截图, 不上传 GitHub
VERSION = "3.0"
STATIC = {"/manifest.json": "application/manifest+json", "/icon.png": "image/png"}
NOWIN = getattr(subprocess, "CREATE_NO_WINDOW", 0)

WHEELS = {1: (1, 2), 3: (1, 1), 5: (2, 1), 7: (2, 2)}           # 右转 前进 左转 后退
DIAG = {2: (3, 1), 4: (3, 5), 6: (7, 5), 8: (7, 1)}             # 斜向: 3 拍直行 + 1 拍转向


def frame(left=0, right=0, tilt=0, light=0):
    b = [0x01, 0x55, 0x92, 0x09, 0x01, left, tilt, right, 0, light]
    c = 0
    for x in b[3:]:
        c ^= x
    return bytes(b + [c])


def ffmpeg_exe():
    try:
        import imageio_ffmpeg
        return imageio_ffmpeg.get_ffmpeg_exe()
    except (ImportError, RuntimeError):
        exe = shutil.which("ffmpeg")
        if exe:
            return exe
        sys.exit("缺少 ffmpeg。电脑: python -m pip install imageio-ffmpeg   Termux: pkg install ffmpeg")


def local_ips():
    """本机的局域网 IPv4 地址 (不含手机流量网络)"""
    ips = set()
    try:
        import fcntl
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as k:
            for _, name in socket.if_nameindex():
                if name.startswith(("lo", "rmnet", "ccmni", "tun", "docker")):
                    continue
                try:
                    ips.add(socket.inet_ntoa(fcntl.ioctl(k, 0x8915, struct.pack("256s", name.encode()))[20:24]))
                except OSError:
                    pass
    except (ImportError, OSError):
        try:
            ips.update(socket.gethostbyname_ex(socket.gethostname())[2])
        except OSError:
            pass
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as k:
            k.connect(("192.168.100.1", 9))      # 不发数据, 只看走哪个网卡
            ips.add(k.getsockname()[0])
    except OSError:
        pass
    return sorted(i for i in ips if re.match(r"192\.168\.|172\.(1[6-9]|2\d|3[01])\.", i))


def find_car():
    """找同时开着 80 和 554 端口的设备"""
    def probe(ip):
        try:
            for port in (554, 80):
                socket.create_connection((ip, port), 0.8).close()
            return ip
        except OSError:
            return None

    mine = local_ips()
    todo = ["192.168.100.1", "192.168.1.6"]
    for ip in mine:
        todo += [ip.rsplit(".", 1)[0] + ".%d" % n for n in range(1, 255)]
    todo = [i for i in dict.fromkeys(todo) if i not in mine]
    print("正在找小车 (本机地址: %s)..." % (", ".join(mine) or "未知"))
    with ThreadPoolExecutor(64) as pool:
        return [i for i in pool.map(probe, todo) if i]


def pick_car():
    found = find_car()
    if not found:
        sys.exit("没找到小车。请确认手机和小车在同一个网络, 或用 --ip 指定地址")
    if len(found) == 1:
        print("找到:", found[0])
        return found[0]
    for n, ip in enumerate(found, 1):
        print("  %d) %s" % (n, ip))
    try:
        return found[int(input("找到多台带视频的设备, 输入小车的序号: ")) - 1]
    except (ValueError, IndexError, EOFError):
        sys.exit("序号不对")


def rtsp_url(ip, pwd):
    auth = "%s:%s@" % (USER, quote(pwd, safe="")) if pwd else ""
    return "rtsp://%s%s:554%s" % (auth, ip, RTSP_PATH)


def rtsp_status(ip):
    """不带密码询问视频服务, 返回状态码 (401 表示需要密码)"""
    with socket.create_connection((ip, 554), 5) as s:
        s.settimeout(5)
        s.sendall(("DESCRIBE rtsp://%s:554%s RTSP/1.0\r\nCSeq: 1\r\n"
                   "Accept: application/sdp\r\n\r\n" % (ip, RTSP_PATH)).encode())
        first = s.recv(2048).split(b"\r\n")[0].split()
    return int(first[1]) if len(first) > 1 and first[1].isdigit() else 0


def read_file(path):
    with open(path, "rb") as f:
        return f.read()


def private_file(name, make):
    """读取 data/ 里的文件, 没有就用 make() 生成 (只有自己能读)"""
    os.makedirs(DATA, exist_ok=True)
    f = os.path.join(DATA, name)
    try:
        text = read_file(f).decode().strip()
        if text:
            return text
    except FileNotFoundError:
        pass
    text = make()
    if text:
        with open(os.open(f, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w", encoding="utf-8") as h:
            h.write(text + "\n")
    return text


def ask_password(ip, can_save=False):
    try:
        need = rtsp_status(ip) == 401
    except OSError:
        need = True
    if not need:
        return ""
    if os.environ.get("CAR_PASSWORD"):
        return os.environ["CAR_PASSWORD"]

    def ask():
        return getpass.getpass("请输入小车后台 admin 的密码 (输入时不显示): ")

    if not can_save:
        return ask()
    if os.path.exists(os.path.join(DATA, "car_password.txt")):
        return private_file("car_password.txt", ask)
    pwd = ask()
    if input("保存在本机, 下次不用再输? (y/N): ").strip().lower() == "y":
        private_file("car_password.txt", lambda: pwd)
    return pwd


class Car(threading.Thread):
    """控制连接: 持续发送当前状态, 断线自动重连"""

    def __init__(self, ip):
        super().__init__(daemon=True)
        self.ip, self.lock = ip, threading.Lock()
        self.dir = self.tilt = self.light = 0
        self.last = 0.0
        self.connected, self.battery, self.charging = False, None, None
        self.stopping = self.changed = False
        self.driver, self.driver_at = None, 0.0

    def command(self, d, tilt, light):
        with self.lock:
            if (d, tilt, light) != (self.dir, self.tilt, self.light):
                self.changed = True          # 有新指令就立刻发, 不等下一拍
            self.dir, self.tilt, self.light = d, tilt, light
            self.last = time.monotonic()

    def drive(self, who, armed, d, tilt, light):
        """多台设备同时打开时, 只有一台能开车。返回谁在控制"""
        now = time.monotonic()
        with self.lock:
            free = self.driver is None or now - self.driver_at > 2
            mine = self.driver == who
            if armed and (free or mine):
                self.driver, self.driver_at, mine = who, now, True
            elif mine:
                self.driver = None
            elif free:
                self.driver = None
            go = armed and mine
            cur = self.light if light is None else light
        if go:
            self.command(d, tilt, cur)
        elif mine:
            self.command(0, 0, cur)
        elif light is not None:
            with self.lock:
                self.light = cur
        return "me" if go else "other" if not mine and not free else ""

    def _next(self, step):
        with self.lock:
            if self.stopping or time.monotonic() - self.last > DEADMAN:
                self.dir = self.tilt = 0
            d, tilt, light = self.dir, self.tilt, self.light
            self.changed = False
        if d in DIAG:
            d = DIAG[d][0 if step % 4 < 3 else 1]
        left, right = WHEELS.get(d, (0, 0))
        return frame(left, right, tilt, light), bool(left)

    def _parse(self, buf):
        while True:
            i = buf.find(b"\x01\x55\x92\x07")
            if i < 0:
                return buf[-3:]
            if len(buf) < i + 9:
                return buf[i:]
            m, buf = buf[i:i + 9], buf[i + 9:]
            if m[4] == 1:
                self.battery, self.charging = m[5], m[6] == 1

    def run(self):
        while not self.stopping:
            try:
                with socket.create_connection((self.ip, 80), 4) as s:
                    s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                    self.connected = True
                    buf, step = b"", 0
                    while not self.stopping:
                        data, moving = self._next(step)
                        step = step + 1 if moving else 0
                        s.settimeout(2)
                        s.sendall(data)
                        end = time.monotonic() + 0.2
                        while (left := end - time.monotonic()) > 0:
                            if self.changed and left < 0.15:     # 两帧至少隔 0.05 秒
                                break
                            s.settimeout(min(left, 0.02))
                            try:
                                got = s.recv(512)
                            except socket.timeout:
                                continue
                            if not got:
                                raise OSError("closed")
                            buf = self._parse(buf + got)
                    for _ in range(3):
                        s.sendall(frame())
                        time.sleep(0.05)
            except OSError:
                pass
            self.connected = False
            if not self.stopping:
                time.sleep(1.5)

    def close(self):
        self.stopping = True
        self.join(2)


class Video(threading.Thread):
    """用 ffmpeg 读取 RTSP, 转成网页能直接显示的 JPEG"""

    def __init__(self, ip, pwd):
        super().__init__(daemon=True)
        self.ip, self.pwd, self.exe = ip, pwd, ffmpeg_exe()
        self.cond, self.jpg, self.n = threading.Condition(), None, 0
        self.error, self.at, self.proc, self.stopping = "", 0.0, None, False

    def _errors(self, pipe):
        for line in pipe:
            t = line.decode("utf-8", "replace").strip()
            if t and self.pwd:
                t = t.replace(quote(self.pwd, safe=""), "***").replace(self.pwd, "***")
            self.error = t or self.error

    def run(self):
        modes, k = ("tcp", "udp"), 0
        while not self.stopping:
            before = self.n
            self.proc = subprocess.Popen(
                [self.exe, "-hide_banner", "-loglevel", "error", "-rtsp_transport", modes[k % 2],
                 "-timeout", "8000000", "-fflags", "nobuffer", "-flags", "low_delay",
                 "-i", rtsp_url(self.ip, self.pwd), "-an", "-c:v", "mjpeg", "-q:v", "5", "-threads", "1",
                 "-f", "image2pipe", "-flush_packets", "1", "pipe:1"],
                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                creationflags=NOWIN)
            threading.Thread(target=self._errors, args=(self.proc.stderr,), daemon=True).start()
            buf = b""
            while chunk := self.proc.stdout.read1(65536):
                buf += chunk
                while (e := buf.find(b"\xff\xd9")) >= 0:
                    a = buf.find(b"\xff\xd8")
                    if 0 <= a < e:
                        with self.cond:
                            self.jpg, self.n, self.at = buf[a:e + 2], self.n + 1, time.monotonic()
                            self.cond.notify_all()
                    buf = buf[e + 2:]
            self.proc.wait()
            if self.n == before:
                k += 1                       # 这种传输方式没画面, 换另一种
            if not self.stopping:
                time.sleep(2)

    def live(self):
        return self.jpg is not None and time.monotonic() - self.at < 4

    def close(self):
        self.stopping = True
        if self.proc and self.proc.poll() is None:
            self.proc.kill()


class Audio:
    """现场声音: 有人听时才连接小车, 输出 8000Hz 16 位单声道"""

    def __init__(self, ip, pwd):
        self.ip, self.pwd, self.exe = ip, pwd, ffmpeg_exe()
        self.lock, self.clients, self.proc = threading.Lock(), set(), None
        self.running, self.error = False, ""

    def join(self):
        q = queue.Queue(40)
        with self.lock:
            self.clients.add(q)
            if not self.running:
                self.running = True
                threading.Thread(target=self._run, daemon=True).start()
        return q

    def leave(self, q):
        with self.lock:
            self.clients.discard(q)
            if not self.clients and self.proc and self.proc.poll() is None:
                self.proc.kill()

    def _errors(self, pipe):
        for line in pipe:
            t = line.decode("utf-8", "replace").strip()
            if t and self.pwd:
                t = t.replace(quote(self.pwd, safe=""), "***").replace(self.pwd, "***")
            self.error = t or self.error

    def _run(self):
        only = ["-allowed_media_types", "audio"]
        modes = [["-rtsp_transport", "tcp"] + only, ["-rtsp_transport", "tcp"],
                 ["-rtsp_transport", "udp"] + only, ["-rtsp_transport", "udp"]]
        k = 0
        while True:
            with self.lock:
                if not self.clients:
                    self.running = False
                    return
                self.proc = subprocess.Popen(
                    [self.exe, "-hide_banner", "-loglevel", "error"] + modes[k % 4] +
                    ["-timeout", "8000000", "-fflags", "nobuffer", "-analyzeduration", "500000",
                     "-i", rtsp_url(self.ip, self.pwd), "-vn", "-ac", "1", "-ar", "8000",
                     "-f", "s16le", "-flush_packets", "1", "pipe:1"],
                    stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                    creationflags=NOWIN)
            proc = self.proc
            threading.Thread(target=self._errors, args=(proc.stderr,), daemon=True).start()
            got, rest = False, b""
            while data := proc.stdout.read1(4096):
                got, data = True, rest + data
                n = len(data) & ~1
                data, rest = data[:n], data[n:]
                with self.lock:
                    targets = list(self.clients)
                for q in targets:
                    try:
                        q.put_nowait(data)
                    except queue.Full:       # 网页来不及播就丢掉旧的, 保持实时
                        try:
                            q.get_nowait()
                        except queue.Empty:
                            pass
            proc.wait()
            if not got:
                k += 1
            time.sleep(0.5)

    def close(self):
        with self.lock:
            self.clients.clear()
            if self.proc and self.proc.poll() is None:
                self.proc.kill()


def ulaw(pcm):
    """16 位小端 PCM 转 G.711 u-law"""
    a = array.array("h", pcm)
    if sys.byteorder == "big":
        a.byteswap()
    out = bytearray()
    for v in a:
        sign = 0x80 if v < 0 else 0
        v = min(abs(v), 32635) + 132
        e = v.bit_length() - 8
        out.append(~(sign | e << 4 | v >> (e + 3) & 15) & 255)
    return bytes(out)


def alaw(pcm):
    """16 位小端 PCM 转 G.711 A-law"""
    a = array.array("h", pcm)
    if sys.byteorder == "big":
        a.byteswap()
    out = bytearray()
    for v in a:
        mask = 0xD5 if v >= 0 else 0x55
        v = (v if v >= 0 else ~v) >> 3
        e = max(0, v.bit_length() - 5)
        out.append((e << 4 | (v >> max(1, e)) & 15) ^ mask)
    return bytes(out)


def talk(ip, pwd, pcm, fmt="ulaw", pace=False):
    """把一段录音发给小车喇叭。成功返回空字符串, 否则返回原因"""
    data = {"ulaw": ulaw, "alaw": alaw, "pcm": bytes}[fmt](pcm)
    rate = 16000 if fmt == "pcm" else 8000    # 每秒字节数
    for auth in ("", "Authorization: Basic %s\r\n" % base64.b64encode(
            ("%s:%s" % (USER, pwd)).encode()).decode()):
        reply = b""
        try:
            with socket.create_connection((ip, 80), 5) as s:
                s.sendall(("POST /audio.input HTTP/1.1\r\nHost: %s\r\n%sContent-Type: audio/wav\r\n"
                           "Content-Length: %d\r\nAccept: */*\r\n\r\n" % (ip, auth, len(data))).encode())
                s.settimeout(0.1)            # 原厂 App 也是发完头部等 0.1 秒
                try:
                    reply = s.recv(512)
                except socket.timeout:
                    pass
                if b" 401" not in reply[:16]:
                    s.settimeout(10)
                    start, step = time.monotonic(), rate // 10
                    for i in range(0, len(data), step) if pace else ():
                        s.sendall(data[i:i + step])     # 匀速: 只比播放提前 0.3 秒
                        time.sleep(max(0, start + i / rate - 0.3 - time.monotonic()))
                    if not pace:
                        s.sendall(data)
                    if not reply:
                        s.settimeout(len(data) / rate + 2)
                        try:
                            reply = s.recv(512)
                        except (socket.timeout, ConnectionError):
                            pass             # 原厂 App 不等回复, 没有回复不算失败
        except OSError as e:
            if b" 401" not in reply[:16]:
                return "发送失败: %s" % e
        first = reply.split(b"\r\n")[0].decode("latin1")
        if " 401" in first[:16]:
            continue
        if first.startswith("HTTP/") and " 2" not in first[:12]:
            return "小车拒绝: " + first[:60]
        return ""
    return "小车拒绝: 密码不对"


talking, fails = threading.Lock(), []


def make_handler(car, video, audio, port, web_pwd=None, tls=False):
    # 登录凭证由本机密钥和访问密码算出: 重启不用重新登录, 改密码后自动失效
    session = web_pwd and hmac.new(private_file("session.key", lambda: secrets.token_hex(32)).encode(),
                                   web_pwd.encode(), hashlib.sha256).hexdigest()
    cookie = "car_s" if tls else "car"
    token = secrets.token_urlsafe(18)
    hosts = {"127.0.0.1:%d" % port, "localhost:%d" % port}

    class H(BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def host_ok(self):
            h = self.headers.get("Host", "")
            return h in hosts or bool(web_pwd and re.fullmatch(r"\d+(\.\d+){3}:%d" % port, h))

        def logged_in(self):
            if not web_pwd:
                return True
            m = re.search(r"(?:^|;\s*)%s=(\w+)" % cookie, self.headers.get("Cookie", ""))
            return bool(m) and hmac.compare_digest(m[1], session)

        def login_page(self, msg="", code=200):
            self.reply(code, read_file(os.path.join(HERE, "login.html")).replace(b"__MSG__", msg.encode()),
                       "text/html; charset=utf-8")

        def login(self):
            now = time.monotonic()
            fails[:] = [t for t in fails if now - t < 60]
            if len(fails) >= 5:
                return self.login_page("错误次数太多，请 1 分钟后再试", 429)
            try:
                body = self.rfile.read(min(int(self.headers["Content-Length"]), 500)).decode()
            except (TypeError, ValueError):
                return self.reply(400)
            got = parse_qs(body).get("p", [""])[0].strip()
            if not hmac.compare_digest(got.encode(), web_pwd.encode()):
                fails.append(now)
                return self.login_page("密码不对", 401)
            self.send_response(303)
            self.send_header("Location", "/")
            self.send_header("Set-Cookie", "%s=%s; Path=/; HttpOnly; SameSite=Strict; Max-Age=31536000%s"
                             % (cookie, session, "; Secure" if tls else ""))
            self.send_header("Content-Length", "0")
            self.end_headers()

        def reply(self, code, body=b"", kind="text/plain; charset=utf-8"):
            self.send_response(code)
            self.send_header("Content-Type", kind)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Frame-Options", "DENY")
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):
            if not self.host_ok():
                return self.reply(403)
            path = self.path.split("?")[0]
            if path in STATIC:
                return self.reply(200, read_file(os.path.join(HERE, path[1:])), STATIC[path])
            if not self.logged_in():
                return self.login_page() if path == "/" else self.reply(401)
            if path == "/":
                page = read_file(os.path.join(HERE, "index.html"))
                for k, v in (("TOKEN", token), ("VERSION", VERSION), ("CAR", car.ip)):
                    page = page.replace(b"__%s__" % k.encode(), v.encode())
                self.reply(200, page, "text/html; charset=utf-8")
            elif path == "/snapshot.jpg":
                self.reply(200, video.jpg, "image/jpeg") if video.jpg else self.reply(503)
            elif path == "/video":
                self.stream()
            elif path == "/audio" and self.headers.get("X-Token") == token:
                self.listen()
            else:
                self.reply(404)

        def stream(self):
            self.send_response(200)
            self.send_header("Content-Type", "multipart/x-mixed-replace; boundary=f")
            self.end_headers()
            seen = 0
            try:
                while not video.stopping:
                    with video.cond:
                        video.cond.wait_for(lambda: video.n != seen or video.stopping, 5)
                        if video.n == seen:
                            continue
                        jpg, seen = video.jpg, video.n
                    self.wfile.write(b"--f\r\nContent-Type: image/jpeg\r\nContent-Length: %d\r\n\r\n" % len(jpg)
                                     + jpg + b"\r\n")
            except OSError:
                pass

        def listen(self):
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            q = audio.join()
            try:
                while True:
                    try:
                        self.wfile.write(q.get(timeout=25))
                    except queue.Empty:
                        return
            except OSError:
                pass
            finally:
                audio.leave(q)

        def say(self):
            try:
                n = int(self.headers["Content-Length"])
            except (TypeError, ValueError):
                n = 0
            fmt = self.headers.get("X-Format", "ulaw")
            if not 0 < n <= 31 * 16000 or n % 2 or fmt not in ("ulaw", "alaw", "pcm"):
                return self.reply(400, "录音长度不对".encode())
            pcm = self.rfile.read(n)
            if not talking.acquire(blocking=False):
                return self.reply(409, "上一段还在播放".encode())
            try:
                err = talk(car.ip, audio.pwd, pcm, fmt, self.headers.get("X-Pace") == "1")
            finally:
                talking.release()
            self.reply(502 if err else 200, err.encode())

        def do_POST(self):
            if not self.host_ok():
                return self.reply(403)
            if self.path == "/login" and web_pwd:
                return self.login()
            if not self.logged_in() or self.headers.get("X-Token") != token:
                return self.reply(401)
            if self.path not in ("/api/state", "/api/talk"):
                return self.reply(404)
            if self.path == "/api/talk":
                return self.say()
            try:
                d = json.loads(self.rfile.read(min(int(self.headers["Content-Length"]), 1000)))
                v = [int(d["dir"]), int(d["tilt"]), None if d["light"] is None else int(d["light"])]
                who = str(d["id"])[:32]
                if not (0 <= v[0] <= 8 and 0 <= v[1] <= 2 and v[2] in (None, 0, 1)):
                    raise ValueError
            except (ValueError, KeyError, TypeError):
                return self.reply(400)
            driver = car.drive(who, d.get("armed") is True, *v)
            self.reply(200, json.dumps({
                "driver": driver, "light": car.light,
                "control": car.connected, "battery": car.battery, "charging": car.charging,
                "video": video.live(), "error": "" if video.live() else video.error[-120:],
            }).encode(), "application/json")

    return H


class Server(ThreadingHTTPServer):
    daemon_threads = True

    def handle_error(self, request, client_address):
        pass                                     # 浏览器断开连接很常见, 不刷屏

    allow_reuse_address = os.name != "nt"    # Windows 上开着会让新旧程序同占一个端口

    def server_bind(self):
        if os.name == "nt":
            self.socket.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
        super().server_bind()


def web_password():
    """局域网模式的访问密码: 第一次自动生成, 存在 data/web_password.txt, 可自己改"""
    p = private_file("web_password.txt", lambda: "".join(
        secrets.choice("23456789abcdefghjkmnpqrstuvwxyz") for _ in range(8)))
    if len(p) < 8:
        sys.exit("data/web_password.txt 里的密码不足 8 位, 请改长一点")
    return p


def tls_context():
    """自签名证书: 其他设备的浏览器只有在 https 下才允许用麦克风"""
    os.makedirs(DATA, exist_ok=True)
    crt, key = os.path.join(DATA, "cert.pem"), os.path.join(DATA, "key.pem")
    if not (os.path.exists(crt) and os.path.exists(key)):
        if not shutil.which("openssl"):
            return None
        old = os.umask(0o077)
        try:
            subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "800",
                            "-subj", "/CN=car-wifi", "-keyout", key, "-out", crt],
                           check=True, stderr=subprocess.DEVNULL)
        except (OSError, subprocess.CalledProcessError):
            return None
        finally:
            os.umask(old)
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(crt, key)
    return ctx


def open_server(car, video, audio, port, web_pwd=None, tls=None):
    for p in range(port, port + 10):         # 端口被占就换下一个
        try:
            srv = Server(("0.0.0.0" if web_pwd else "127.0.0.1", p),
                         make_handler(car, video, audio, p, web_pwd, bool(tls)))
            if tls:                              # 握手放到各自的线程里, 不卡住别人
                srv.socket = tls.wrap_socket(srv.socket, server_side=True, do_handshake_on_connect=False)
            return srv, p
        except OSError:
            print("端口 %d 被占用, 换下一个" % p)
    sys.exit("没有可用的端口")


def test(ip):
    print("小车地址:", ip)
    for port, name in ((80, "控制"), (554, "视频")):
        try:
            socket.create_connection((ip, port), 4).close()
            print("[通过] %s端口 %d" % (name, port))
        except OSError as e:
            print("[失败] %s端口 %d: %s" % (name, port, e))
    print("读取电量 (只发送停止指令, 车不会动)...")
    car = Car(ip)
    car.start()
    end = time.monotonic() + 8
    while car.battery is None and time.monotonic() < end:
        time.sleep(0.1)
    if car.battery is None:
        print("[失败] 8 秒内没有收到电量回传")
    else:
        print("[通过] 控制通道有回应, 电量 %d%%%s" % (car.battery, ", 充电中" if car.charging else ""))
    car.close()
    pwd = ask_password(ip)
    video = Video(ip, pwd)
    print("读取视频 (最多 30 秒)...")
    video.start()
    end = time.monotonic() + 30
    while video.n < 15 and time.monotonic() < end:
        time.sleep(0.1)
    if video.jpg:
        os.makedirs(DATA, exist_ok=True)
        out = os.path.join(DATA, "snapshot.jpg")
        with open(out, "wb") as f:
            f.write(video.jpg)
        print("[通过] 收到 %d 帧, 截图: %s" % (video.n, out))
    else:
        print("[失败] 没有画面:", video.error or "超时")
    video.close()
    print("读取声音 (最多 20 秒)...")
    audio, total, peak = Audio(ip, pwd), 0, 0
    q, end = audio.join(), time.monotonic() + 20
    while total < 32000 and time.monotonic() < end:
        try:
            data = q.get(timeout=1)
        except queue.Empty:
            continue
        total += len(data)
        peak = max(peak, max(abs(v) for v in array.array("h", data)))
    audio.close()
    if total:
        print("[通过] 收到声音, 最大音量 %d%%" % (peak * 100 // 32768))
    else:
        print("[失败] 没有声音:", audio.error or "超时")


def serve(ip, port, lan=False):
    import webbrowser
    pwd = ask_password(ip, can_save=lan)
    car, video, audio = Car(ip), Video(ip, pwd), Audio(ip, pwd)
    web_pwd = web_password() if lan else None
    srv, port = open_server(car, video, audio, port, web_pwd)
    tls = tls_context() if lan else None
    srv2, port2 = open_server(car, video, audio, port + 1, web_pwd, tls) if tls else (None, 0)
    car.start()
    video.start()
    url = "http://127.0.0.1:%d" % port
    print("\n小车遥控 v" + VERSION)
    print("本机打开:  ", url)
    if lan:
        for i in local_ips():
            print("其他设备:   http://%s:%d" % (i, port))
            if srv2:
                print("用对讲时:   https://%s:%d  (首次会提示不安全, 选继续访问)" % (i, port2))
        print("访问密码:  ", web_pwd)
    print("关闭:       按 Ctrl+C\n")
    if not lan:
        webbrowser.open(url)
    try:
        if srv2:
            threading.Thread(target=srv2.serve_forever, daemon=True).start()
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        car.close()
        video.close()
        audio.close()


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("mode", nargs="?", choices=["test", "run", "find"], default="run")
    ap.add_argument("--ip", default="192.168.1.6")
    ap.add_argument("--port", type=int, default=8090)
    ap.add_argument("--lan", action="store_true")
    a = ap.parse_args()
    if a.mode == "find":
        print("\n".join(find_car()) or "没找到")
        sys.exit()
    if a.ip == "auto":
        a.ip = pick_car()
    test(a.ip) if a.mode == "test" else serve(a.ip, a.port, a.lan)
