import Foundation

// Ports are served by rtsp_server.py.
func check(_ port: UInt16, _ password: String, _ expected: RtspResult) {
    var got: RtspResult?
    let probe = RtspProbe(host: "127.0.0.1", port: port, password: password) { got = $0 }
    probe.start()
    let end = Date() + 8
    while got == nil && Date() < end { RunLoop.main.run(until: Date() + 0.02) }
    precondition(got == expected, "port \(port): \(String(describing: got)), expected \(expected)")
}
check(8551, "p@ss:1", .ok)
check(8551, "", .needsPassword)
check(8551, "bad", .wrongPassword)
check(8552, "p@ss:1", .ok)
check(8552, "bad", .wrongPassword)
check(8553, "", .ok)
check(8554, "", .refused(404))
check(8555, "", .noVideo)
check(8556, "", .dropped)
check(8557, "", .garbled)
check(8559, "", .closed)
print("rtsp ok")
