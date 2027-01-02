import Foundation
import SwiftUI

@MainActor
final class Store: ObservableObject {
    static let shared = Store()

    @Published var appliances: [Appliance] = []
    @Published var loggedIn = false
    @Published var busy = false
    @Published var error: String?
    @Published var lastUpdated: Date?
    @Published var smart: [String: SmartAuto] = SmartAutoStore.load() {
        didSet {
            SmartAutoStore.save(smart)
            // Only the person's changes matter to the bridge (enabled, setpoint, band), not bookkeeping.
            let changed = smart.contains { id, s in
                let o = oldValue[id]
                return o?.enabled != s.enabled || o?.setpoint != s.setpoint || o?.band != s.band || o?.fahrenheit != s.fahrenheit
            }
            if changed { pushSmartAutoToBridge() }
        }
    }
    @Published var scenes: [ACScene] = ScenesStore.load() {
        didSet {
            ScenesStore.save(scenes)
            Geo.shared.sync()
            pushSmartAutoToBridge()
        }
    }

    private var client: (any ACCloud)?
    private var pollTask: Task<Void, Never>?
    /// Suppress poll overwrites for a few seconds after a command so the UI doesn't snap back.
    private var pendingUntil: [String: Date] = [:]
    /// Said by the last command check, when the AC didn't do what it was told.
    @Published var notice: String?
    private var commandSeq: [String: Int] = [:]
    private var settling: [String: Task<Void, Never>] = [:]

    init() {
        if let creds = Keychain.load() {
            client = ConnectLifeClient(username: creds.user, password: creds.pass)
            loggedIn = true
        }
    }

    /// For the app tests: a stand-in for the cloud.
    init(cloud: any ACCloud) {
        client = cloud
        loggedIn = true
    }

    var savedUsername: String { Keychain.load()?.user ?? "" }

    func login(user: String, pass: String) async {
        busy = true; error = nil
        defer { busy = false }
        let c = ConnectLifeClient(username: user, password: pass)
        do {
            try await c.login()
            Keychain.save(user: user, pass: pass)
            client = c
            loggedIn = true
            await refresh()
        } catch {
            self.error = error.localizedDescription
        }
    }

    func logout() {
        stopPolling()
        Keychain.clear()
        client = nil
        appliances = []
        loggedIn = false
        publishWidgetState()
    }

