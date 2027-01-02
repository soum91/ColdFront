import Foundation

/// Turbo outside Smart. While it runs, the AC changes its own set temperature (16 °C in cool), so the temperature
/// picked before Turbo is remembered, shown, and put back when Turbo ends.
///
/// Turbo ends 3 °C (5 °F) short of that temperature and the AC carries on normally to it. Switched on closer
/// than that, Turbo runs all the way to it. Smart handles Turbo itself (SmartAuto.decide, or the bridge).
struct TurboWatch: Codable, Equatable {
    /// The set temperature from before Turbo, if Equinox saw it. Nil: go by what the AC reports.
    var set: Int?
    /// Degrees short of the set temperature at which Turbo ends. Decided at the first room reading.
    var offset: Double?
    var mode: Int?
    var offSentAt: Date?
}

enum TurboGuardStore {
    private static let key = "turboWatch.v2"
    static var watches: [String: TurboWatch] = load() {
        didSet {
            guard watches != oldValue, let d = try? JSONEncoder().encode(watches) else { return }
            UserDefaults.standard.set(d, forKey: key)
        }
    }
    /// Last set temperature seen with Turbo off.
    static var normal: [String: (temp: Int, at: Date)] = [:]
    /// A reading that could be Turbo's own temperature, shown before Turbo itself. Counts once it stays.
    static var doubtful: [String: (temp: Int, since: Date)] = [:]

    private static func load() -> [String: TurboWatch] {
        guard let d = UserDefaults.standard.data(forKey: key),
              let w = try? JSONDecoder().decode([String: TurboWatch].self, from: d) else { return [:] }
        return w
    }
}

extension Store {
    static func turboStopGap(fahrenheit: Bool) -> Double { fahrenheit ? 5 : 3 }

    /// Keep track of the set temperature before Turbo. Call with every fresh reading.
    /// `own` is true for what this app is sending, which needs no second look.
    func observeTurbo(_ list: [Appliance], own: Bool = false, now: Date = Date()) {
        for a in list where a.isAirConditioner {
            if a.isOn, a.flag(P.turbo) {
                guard TurboGuardStore.watches[a.id] == nil else { continue }
                let n = TurboGuardStore.normal[a.id]
                let recent = n.map { now.timeIntervalSince($0.at) < 10 * 60 } ?? false
                TurboGuardStore.watches[a.id] = TurboWatch(set: recent ? n?.temp : nil)
            } else {
                TurboGuardStore.watches[a.id] = nil
                guard a.isOn, a.mode.allowsTemperature, let t = a.targetTemp else { continue }
                if !own, let n = TurboGuardStore.normal[a.id], n.temp != t,
                   SmartAuto.turboLike(t, mode: a.mode, fahrenheit: a.fahrenheit) {
                    if TurboGuardStore.doubtful[a.id]?.temp != t { TurboGuardStore.doubtful[a.id] = (t, now) }
                    if now.timeIntervalSince(TurboGuardStore.doubtful[a.id]!.since) < 3 * 60 { continue }
                }
                TurboGuardStore.doubtful[a.id] = nil
                TurboGuardStore.normal[a.id] = (t, now)
            }
        }
    }

    /// The set temperature someone picked, not the one Turbo put on the AC.
    func normalTarget(_ a: Appliance) -> Int? {
        if a.flag(P.turbo), let t = TurboGuardStore.watches[a.id]?.set { return t }
        return a.targetTemp
    }

    /// Props to send for this AC right now (empty when nothing to do). Updates the watch state.
    func turboGuardCommand(_ a: Appliance, now: Date = Date()) -> [String: Int] {
        guard smartAuto(a) == nil, a.isAirConditioner, a.online, a.isOn, a.flag(P.turbo),
              a.mode == .cool || a.mode == .heat,
              let room = roomTemp(a).value, let set = normalTarget(a) else { return [:] }
        var watch = TurboGuardStore.watches[a.id] ?? TurboWatch()
        let distance = a.mode == .cool ? room - Double(set) : Double(set) - room
        if watch.offset == nil || watch.mode != a.mode.rawValue {
            let gap = Self.turboStopGap(fahrenheit: a.fahrenheit)
            watch.offset = distance > gap ? gap : 0
            watch.mode = a.mode.rawValue
            TurboGuardStore.watches[a.id] = watch
        }
        guard distance <= (watch.offset ?? 0) else { return [:] }
        // Send once; if the unit still reports Turbo three minutes later, try again.
        if let sent = watch.offSentAt, now.timeIntervalSince(sent) < 180 { return [:] }
        watch.offSentAt = now
        TurboGuardStore.watches[a.id] = watch
        return [P.turbo: 0, P.target: set]
    }

    func runTurboGuard() {
        for a in appliances {
            let cmd = turboGuardCommand(a)
            if !cmd.isEmpty { send(a.id, cmd) }
        }
    }
}
