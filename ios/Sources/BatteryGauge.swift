/// The car reports a coarse percentage, not a voltage, and it sags while the
/// motors run. Only readings taken at rest are used for the displayed level.
struct BatteryGauge {
    private var history: [(time: Double, level: Int)] = []
    private var level: Int?
    private var charging = false
    private var chargeChanges = 0
    private var movedAt = -Double.infinity
    private var seenAt = -Double.infinity

    private var label: String {
        guard let level else { return "—" }
        return "\(level)%" + (charging ? " ⚡" : "")
    }

    mutating func sample(_ value: Int, _ flag: Int, moving: Bool, at now: Double) -> String {
        guard (0...100).contains(value), (0...1).contains(flag) else { return label }
        if now - seenAt > 5 { self = BatteryGauge() }
        seenAt = now
        chargeChanges = (flag == 1) == charging ? 0 : chargeChanges + 1
        if chargeChanges >= 3 {
            charging.toggle()
            chargeChanges = 0
        }
        if moving { movedAt = now }
        // Let the cell recover for two seconds after the motors stop.
        guard now - movedAt >= 2 else { return label }
        history.removeAll { now - $0.time > 5 }
        history.append((now, value))
        guard history.count >= 3 else { return label }
        // Require two seconds of evidence before changing a displayed level.
        if level == nil || now - history[0].time >= 2 {
            level = history.map(\.level).sorted()[history.count / 2]
        }
        return label
    }
}
