"""Fake car video service. 8551 digest, 8552 basic, 8553 open, 8554 404, 8555 audio only,
8556 hangs up, 8557 talks nonsense."""
import base64, hashlib, re, socketserver, threading, time

def md5(s):
    return hashlib.md5(s.encode()).hexdigest()

class H(socketserver.StreamRequestHandler):
    def handle(self):
        port = self.server.server_address[1]
        if port >= 8556:
            while self.rfile.readline().strip():     # unread input would reset the connection
                pass
            if port == 8557:
                self.wfile.write(b"hello")
            return
        while line := self.rfile.readline().decode():
            uri, head = line.split()[1], ""
            while (h := self.rfile.readline().decode()).strip():
                head += h
            code, extra, body = 200, "", "v=0\r\nm=%s 0 RTP/AVP 96\r\n" % ("audio" if port == 8555 else "video")
            if port == 8551:
                want = md5("%s:abc:%s" % (md5("admin:car:p@ss:1"), md5("DESCRIBE:" + uri)))
                m = re.search(r'response="(\w+)"', head)
                if not m or m[1] != want:
                    code, extra = 401, 'WWW-Authenticate: Digest realm="car", nonce="abc"\r\n'
            elif port == 8552:
                if "Basic " + base64.b64encode(b"admin:p@ss:1").decode() not in head:
                    code, extra = 401, 'WWW-Authenticate: Basic realm="car"\r\n'
            elif port == 8554:
                code = 404
            body = body if code == 200 else ""
            self.wfile.write(("RTSP/1.0 %d X\r\nCSeq: 1\r\n%sContent-Length: %d\r\n\r\n" % (code, extra, len(body))).encode())
            self.wfile.flush()
            time.sleep(0.05)     # split headers and body
            self.wfile.write(body.encode())

socketserver.ThreadingTCPServer.allow_reuse_address = True
for p in range(8551, 8558):
    threading.Thread(target=socketserver.ThreadingTCPServer(("127.0.0.1", p), H).serve_forever).start()
