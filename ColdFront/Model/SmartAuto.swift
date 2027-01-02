import Foundation

/// Thermostat-style auto: ColdFront flips the unit between Cool and Heat (Fan on cool-only units)
/// around one setpoint. The unit's own thermostat does the fine control inside each mode;
/// ColdFront only changes mode when the room is well outside the band, and it changes it rarely.
///
/// Every command makes the unit beep and wake its display, so this is deliberately lazy:
/// it never re-sends something it already sent, it waits for a reading to hold before acting,
/// and it enforces a long minimum time in each mode to protect the compressor.
struct SmartAuto: Codable, Equatable {
    var enabled: Bool
    var setpoint: Int
    var fahrenheit: Bool
    var lastSwitch: Date?

    /// Degrees past the setpoint before a mode flip, in the setpoint's unit. Default 3 °C / 5 °F.
    var band: Int?
    /// Mode the room is asking for, and when it started asking (must hold before we act).
    var pendingMode: Int?
    var pendingSince: Date?
    /// Last command ColdFront sent, so it is never repeated.
    var lastSentMode: Int?
    var lastSentTarget: Int?
    /// Nil = no startup boost, false = waiting for a usable room reading, true = Turbo is running.
    /// Optional so previously saved Smart Auto settings still decode normally.
    var startupTurbo: Bool?
    var turboMode: Int?

    /// A change made by a person that the AC hasn't carried out yet. It stays until the AC reports it, so one
    /// failed or ignored command can't strand it behind the switch timer.
    var force: Bool?
    var directed: Bool?
    var lastSet: Int?
    var lastSetF: Bool?
    /// Mode that was sent and isn't confirmed by the AC yet.
    var expectMode: Int?
    var expectAt: Date?
    var tries: Int?
    var tempSentAt: Date?
    var tempTries: Int?
    var turboSentAt: Date?

    enum Phase: String { case cooling, heating, idle }

    /// Minimum time in a mode before ColdFront will flip it again.
    static let minDwell: TimeInterval = 10 * 60
    /// The room must stay out of band this long before a flip (filters sensor noise and door openings).
    static let confirmFor: TimeInterval = 5 * 60
    /// The AC hasn't reported the new mode: send it again after this long (slower after three tries).
    static let resendAfter: TimeInterval = 75

    static let turboMax: TimeInterval = 60 * 60

    /// A number Turbo puts on the AC itself. ConnectLife can show it before it shows Turbo.
    static func turboLike(_ t: Int, mode: ACMode, fahrenheit: Bool) -> Bool {
        mode == .heat ? t >= (fahrenheit ? 86 : 30) : t <= (fahrenheit ? 64 : 18)
    }

    /// Where Smart ends Turbo: past the set temperature by up to 3 °C, but never more than half the band. Running
    /// 3 °C past with a 3 °C band landed exactly where Smart switches to the opposite mode.
    static func turboStopTarget(mode: ACMode, set: Int, band: Int, fahrenheit: Bool) -> Double? {
        let past = min(fahrenheit ? 5.4 : 3.0, Double(band) / 2)
        switch mode {
        case .heat: return Double(set) + past
        case .cool: return Double(set) - past
        default: return nil
        }
    }

    static func turboReached(mode: ACMode, room: Double, set: Int, band: Int, fahrenheit: Bool) -> Bool {
        guard let stop = turboStopTarget(mode: mode, set: set, band: band, fahrenheit: fahrenheit) else { return false }
        return mode == .heat ? room >= stop : room <= stop
    }

    static func defaultBand(fahrenheit: Bool) -> Int { fahrenheit ? 5 : 3 }

    /// Band in the device's current unit.
    func band(for a: Appliance) -> Int {
        let b = band ?? Self.defaultBand(fahrenheit: fahrenheit)
        guard fahrenheit != a.fahrenheit else { return b }
        return max(1, a.fahrenheit ? Int((Double(b) * 9 / 5).rounded()) : Int((Double(b) * 5 / 9).rounded()))
    }

