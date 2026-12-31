var gauge = BatteryGauge()
var time = 0.0
func feed(_ level: Int, _ flag: Int = 0) -> String {
    time += 0.2
    return gauge.sample(level, flag, at: time)
}
for _ in 0..<12 { _ = feed(80) }
for level in [40, 0, 20, 80, 255, 80] { precondition(feed(level) == "80%") }
precondition(feed(80, 1) == "80%")
for _ in 0..<2 { _ = feed(20) }
precondition(feed(0) == "20%")
for _ in 0..<10 { _ = feed(0, 1) }
precondition(feed(0, 1) == "0% ⚡")
time += 6
precondition(feed(100) == "—")
_ = feed(100)
precondition(feed(100) == "100%")
for _ in 0..<30 { _ = feed(60) }
precondition(feed(60) == "60%")
