#!/bin/sh
# Fake car for the simulator check: control on port 80, video on port 554 (admin/admin).
export PATH="/opt/homebrew/bin:$PATH"
cat > /tmp/car.yml <<'END'
rtspAddress: :554
rtspAuthMethods: [digest]
rtmp: no
hls: no
webrtc: no
srt: no
authInternalUsers:
  - user: any
    permissions: [{action: publish}]
  - user: admin
    pass: admin
    permissions: [{action: read}]
paths:
  cam1/h264:
END
mediamtx /tmp/car.yml &
python3 - <<'END' &
import socketserver, time
class H(socketserver.BaseRequestHandler):
    def handle(self):
        while True:
            self.request.sendall(bytes([1, 0x55, 0x92, 7, 1, 60, 0, 0, 7 ^ 1 ^ 60]))
            time.sleep(0.2)
socketserver.ThreadingTCPServer.allow_reuse_address = True
socketserver.ThreadingTCPServer(("0.0.0.0", 80), H).serve_forever()
END
# Encode once and loop the file, so a busy machine cannot stall the stream.
ffmpeg -loglevel error -y -f lavfi -i testsrc=size=1280x720:rate=15 -f lavfi -i sine=frequency=400:sample_rate=8000 -t 20 \
  -c:v libx264 -profile:v baseline -preset ultrafast -pix_fmt yuv420p -g 30 -c:a pcm_mulaw -ac 1 /tmp/car.mkv
while true; do
  ffmpeg -loglevel warning -re -stream_loop -1 -i /tmp/car.mkv -c copy -f rtsp -rtsp_transport tcp rtsp://127.0.0.1:554/cam1/h264
  sleep 1
done