    /// Setpoint expressed in the unit the device is currently using.
    func target(for a: Appliance) -> Int {
        guard fahrenheit != a.fahrenheit else { return setpoint }
        return a.fahrenheit
            ? Int((Double(setpoint) * 9 / 5 + 32).rounded())
            : Int(((Double(setpoint) - 32) * 5 / 9).rounded())
    }

    func phase(of a: Appliance) -> Phase {
        switch a.mode {
        case .cool: return .cooling
        case .heat: return .heating
        default: return .idle
        }
    }

    /// A person just changed something: act on it now, whatever this phone last thought was going on (the bridge
    /// may have run Smart for days in between), and keep at it until the AC reports it.
    mutating func personChanged(now: Date = Date()) {
        force = true
        directed = true
        tries = 0
        tempTries = 0
        lastSentTarget = nil
        pendingMode = nil
        pendingSince = nil
        if now.timeIntervalSince(expectAt ?? .distantPast) > 60 { expectMode = nil }
    }

    /// Work out what (if anything) to send. Returns the props plus the updated state to store.
    /// Same rules as the bridge's SmartCore.h (soum91/keystone): change both together.
    /// `userAction` is true when a person just did something: that bypasses the hold and dwell timers.
    /// `reported` is false while `a` shows what the app just sent rather than what the AC says.
    func decide(for a: Appliance, room: Double?, userAction: Bool,
                beginStartup: Bool = false, reported: Bool = true, now: Date = Date()) -> (props: [String: Int], state: SmartAuto) {
        var s = self
        guard enabled, a.online, a.isOn else {
            s.startupTurbo = nil
            s.turboMode = nil
            s.expectMode = nil
            return ([:], s)
        }
        if beginStartup {
            s.startupTurbo = false
            s.turboMode = nil
        }

        let set = target(for: a)
        let band = band(for: a)
        let gap = a.fahrenheit ? 2.0 : 1.0
        let idleMode: ACMode = a.heatSupported ? .heat : .fan
        let diff = room.map { $0 - Double(set) }

        if let last = s.lastSet, s.lastSetF == a.fahrenheit, last != set {
            s.force = true; s.directed = true; s.tries = 0; s.tempTries = 0
        }
        s.lastSet = set
        s.lastSetF = a.fahrenheit
        if userAction { s.force = true; s.tries = 0; s.tempTries = 0 }

        // For a few seconds after a command the app shows what it sent, so only count it as done after that.
        if reported, s.expectMode == a.mode.rawValue, now.timeIntervalSince(s.expectAt ?? .distantPast) >= 12 {
            s.expectMode = nil
            s.tries = 0
        }
        let current = s.expectMode.flatMap(ACMode.init(rawValue:)) ?? a.mode
        let inSmartMode = current == .cool || current == idleMode

        // What the room is asking for.
        var wanted: ACMode = inSmartMode ? current : .cool
        if let diff {
            if s.startupTurbo == false || s.directed == true, abs(diff) >= gap {
                wanted = diff > 0 ? .cool : idleMode
            } else if diff >= Double(band) {
                wanted = .cool
            } else if diff <= -Double(band) {
                wanted = idleMode
            } else if !inSmartMode {
                wanted = diff >= 0 ? .cool : idleMode
            }
        }

        var props: [String: Int] = [:]
        if wanted != a.mode {
            if s.expectMode == wanted.rawValue {
                let wait = (s.tries ?? 0) < 3 ? Self.resendAfter : 10 * 60
                if now.timeIntervalSince(s.expectAt ?? .distantPast) >= wait { props[P.mode] = wanted.rawValue }
            } else if s.force == true || !inSmartMode || (s.startupTurbo == false && room != nil) {
                props[P.mode] = wanted.rawValue
            } else {
                // Require the reading to hold, and respect the minimum time in the current mode.
                if s.pendingMode != wanted.rawValue {
                    s.pendingMode = wanted.rawValue
                    s.pendingSince = now
                }
                let held = now.timeIntervalSince(s.pendingSince ?? now) >= Self.confirmFor
                let dwellOK = s.lastSwitch.map { now.timeIntervalSince($0) >= Self.minDwell } ?? true
                if held && dwellOK { props[P.mode] = wanted.rawValue }
            }
        } else {
            s.pendingMode = nil
            s.pendingSince = nil
            if let e = s.expectMode, e != wanted.rawValue { s.expectMode = nil }
            if reported, s.expectMode == nil, room != nil { s.force = nil; s.directed = nil }
        }

        let final = props[P.mode].flatMap(ACMode.init(rawValue:)) ?? current

        // Turbo. The AC moves its own set temperature while it runs, so that number is ignored and put back after.
        let boosting = s.startupTurbo == true
        if boosting, !a.flag(P.turbo), now.timeIntervalSince(s.turboSentAt ?? .distantPast) > 3 * 60 {
            s.startupTurbo = nil      // ended by hand, or never took
            s.turboMode = nil
        }
        let turboOn = a.flag(P.turbo) || s.startupTurbo == true
        if turboOn {
            let boostMode = s.turboMode.flatMap(ACMode.init(rawValue:)) ?? current
            let reached = room.map { Self.turboReached(mode: boostMode, room: $0, set: set, band: band, fahrenheit: a.fahrenheit) } ?? false
            let tooLong = boosting && now.timeIntervalSince(s.turboSentAt ?? now) >= Self.turboMax
            if reached || tooLong || boostMode != final || !boostMode.allowsTemperature {
                props[P.turbo] = 0
                if boosting { props[P.fan] = FanSpeed.auto.rawValue }
                if final.allowsTemperature { props[P.target] = set }
                s.startupTurbo = nil
                s.turboMode = nil
            }
        }

        // Set temperature: when it changed, and up to three times if the AC doesn't take it. Not during Turbo.
        if final.allowsTemperature, props[P.target] == nil, a.targetTemp != set, !turboOn {
            let again = now.timeIntervalSince(s.tempSentAt ?? .distantPast) >= 3 * 60 && (s.tempTries ?? 0) < 3
            if props[P.mode] != nil || s.lastSentTarget != set || again { props[P.target] = set }
        }

        // One startup Turbo per activation, on its own, once the AC is in the right mode at the right temperature
        // (a mode or temperature command cancels Turbo). Never with Sleep on.
        if s.startupTurbo == false, let diff {
            let useful = a.has(P.turbo) && (a.int(P.sleep) ?? 0) == 0
                && ((wanted == .cool && diff >= gap) || (wanted == .heat && diff <= -gap))
            if !useful || turboOn {
                s.startupTurbo = nil
            } else if props.isEmpty, a.mode == wanted, s.expectMode == nil, a.targetTemp == set {
                props[P.turbo] = 1
                s.startupTurbo = true
                s.turboMode = wanted.rawValue
                s.turboSentAt = now
            }
        }

        if let m = props[P.mode] {
            s.expectMode = m
            s.expectAt = now
            s.tries = (s.tries ?? 0) + 1
            s.lastSwitch = now
            s.lastSentMode = m
            s.pendingMode = nil
            s.pendingSince = nil
        }
        if let t = props[P.target] {
            s.tempTries = s.lastSentTarget == t ? (s.tempTries ?? 0) + 1 : 1
            s.lastSentTarget = t
            s.tempSentAt = now
        }
        return (props, s)
    }
}

enum SmartAutoStore {
    private static let key = "smartAuto.v2"

    static func load() -> [String: SmartAuto] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let dict = try? JSONDecoder().decode([String: SmartAuto].self, from: data) else { return [:] }
        return dict
    }

    static func save(_ dict: [String: SmartAuto]) {
        if let data = try? JSONEncoder().encode(dict) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}
