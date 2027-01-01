import Foundation

// Ports are served by rtsp_server.py.
func check(_ port: UInt16, _ password: String, _ expected: RtspResult) {
    var got: RtspResult?
    let probe = RtspClient(host: "127.0.0.1", port: port, password: password) { got = $0 }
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

// Packets: one plain unit, two in one packet, then one split over three.
func rtp(_ time: UInt8, _ marker: Bool, _ payload: [UInt8]) -> Rtp {
    Rtp(Data([0x80, marker ? 0xE0 : 0x60, 0, 1, 0, 0, 0, time, 0, 0, 0, 1] + payload))!
}
var h264 = H264Assembler()
precondition(h264.add(rtp(1, true, [0x41, 9])) == [[Data([0x41, 9])]])
precondition(h264.add(rtp(2, false, [0x78, 0, 2, 0x67, 1, 0, 2, 0x68, 2])).isEmpty)
precondition(h264.add(rtp(2, false, [0x7C, 0x85, 1])).isEmpty)
precondition(h264.add(rtp(2, false, [0x7C, 0x05, 2])).isEmpty)
precondition(h264.add(rtp(2, true, [0x7C, 0x45, 3])) == [[Data([0x67, 1]), Data([0x68, 2]), Data([0x65, 1, 2, 3])]])

// Infrared: frames match the original app, and a learned code survives the trip.
precondition(InfraredCode.learn == Data([1, 0x55, 0x92, 9, 4, 3, 1, 0, 0, 0, 15]))
precondition(InfraredCode.reply(3, 1, 0) == Data([0x92, 7, 4, 3, 1, 0, 1]))
precondition(InfraredCode.reply(1, 1, 0) == Data([0x92, 7, 4, 1, 1, 0, 3]))
let times = (0..<200).map { 560 + $0 % 3 * 560 }
let (_, parts, count) = InfraredCode.packets(times)
precondition(count == 400 && parts.map(\.count) == [257, 153] && parts.allSatisfy { $0.dropFirst(3).reduce(0, ^) == 0 })
let telemetry: [UInt8] = [1, 0x55, 0x92, 7, 1, 60, 0, 0, 58]
var learned: [UInt8] = telemetry + [1, 0x55]
for time in times { learned.append(UInt8((time / 16) >> 8)); learned.append(UInt8((time / 16) & 255)) }
learned += [0, 0, 0, 0]
precondition(InfraredCode.decode(Data(learned)) == times.map { $0 / 16 * 16 })
precondition(InfraredCode.decode(Data(telemetry)) == nil)
print("rtsp ok")
