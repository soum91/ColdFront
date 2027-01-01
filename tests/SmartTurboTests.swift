import Foundation

/// A room and an AC that behaves like the ConnectLife one: it may ignore commands, Turbo pins its own set
/// temperature to 16 or 30 °C, and a mode or temperature command cancels Turbo.
struct Sim {
    var a: Appliance
    var room: Double
    var smart: SmartAuto
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    var ignoreNext = 0
    var modesSent: [Int] = []
    var turboStarts = 0

    init(mode: ACMode, room: Double, set: Int, heat: Bool = true, acTemp: Int? = nil) {
        a = Appliance(json: ["deviceId": "test", "puid": "test", "deviceTypeCode": "006",
            "deviceFeatureCode": heat ? "201" : "200", "statusList": [
                P.power: "1", P.mode: String(mode.rawValue), P.turbo: "0", P.sleep: "0",
                P.unit: "0", P.target: String(acTemp ?? set), P.fan: "0"]])!
        self.room = room
        smart = SmartAuto(enabled: true, setpoint: set, fahrenheit: false, lastSwitch: now)
        smart.lastSet = set
        smart.lastSetF = false
        smart.lastSentTarget = set
    }

    mutating func step(user: Bool = false, startup: Bool = false) {
        let r = smart.decide(for: a, room: room, userAction: user, beginStartup: startup, now: now)
        smart = r.state
        if let m = r.props[P.mode] { modesSent.append(m) }
        if r.props[P.turbo] == 1 {
            turboStarts += 1
            precondition(r.props.count == 1, "Turbo must be sent on its own")
        }
        if !r.props.isEmpty {
            if ignoreNext > 0 { ignoreNext -= 1 } else {
                if r.props[P.mode] != nil || r.props[P.target] != nil { a.status[P.turbo] = "0" }
                for (k, v) in r.props { a.status[k] = String(v) }
                if r.props[P.turbo] == 1 { a.status[P.target] = a.mode == .cool ? "16" : "30" }
            }
        }
    }

    /// Minutes of 20 second polls. `drift`: the room follows the AC.
    mutating func run(_ minutes: Double, drift: Bool = false) {
        for _ in 0..<Int(minutes * 3) {
            now = now.addingTimeInterval(20)
            if drift {
                let speed = a.flag(P.turbo) ? 0.10 : 0.05
                let t = Double(a.targetTemp ?? 20)
                if a.mode == .cool, room > t { room -= speed }
                if a.mode == .heat, room < t { room += speed }
            }
            step()
        }
    }
}