    func refresh() async {
        guard let client else { return }
        do {
            var fresh = try await client.appliances()
            let now = Date()
            // Keep optimistic values for devices with a command in flight.
            for i in fresh.indices {
                if let until = pendingUntil[fresh[i].id], until > now,
                   let local = appliances.first(where: { $0.id == fresh[i].id }) {
                    fresh[i].status = local.status
                }
            }
            let coldStarts = observedColdStarts(fresh)
            appliances = fresh
            observeTurbo(fresh)
            lastUpdated = now
            Task { await self.syncSmartAutoFromBridge() }
            error = nil
            bridgeWatchdog()
            runSmartAuto(coldStarts: coldStarts)
            runTurboGuard()
            History.shared.record(self)
            publishWidgetState()
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Background app refresh: poll once and apply Smart Auto, awaiting the writes so iOS doesn't suspend us mid-request.
    func backgroundTick() async {
        guard let client else { return }
        guard let fresh = try? await client.appliances() else { return }
        let coldStarts = observedColdStarts(fresh)
        appliances = fresh
        observeTurbo(fresh)
        lastUpdated = Date()
        await syncSmartAutoFromBridge()   // also brings in the bridge's Govee reading for the room temperature
        History.shared.record(self)
        defer { History.shared.save() }
        bridgeWatchdog()
        for a in fresh where !bridgeOwnsAuto {
            let kicked = HomeBridgeSync.kick.remove(a.id) != nil
            if kicked { smart[a.id]?.personChanged() }
            guard let st = smartAuto(a) else { continue }
            let (cmd, next) = st.decide(for: a, room: roomTemp(a).value, userAction: kicked,
                                        beginStartup: coldStarts.contains(a.id))
            if next != st { smart[a.id] = next }
            if !cmd.isEmpty {
                try? await client.set(puid: a.puid, properties: cmd.mapValues(String.init))
            }
        }
        for a in fresh {
            let cmd = turboGuardCommand(a)
            if !cmd.isEmpty { try? await client.set(puid: a.puid, properties: cmd.mapValues(String.init)) }
        }
        // Background refresh must publish the new room reading, too.
        publishWidgetState()
    }

    func startPolling(every seconds: Double = 20) {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: .seconds(seconds))
            }
        }
    }

    func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    func appliance(_ id: String) -> Appliance? { appliances.first { $0.id == id } }

    /// What else has to go along with a command, because of how the AC treats Turbo.
    private func complete(_ a: Appliance, _ props: [String: Int]) -> [String: Int] {
        var p = props
        if props[P.turbo] == 1 {
            // These and Turbo exclude each other on the AC.
            for k in [P.sleep, P.mute, P.eco] where (a.int(k) ?? 0) > 0 && p[k] == nil { p[k] = 0 }
        } else if a.flag(P.turbo), props[P.turbo] == nil,
                  props[P.mode] != nil || props[P.target] != nil || props[P.fan] != nil {
            p[P.turbo] = 0   // picking a mode, temperature or fan speed ends Turbo, like on the remote
            if props[P.target] == nil, let t = normalTarget(a) { p[P.target] = t }
        }
        return p
    }

    /// Send properties, update the UI immediately, roll back on failure, then check that the AC did it.
    func send(_ id: String, _ raw: [String: Int]) {
        guard let client, let idx = appliances.firstIndex(where: { $0.id == id }) else { return }
        let before = appliances[idx]
        let props = complete(before, raw)
        for (k, v) in props { appliances[idx].status[k] = String(v) }
        observeTurbo([appliances[idx]], own: true)
        pendingUntil[id] = Date().addingTimeInterval(8)
        notice = nil
        let seq = (commandSeq[id] ?? 0) + 1
        commandSeq[id] = seq
        let puid = before.puid
        Task {
            do {
                try await client.set(puid: puid, properties: props.mapValues(String.init))
                await BackgroundTime.run { await self.check(id, puid: puid, props: props, seq: seq) }
            } catch {
                if let i = appliances.firstIndex(where: { $0.id == id }) { appliances[i] = before }
                pendingUntil[id] = nil
                self.error = error.localizedDescription
            }
        }
    }

    /// ConnectLife saying "OK" only means it took the command. Read the AC back, send once more if it didn't
    /// change, and say so if it still didn't. Dropped as soon as a newer command is sent.
    private func check(_ id: String, puid: String, props: [String: Int], seq: Int) async {
        for attempt in 1...2 {
            try? await Task.sleep(for: .seconds(12))
            guard commandSeq[id] == seq, let client,
                  let now = try? await client.appliances().first(where: { $0.id == id }), commandSeq[id] == seq else { return }
            var missed: [String] = []
            for (key, name) in [(P.power, "power"), (P.mode, "mode"), (P.turbo, "Turbo"), (P.target, "temperature")] {
                guard let want = props[key], now.has(key), now.int(key) != want else { continue }
                if key != P.power, !now.isOn { continue }
                if key == P.target, now.flag(P.turbo) || !now.mode.allowsTemperature { continue }
                missed.append(name)
            }
            if missed.isEmpty { return }
            if attempt == 1, now.online {
                try? await client.set(puid: puid, properties: props.mapValues(String.init))
            } else {
                notice = now.online ? "The AC didn't change its \(missed.joined(separator: " and ")). Sent it twice."
                                    : "ConnectLife says the AC is offline, so it didn't get that."
                return
            }
        }
    }

    // MARK: Smart Auto

    enum RoomSource { case govee, ac, none }

    /// Room temperature Smart should act on, in the device's unit: the linked Govee when its
    /// reading is under 5 minutes old (and not switched off for this AC), otherwise the AC's own sensor.
    func roomTemp(_ a: Appliance) -> (value: Double?, source: RoomSource) {
        let g = Govee.shared
        if g.acOnly[a.id] != true, let r = g.reading(for: a.id), r.isFresh {
            return (a.fahrenheit ? r.tempC * 9 / 5 + 32 : r.tempC, .govee)
        }
        if let t = a.indoorTemp { return (Double(t), .ac) }
        return (nil, .none)
    }

    func smartAuto(_ a: Appliance) -> SmartAuto? {
        guard let s = smart[a.id], s.enabled else { return nil }
        return s
    }

    /// Setpoint the dial should show: Smart Auto's own target when it's on, otherwise the unit's.
    func displayedTarget(_ a: Appliance) -> Int? {
        smartAuto(a)?.target(for: a) ?? normalTarget(a)
    }

    func enableSmartAuto(_ a: Appliance) {
        let seed = normalTarget(a).flatMap { a.mode.allowsTemperature ? $0 : nil }
            ?? (a.fahrenheit ? 72 : 22)
        let keepBand = smart[a.id]?.band
        smart[a.id] = SmartAuto(enabled: true, setpoint: seed, fahrenheit: a.fahrenheit, lastSwitch: nil, band: keepBand)
        smart[a.id]?.personChanged()
        takeCharge()
        var cur = a
        cur.status[P.power] = "1"
        applySmart(cur, userAction: true, beginStartup: true, extra: a.isOn ? [:] : [P.power: 1])
    }

    func disableSmartAuto(_ id: String) {
        smart[id]?.enabled = false
        smart[id]?.startupTurbo = nil
        smart[id]?.turboMode = nil
    }

    /// Switch band (degrees past the setpoint before Smart flips mode), in the device's current unit.
    func setBand(_ a: Appliance, _ b: Int) {
        guard var s = smart[a.id] else { return }
        let inSetpointUnit = s.fahrenheit == a.fahrenheit ? b
            : (s.fahrenheit ? Int((Double(b) * 9 / 5).rounded()) : Int((Double(b) * 5 / 9).rounded()))
        s.band = max(1, inSetpointUnit)
        smart[a.id] = s
    }

    /// Detect a confirmed off-to-on transition, including a physical remote power-on.
    /// Do not treat the first poll of an already running AC as a cold start.
    private func observedColdStarts(_ fresh: [Appliance]) -> Set<String> {
        Set(fresh.filter { a in
            a.online && a.isOn && appliances.contains { $0.id == a.id && $0.online && !$0.isOn }
        }.map(\.id))
    }

    /// Called after every poll.
    func runSmartAuto(coldStarts: Set<String> = []) {
        guard !bridgeOwnsAuto else { return }   // the bridge decides
        for a in appliances where smartAuto(a) != nil {
            let kicked = HomeBridgeSync.kick.remove(a.id) != nil
            if kicked { smart[a.id]?.personChanged() }
            applySmart(a, userAction: kicked, beginStartup: coldStarts.contains(a.id))
        }
    }

    private func applySmart(_ a: Appliance, userAction: Bool, beginStartup: Bool = false,
                            extra: [String: Int] = [:]) {
        guard let st = smartAuto(a) else { return }
        let (props, next) = st.decide(for: a, room: roomTemp(a).value, userAction: userAction,
                                      beginStartup: beginStartup, reported: (pendingUntil[a.id] ?? .distantPast) < Date())
        if next != st { smart[a.id] = next }
        let cmd = props.merging(extra) { $1 }
        if !cmd.isEmpty { send(a.id, cmd) }
    }

    /// Someone just used Smart on this phone: the phone carries it out itself and runs Smart until the AC and the
    /// bridge both have it. Leaving it to the bridge meant nothing at all happened when the bridge missed it.
    private func takeCharge() {
        HomeBridgeSync.userChangeAt = Date()
        if bridgeHasAC { HomeBridgeSync.handsOnUntil = Date().addingTimeInterval(10 * 60) }
    }

    /// Smart's command for something a person just did, for callers that send it themselves (widgets, Control
    /// Center, Siri).
    func smartCommand(_ a: Appliance, turningOn: Bool = false) -> [String: Int] {
        guard smartAuto(a) != nil else { return [:] }
        takeCharge()
        smart[a.id]?.personChanged()
        guard let st = smartAuto(a) else { return [:] }
        var cur = a
        if turningOn { cur.status[P.power] = "1" }
        let (props, next) = st.decide(for: cur, room: roomTemp(a).value, userAction: true, beginStartup: turningOn)
        smart[a.id] = next
        return turningOn ? props.merging([P.power: 1]) { $1 } : props
    }

    /// Waits a second for more taps on + and -, so 16 to 23 is one command and one beep.
    private func settleSmart(_ id: String) {
        settling[id]?.cancel()
        settling[id] = Task {
            await BackgroundTime.run {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let a = self.appliances.first(where: { $0.id == id }), a.isOn else { return }
                self.applySmart(a, userAction: true)
            }
        }
    }

    // MARK: Convenience commands

    func setPower(_ a: Appliance, _ on: Bool) {
        if on, smartAuto(a) != nil {
            smart[a.id]?.personChanged()
            takeCharge()
            var cur = a
            cur.status[P.power] = "1"
            applySmart(cur, userAction: true, beginStartup: true, extra: [P.power: 1])
            return
        }
        var p = [P.power: on ? 1 : 0]
        if !on, smartAuto(a)?.startupTurbo == true { p[P.turbo] = 0 }
        if !on { smart[a.id]?.startupTurbo = nil; smart[a.id]?.turboMode = nil }
        if on, a.mode.allowsTemperature, let t = normalTarget(a) { p[P.target] = t }
        send(a.id, p)
    }

    func setMode(_ a: Appliance, _ m: ACMode) {
        if m == .auto {
            enableSmartAuto(a)
            return
        }
        let boosted = smartAuto(a)?.startupTurbo == true
        disableSmartAuto(a.id)
        var p = [P.power: 1, P.mode: m.rawValue]
        if boosted { p[P.turbo] = 0 }
        if m.allowsTemperature, let t = normalTarget(a) { p[P.target] = t }
        send(a.id, p)
    }

    /// The unit's own auto mode (it picks its own setpoint): Smart Auto steps aside.
    func setUnitAuto(_ a: Appliance) {
        let boosted = smartAuto(a)?.startupTurbo == true
        disableSmartAuto(a.id)
        var p = [P.power: 1, P.mode: ACMode.auto.rawValue]
        if boosted { p[P.turbo] = 0 }
        send(a.id, p)
    }

    func setTemp(_ a: Appliance, _ t: Int) {
        let clamped = min(max(t, a.tempRange.lowerBound), a.tempRange.upperBound)
        if var s = smartAuto(a) {
            s.setpoint = clamped
            s.fahrenheit = a.fahrenheit
            s.personChanged()
            takeCharge()
            smart[a.id] = s
            settleSmart(a.id)
            return
        }
        send(a.id, [P.target: clamped])
    }

    func setFan(_ a: Appliance, _ f: FanSpeed) {
        var p = [P.fan: f.rawValue]
        if smartAuto(a)?.startupTurbo == true {
            p[P.turbo] = 0
            smart[a.id]?.startupTurbo = nil
            smart[a.id]?.turboMode = nil
        }
        send(a.id, p)
    }

    func toggle(_ a: Appliance, _ key: String) {
        if key == P.turbo {
            smart[a.id]?.startupTurbo = nil
            smart[a.id]?.turboMode = nil
        }
        send(a.id, [key: a.flag(key) ? 0 : 1])
    }

    func setUnit(_ a: Appliance, fahrenheit: Bool) {
        guard fahrenheit != a.fahrenheit else { return }
        var p = [P.unit: fahrenheit ? 1 : 0]
        if let t = a.targetTemp {
            let converted = fahrenheit ? Int((Double(t) * 9 / 5 + 32).rounded()) : Int(((Double(t) - 32) * 5 / 9).rounded())
            p[P.target] = converted
        }
        if var s = smartAuto(a) {
            var asDevice = a
            asDevice.status[P.unit] = fahrenheit ? "1" : "0"
            s.setpoint = s.target(for: asDevice)
            s.fahrenheit = fahrenheit
            smart[a.id] = s
        }
        send(a.id, p)
    }

    // MARK: Scenes

    /// Send and wait for the server to accept (used by scenes and Shortcuts, where the process may be suspended right after).
    func commit(_ id: String, _ raw: [String: Int]) async throws {
        guard let client, let idx = appliances.firstIndex(where: { $0.id == id }) else {
            throw ConnectLifeClient.ClientError.unexpected("Not signed in")
        }
        let before = appliances[idx]
        let props = complete(before, raw)
        for (k, v) in props { appliances[idx].status[k] = String(v) }
        observeTurbo([appliances[idx]], own: true)
        pendingUntil[id] = Date().addingTimeInterval(8)
        notice = nil
        let seq = (commandSeq[id] ?? 0) + 1
        commandSeq[id] = seq
        do {
            try await client.set(puid: before.puid, properties: props.mapValues(String.init))
            Task { await check(id, puid: before.puid, props: props, seq: seq) }
            publishWidgetState()
        } catch {
            if let i = appliances.firstIndex(where: { $0.id == id }) { appliances[i] = before }
            pendingUntil[id] = nil
            self.error = error.localizedDescription
            throw error
        }
    }

    /// Apply a scene to every online AC on the account.
    func runScene(_ scene: ACScene) async throws {
        if appliances.isEmpty { await refresh() }
        let targets = appliances.filter { $0.isAirConditioner && $0.online }
        guard !targets.isEmpty else { throw ConnectLifeClient.ClientError.unexpected("No online air conditioner") }
        for a in targets {
            let props = sceneProps(scene, a)
            if !props.isEmpty { try await commit(a.id, props) }
        }
    }

    private func sceneProps(_ s: ACScene, _ a: Appliance) -> [String: Int] {
        guard s.power else { return [P.power: 0] }
        var p: [String: Int] = [P.power: 1]
        let temp: Int? = s.temp.map { t in
            let v = s.tempFahrenheit == a.fahrenheit ? t
                : (a.fahrenheit ? Int((Double(t) * 9 / 5 + 32).rounded()) : Int(((Double(t) - 32) * 5 / 9).rounded()))
            return min(max(v, a.tempRange.lowerBound), a.tempRange.upperBound)
        }
        var on = a
        on.status[P.power] = "1"

        func runSmart(_ from: SmartAuto, beginStartup: Bool = false) {
            var st = from
            st.personChanged()
            takeCharge()
            let (props, next) = st.decide(for: on, room: roomTemp(a).value,
                                          userAction: true, beginStartup: beginStartup)
            smart[a.id] = next
            p.merge(props) { $1 }
        }

        if let m = s.acMode {
            if m == .auto {
                var st = smart[a.id] ?? SmartAuto(enabled: true, setpoint: temp ?? normalTarget(a) ?? (a.fahrenheit ? 72 : 22),
                                                 fahrenheit: a.fahrenheit, lastSwitch: nil)
                st.enabled = true
                if let temp { st.setpoint = temp; st.fahrenheit = a.fahrenheit }
                runSmart(st, beginStartup: !a.isOn || smartAuto(a) == nil)
            } else {
                if smartAuto(a)?.startupTurbo == true {
                    p[P.turbo] = 0
                }
                disableSmartAuto(a.id)
                p[P.mode] = m.rawValue
                if m.allowsTemperature, let t = temp ?? normalTarget(a) { p[P.target] = t }
            }
        } else if var st = smartAuto(a) {
            if let temp { st.setpoint = temp; st.fahrenheit = a.fahrenheit }
            runSmart(st)
        } else if let temp, a.mode.allowsTemperature {
            p[P.target] = temp
        }

        if let f = s.fan, p[P.turbo] != 1 { p[P.fan] = f }
        for (key, value) in [(P.sleep, s.sleep), (P.eco, s.eco), (P.dimmer, s.dimmer)] {
            if let v = value, a.has(key) { p[key] = v ? 1 : 0 }
        }
        return p
    }

    func saveScene(_ s: ACScene) {
        if let i = scenes.firstIndex(where: { $0.id == s.id }) { scenes[i] = s } else { scenes.append(s) }
    }

    func deleteScene(_ s: ACScene) { scenes.removeAll { $0.id == s.id } }

    func energy(_ a: Appliance, stat: String) async -> (Double?, [String: Double]) {
        guard let client else { return (nil, [:]) }
        do {
            let r = try await client.energy(for: a, stat: stat)
            return (r.total, r.curve)
        } catch {
            return (nil, [:])
        }
    }
}
