var gauge = BatteryGauge()
var time = 0.0
func feed(_ level: Int, _ flag: Int = 0, moving: Bool = false) -> String {
    time += 0.2
    return gauge.sample(level, flag, moving: moving, at: time)
}
for _ in 0..<12 { _ = feed(60) }
precondition(feed(60) == "60%")
// A few bad readings at rest do not move the display.
for level in [0, 20, 0, 255, 60] { precondition(feed(level) == "60%") }
for _ in 0..<30 { _ = feed(60) }
// Sag while driving, and during the recovery after it, is ignored.
for level in [20, 0, 20, 0, 20, 20, 20, 20] { precondition(feed(level, moving: true) == "60%") }
for _ in 0..<9 { precondition(feed(20) == "60%") }
for _ in 0..<30 { precondition(feed(60) == "60%") }
// A genuinely low battery at rest is shown.
for _ in 0..<30 { _ = feed(20) }
precondition(feed(20) == "20%")
for _ in 0..<3 { _ = feed(20, 1) }
precondition(feed(20, 1) == "20% ⚡")
// A long gap starts over.
time += 6
precondition(feed(100) == "—")
_ = feed(100)
precondition(feed(100) == "100%")
print("battery ok")