@main
struct SmartTurboTests {
    static func main() {
        func check(_ value: Bool, _ description: String) { precondition(value, description) }

        // Reported Dec 2026: set 16, room 20, raised to 24, stayed in cooling.
        var s = Sim(mode: .cool, room: 20, set: 16)
        s.step()
        s.smart.setpoint = 24
        s.step(user: true)
        check(s.a.mode == .heat, "raising the set temp past the room heats at once")
        check(s.a.targetTemp == 24, "and sets 24")

        // Reported Jan 1 2027: cooling at 16, room 17, set to 23. The phone hadn't run Smart itself for days.
        s = Sim(mode: .cool, room: 17, set: 23, acTemp: 16)
        s.smart.expectMode = ACMode.heat.rawValue
        s.smart.expectAt = s.now.addingTimeInterval(-86400)
        s.smart.tries = 5
        s.smart.tempTries = 5
        s.smart.tempSentAt = s.now
        s.smart.personChanged(now: s.now)
        s.step(user: true)
        check(s.a.mode == .heat && s.a.targetTemp == 23, "heats to 23 in one command")
        // And 1 degree is enough when a person asked for it.
        s = Sim(mode: .cool, room: 17, set: 18, acTemp: 16)
        s.smart.personChanged(now: s.now)
        s.step(user: true)
        check(s.a.mode == .heat, "1 degree is enough after a change")

        // Same, without being told that a person did it, and with the AC ignoring two commands.
        s = Sim(mode: .cool, room: 20, set: 16)
        s.step()
        s.smart.setpoint = 24
        s.ignoreNext = 2
        s.step()
        check(s.a.mode == .cool, "first command ignored")
        s.run(4)
        check(s.a.mode == .heat, "sent again until the AC switches")
        check(s.modesSent == [1, 1, 1], "only as often as needed, sent \(s.modesSent)")
        s.run(30)
        check(s.modesSent.count == 3, "no more commands after that")

        // Reaching the set temp while heating must not flip to cooling (18 -> 23, cooled at 23).
        s = Sim(mode: .cool, room: 18, set: 18)
        s.step()
        s.smart.setpoint = 23
        s.step(user: true)
        for r in [20.0, 23.0, 23.4, 24.5, 25.9] { s.room = r; s.run(20) }
        check(s.a.mode == .heat, "holds heat inside the band")
        s.room = 26.2
        s.run(3)
        check(s.a.mode == .heat, "waits for the reading to hold")
        s.run(5)
        check(s.a.mode == .cool, "cools once past the band")

        // Turbo startup: alone, after the mode is confirmed, ends short of the other mode's threshold.
        for (from, room, want) in [(ACMode.heat, 27.0, ACMode.cool), (.cool, 13.0, .heat)] {
            s = Sim(mode: from, room: room, set: 20)
            s.step(user: true, startup: true)
            check(s.a.mode == want && s.turboStarts == 0, "mode first")
            s.run(3)
            check(s.a.flag(P.turbo), "then Turbo")
            s.run(240, drift: true)
            check(s.turboStarts == 1, "one Turbo per activation")
            check(!s.a.flag(P.turbo), "Turbo ends")
            check(s.a.targetTemp == 20, "set temp restored, AC has \(s.a.targetTemp ?? -1)")
            check(s.modesSent == [want.rawValue], "no reversal, sent \(s.modesSent)")
        }

        // Turbo that won't be useful, or can't run.
        s = Sim(mode: .cool, room: 24, set: 24)
        s.step(user: true, startup: true); s.run(5)
        check(s.turboStarts == 0, "no boost at the set temp")
        s = Sim(mode: .cool, room: 27, set: 20)
        s.a.status[P.sleep] = "1"
        s.step(user: true, startup: true); s.run(5)
        check(s.turboStarts == 0, "no boost with Sleep on")

        // Turbo by hand under Smart: its 16 is left alone while it runs and corrected after.
        s = Sim(mode: .cool, room: 25, set: 22)
        s.step(); s.run(1)
        s.a.status[P.turbo] = "1"; s.a.status[P.target] = "16"
        s.run(1)
        check(s.a.flag(P.turbo), "Smart leaves a running Turbo on")
        s.run(120, drift: true)
        check(!s.a.flag(P.turbo) && s.a.targetTemp == 22 && s.a.mode == .cool, "ended and restored")

        // Cool-only units use fan instead of heat.
        s = Sim(mode: .cool, room: 20, set: 24, heat: false)
        s.step(user: true, startup: true); s.run(5)
        check(s.a.mode != .heat && s.turboStarts == 0, "never heats a cool-only unit")

        // No room reading: change nothing, start when it arrives.
        let blank = Sim(mode: .cool, room: 20, set: 24)
        check(blank.smart.decide(for: blank.a, room: nil, userAction: true, now: blank.now).props[P.mode] == nil, "no switch without a room reading")

        check(SmartAuto.turboReached(mode: .heat, room: 77.5, set: 75, band: 5, fahrenheit: true), "Fahrenheit threshold")
        check(!SmartAuto.turboReached(mode: .cool, room: 73, set: 75, band: 5, fahrenheit: true), "Fahrenheit before threshold")
        print("Smart Turbo regression checks passed")
    }
}
