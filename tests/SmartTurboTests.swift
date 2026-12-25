import Foundation

@main
struct SmartTurboTests {
    static func main() {
        func appliance(_ mode: ACMode, turbo: Bool = false, fahrenheit: Bool = false, heat: Bool = true) -> Appliance {
            Appliance(json: ["deviceId": "test", "puid": "test", "deviceTypeCode": "006",
                "deviceFeatureCode": heat ? "201" : "200", "statusList": [
                    P.power: "1", P.mode: String(mode.rawValue), P.turbo: turbo ? "1" : "0",
                    P.unit: fahrenheit ? "1" : "0", P.target: fahrenheit ? "75" : "24"]])!
        }
        func check(_ value: Bool, _ description: String) {
            precondition(value, description)
        }
        let now = Date()
        let smart = SmartAuto(enabled: true, setpoint: 24, fahrenheit: false, lastSwitch: now)
        let heatStart = smart.decide(for: appliance(.cool), room: 23, userAction: false, beginStartup: true, now: now)
        check(heatStart.props[P.mode] == ACMode.heat.rawValue && heatStart.props[P.turbo] == 1, "cold start chooses heat inside band")
        let coolStart = smart.decide(for: appliance(.heat), room: 25, userAction: false, beginStartup: true, now: now)
        check(coolStart.props[P.mode] == ACMode.cool.rawValue && coolStart.props[P.turbo] == 1, "cold start chooses cool inside band")
        for (mode, state, before, at) in [(ACMode.heat, heatStart.state, 26.9, 27.0), (.cool, coolStart.state, 21.1, 21.0)] {
            let a = appliance(mode, turbo: true)
            check(state.decide(for: a, room: 24, userAction: false, now: now).props[P.turbo] == nil, "keep Turbo at setpoint")
            check(state.decide(for: a, room: before, userAction: false, now: now).props[P.turbo] == nil, "keep Turbo before threshold")
            let stopped = state.decide(for: a, room: at, userAction: false, now: now)
            check(stopped.props[P.turbo] == 0 && stopped.props[P.fan] == FanSpeed.auto.rawValue, "stop startup at threshold")
            check(smart.decide(for: a, room: at, userAction: false, now: now).props[P.turbo] == 0, "stop manual at same threshold")
            check(stopped.state.decide(for: appliance(mode), room: before, userAction: false, now: now).props[P.turbo] == nil, "no rearm after stop")
        }
        check(smart.decide(for: appliance(.heat), room: 24, userAction: true, beginStartup: true, now: now).props[P.turbo] != 1, "no boost at setpoint")
        check(smart.decide(for: appliance(.cool, heat: false), room: 23, userAction: true, beginStartup: true, now: now).props[P.turbo] != 1, "no heating on cool-only unit")
        check(smart.decide(for: appliance(.heat), room: nil, userAction: true, beginStartup: true, now: now).state.startupTurbo == false, "wait for room reading")
        check(SmartAuto.turboReached(mode: .heat, room: 80.4, set: 75, fahrenheit: true), "Fahrenheit threshold")
        check(!SmartAuto.turboReached(mode: .cool, room: 69.7, set: 75, fahrenheit: true), "Fahrenheit before threshold")
        // Reaching the setpoint while heating must never flip to cooling (Dec 2026 report: 18 -> 23, cooled at 23).
        let at23 = SmartAuto(enabled: true, setpoint: 23, fahrenheit: false, lastSwitch: now)
        for room in [23.0, 23.4, 24.5, 25.9] {
            check(at23.decide(for: appliance(.heat), room: room, userAction: false, now: now).props[P.mode] == nil,
                  "heating holds inside the band at \(room)")
        }
        let past = at23.decide(for: appliance(.heat), room: 26.2, userAction: false, now: now.addingTimeInterval(60))
        check(past.props[P.mode] == nil, "no flip before the reading holds and the dwell passes")
        check(at23.decide(for: appliance(.heat), room: 23.3, userAction: false, beginStartup: true, now: now).props[P.mode] == nil,
              "cold start ignores a Govee reading a few tenths over the setpoint")
        print("Smart Turbo regression checks passed")
    }
}
