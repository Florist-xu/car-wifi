struct BatteryGauge {
    private var history: [(time: Double, level: Int)] = []
    private var level: Int?
    private var charging = false
    private var chargeChanges = 0
    private var candidate: Int?
    private var confirmations = 0

    private var label: String {
        guard let level else { return "—" }
        return "\(level)%" + (charging ? " ⚡" : "")
    }

    mutating func sample(_ value: Int, _ flag: Int, at now: Double) -> String {
        guard (0...100).contains(value), (0...1).contains(flag) else { return label }
        history.removeAll { now - $0.time > 5 }
        if history.isEmpty { self = BatteryGauge() }
        history.append((now, value))
        if history.count > 25 { history.removeFirst() }
        chargeChanges = (flag == 1) == charging ? 0 : chargeChanges + 1
        if chargeChanges >= 3 {
            charging.toggle()
            chargeChanges = 0
        }
        guard history.count >= 3 else { return label }

        // Three low readings override the older high readings. Start recovery
        // with only the recent samples so the old median cannot bounce back.
        let recent = history.suffix(3)
        if recent.allSatisfy({ $0.level <= 20 }) && (level ?? 101) > 20 {
            history = Array(recent)
            level = nil
        }
        let sorted = history.map(\.level).sorted()
        let median = sorted[(sorted.count - 1) / 2]
        confirmations = candidate == median ? confirmations + 1 : 1
        candidate = median
        if level == nil || confirmations >= 3 { level = median }
        return label
    }
}
