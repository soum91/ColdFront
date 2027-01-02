import Foundation
import Network
import SwiftUI

/// the Keystone Bridge (ESP32) puts devices in Apple Home. Equinox pairs with it on its own token and
/// sends the ConnectLife login and the AC's id. The bridge talks to ConnectLife itself after that and
/// runs Smart Auto, so the AC works from Home and keeps its thermostat behaviour with this phone away.
struct HomeBridgeLink: Codable, Equatable {
    var host = ""
    var port = 8080
    var token = ""
    var lastSent: Date?

    var isSet: Bool { !host.isEmpty && !token.isEmpty }

    static var stored: HomeBridgeLink {
        get {
            guard let d = UserDefaults.standard.data(forKey: "homeBridge"),
                  let v = try? JSONDecoder().decode(HomeBridgeLink.self, from: d) else { return HomeBridgeLink() }
            return v
        }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: "homeBridge") }
    }
}

enum HomeBridgeError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let m) = self { return m }; return nil }
}

enum HomeBridgeAPI {
    static let app = "equinox"

    static func url(_ host: String, _ port: Int, _ path: String) -> URL? { URL(string: "http://\(host):\(port)\(path)") }

    static func info(host: String, port: Int) async throws -> [String: Any] {
        guard let u = url(host, port, "/api/info") else { throw HomeBridgeError.message("Bad address.") }
        var req = URLRequest(url: u)
        req.timeoutInterval = 4
        let (data, _) = try await URLSession.shared.data(for: req)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              obj["app"] as? String == "afterglow-bridge" else { throw HomeBridgeError.message("That isn't a Keystone Bridge.") }
        return obj
    }

    static func claim(host: String, port: Int) async throws -> String {
        guard let u = url(host, port, "/api/dev/claim?app=\(app)") else { throw HomeBridgeError.message("Bad address.") }
        var req = URLRequest(url: u)
        req.httpMethod = "POST"
        req.timeoutInterval = 5
        let (data, resp) = try await URLSession.shared.data(for: req)
        if (resp as? HTTPURLResponse)?.statusCode == 409 {
            throw HomeBridgeError.message("The bridge is already paired with Equinox on another install. In Keystone › Bridge, tap Reset next to Equinox, then pair here again.")
        }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any], let t = obj["token"] as? String else {
            throw HomeBridgeError.message("The bridge didn't hand out a token. Update its firmware from Afterglow.")
        }
        return t
    }

    /// True when the bridge restarts to add the device to Home.
    static func send(_ body: [String: Any], _ link: HomeBridgeLink) async throws -> Bool {
        guard let u = url(link.host, link.port, "/api/dev/config?app=\(app)") else { throw HomeBridgeError.message("Bad address.") }
        var req = URLRequest(url: u)
        req.httpMethod = "POST"
        req.timeoutInterval = 8
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(link.token, forHTTPHeaderField: "X-Device-Token")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 { throw HomeBridgeError.message("The bridge doesn't know this phone anymore. Forget it here and pair again.") }
        guard code == 200, let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw HomeBridgeError.message("Bridge said: \(String(decoding: data, as: UTF8.self))")
        }
        return obj["restart"] as? Bool ?? false
    }
}

/// Finds bridges by Bonjour (_afterglow._tcp).
@MainActor
final class HomeBridgeFinder: ObservableObject {
    struct Found: Hashable { var name: String; var host: String; var port: Int }
    @Published var found: [Found] = []
    @Published var searching = false
    private var browser: NWBrowser?

    func start() {
        stop()
        searching = true
        found = []
        let b = NWBrowser(for: .bonjour(type: "_afterglow._tcp", domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            for r in results {
                guard case .service(let name, _, _, _) = r.endpoint else { continue }
                Task { await self?.resolve(r.endpoint, name: name) }
            }
        }
        b.start(queue: .main)
        browser = b
        Task {
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            searching = false
        }
    }

    func stop() {
        browser?.cancel()
        browser = nil
        searching = false
    }

    private func resolve(_ endpoint: NWEndpoint, name: String) async {
        let params = NWParameters.tcp
        if let ip = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options { ip.version = .v4 }
        let c = NWConnection(to: endpoint, using: params)
        let result: (String, Int)? = await withCheckedContinuation { cont in
            let once = OnceFlag()
            c.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if case .hostPort(let h, let p)? = c.currentPath?.remoteEndpoint, once.fire() {
                        var host = "\(h)"
                        if let pct = host.firstIndex(of: "%") { host = String(host[..<pct]) }
                        cont.resume(returning: (host, Int(p.rawValue)))
                    } else if once.fire() { cont.resume(returning: nil) }
                    c.cancel()
                case .failed, .cancelled:
                    if once.fire() { cont.resume(returning: nil) }
                default: break
                }
            }
            c.start(queue: .global())
            DispatchQueue.global().asyncAfter(deadline: .now() + 4) {
                if once.fire() { cont.resume(returning: nil); c.cancel() }
            }
        }
        guard let r = result, !found.contains(where: { $0.host == r.0 }) else { return }
        found.append(Found(name: name, host: r.0, port: r.1))
    }
}

final class OnceFlag: @unchecked Sendable {
    private var done = false
    private let lock = NSLock()
    func fire() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

// MARK: - What Equinox sends

extension Store {
    /// True once the AC is on the bridge: the bridge then owns Smart Auto, so the app stops deciding itself.
    /// The AC has been sent to the bridge.
    var bridgeHasAC: Bool { HomeBridgeLink.stored.isSet && HomeBridgeLink.stored.lastSent != nil }
    /// Exactly one thermostat at a time. Once the AC is on the bridge, the bridge runs Smart around the clock,
    /// including while this phone is off home Wi-Fi and can't see it. Equinox takes over only when the bridge
    /// itself last said it couldn't reach the AC. (It used to take over whenever it couldn't check, e.g. on 5G
    /// or right after launch away from home, and then fought the bridge, which still had the old setpoint.)
    var bridgeOwnsAuto: Bool {
        guard bridgeHasAC else { return false }
        // The AC visibly wasn't following Smart under the bridge: this phone runs Smart for a while.
        if Date() < HomeBridgeSync.takeoverUntil { return false }
        // Something was just changed on this phone: it sees that through first.
        if Date() < HomeBridgeSync.handsOnUntil { return false }
        // The bridge is there but hasn't taken the last change, so it still runs the old settings.
        if HomeBridgeSync.needsPush, Date().timeIntervalSince(HomeBridgeSync.acOKAt) < 240 { return false }
        if Date().timeIntervalSince(HomeBridgeSync.acOKAt) < 240 {
            // Reached it. Connected isn't enough: it must actually be running Smart
            // (firmware 1.11.25+ reports when it last did).
            if HomeBridgeSync.bridgeIdle { return true }   // Smart or the AC is off there: nothing to run
            if HomeBridgeSync.reportsRan { return Date().timeIntervalSince(HomeBridgeSync.bridgeRanAt) < 240 }
            return true
        }
        return !HomeBridgeSync.bridgeACFailing
    }

    /// Checks the AC against Smart while the bridge is in charge. If the unit sits in the wrong mode
    /// (cooling with the room past the heat threshold, or the other way round) for longer than the bridge
    /// could legitimately take, this phone takes over Smart for 30 minutes. 6 min after a change you made (the
    /// bridge sends it again every 75 s), 25 min otherwise (its 5 min hold plus 10 min between switches), 3 min
    /// when this phone can't see the bridge. At once when Turbo is running with the room already past the point
    /// where Smart would switch to the other mode: a working bridge ends Turbo long before that.
    func bridgeWatchdog() {
        guard bridgeHasAC, bridgeOwnsAuto else { HomeBridgeSync.wrongSince = [:]; return }
        let now = Date()
        for a in appliances where a.isAirConditioner {
            guard let s = smartAuto(a), a.online, a.isOn, let room = roomTemp(a).value else {
                HomeBridgeSync.wrongSince[a.id] = nil; continue
            }
            let set = Double(s.target(for: a)), band = Double(s.band(for: a))
            let wrong = (a.mode == .cool && room <= set - band) || (a.heatSupported && a.mode == .heat && room >= set + band)
            if wrong, a.flag(P.turbo), now.timeIntervalSince(HomeBridgeSync.userChangeAt) > 60 {
                HomeBridgeSync.takeoverUntil = now.addingTimeInterval(30 * 60)
                HomeBridgeSync.kick.insert(a.id)
                HomeBridgeSync.wrongSince[a.id] = nil
                continue
            }
            let unseen = now.timeIntervalSince(HomeBridgeSync.acOKAt) > 10 * 60
            guard wrong else { HomeBridgeSync.wrongSince[a.id] = nil; continue }
            let since = HomeBridgeSync.wrongSince[a.id] ?? now
            HomeBridgeSync.wrongSince[a.id] = since
            let afterChange = now.timeIntervalSince(HomeBridgeSync.userChangeAt) < 15 * 60
            if now.timeIntervalSince(since) >= (unseen ? 3 * 60 : afterChange ? 6 * 60 : 25 * 60) {
                HomeBridgeSync.takeoverUntil = now.addingTimeInterval(30 * 60)
                HomeBridgeSync.kick.insert(a.id)
                HomeBridgeSync.wrongSince[a.id] = nil
            }
        }
    }

    func homeBridgeConfig() -> (body: [String: Any]?, problem: String?) {
        guard let creds = Keychain.load() else { return (nil, "Sign in to ConnectLife first.") }
        guard let a = appliances.first(where: \.isAirConditioner) else { return (nil, "No air conditioner found in your ConnectLife account yet. Pull to refresh on the main screen.") }
        var auto: [String: Any] = ["enabled": false, "setpoint": 21.0, "band": 3.0]
        if let s = smart[a.id] {
            let setC = s.fahrenheit ? (Double(s.setpoint) - 32) * 5 / 9 : Double(s.setpoint)
            let b = Double(s.band ?? SmartAuto.defaultBand(fahrenheit: s.fahrenheit))
            auto = ["enabled": s.enabled, "setpoint": (setC * 2).rounded() / 2, "band": max(0.5, s.fahrenheit ? b * 5 / 9 : b)]
        }
        auto["room"] = Govee.shared.acOnly[a.id] == true ? "ac" : "govee"
        let home = UserDefaults.standard.data(forKey: "geo.home").flatMap {
            try? JSONDecoder().decode(SceneLocation.self, from: $0)
        }
        let scheduledScenes: [[String: Any]] = scenes.compactMap { scene in
            guard let rule = scene.automation, rule.event != .none else { return nil }
            var item = rule.bridgePayload(id: scene.id)
            item["name"] = scene.name
            var action: [String: Any] = ["power": scene.power]
            if let mode = scene.mode { action["mode"] = mode }
            if let temp = scene.temp {
                action["tempC"] = scene.tempFahrenheit ? (Double(temp) - 32) * 5 / 9 : Double(temp)
            }
            if let fan = scene.fan { action["fan"] = fan }
            if let sleep = scene.sleep { action["sleep"] = sleep }
            if let eco = scene.eco { action["eco"] = eco }
            if let dimmer = scene.dimmer { action["dimmer"] = dimmer }
            item["ac"] = action
            return item
        }
        return (["utcOffset": TimeZone.current.secondsFromGMT(),
                 "weather": home.map { ["lat": $0.lat, "lon": $0.lon] } ?? [:],
                 "sceneRules": scheduledScenes,
                 "ac": ["user": creds.user, "pass": creds.pass, "puid": a.puid, "name": a.name,
                        "heat": a.heatSupported, "auto": auto]], nil)
    }

    /// The other way round: Smart Auto changed in Keystone (or on the bridge) shows up here too.
    func syncSmartAutoFromBridge() async {
        let l = HomeBridgeLink.stored
        guard l.isSet, let info = try? await HomeBridgeAPI.info(host: l.host, port: l.port) else { return }
        AppGroup.write(BridgeHostFile(host: l.host, port: l.port), "bridge-host.json")
        if let g = info["govee"] as? [String: Any] {
            // Keep sensor identity even when Keystone has no fresh measurement.
            // Equinox can then forward its own live BLE broadcasts for that
            // specific Govee instead of waiting for a bridge reading.
            if let name = g["name"] as? String {
                Govee.shared.setBridgePinnedSensor(name: name)
            }
            if let p = GoveeFeed.parse(g) {
                Govee.shared.setBridge(name: p.name, tempC: p.t, humidity: p.h, battery: p.b, at: p.at)
                publishWidgetState()
            }
        }
        guard bridgeHasAC, let a = appliances.first(where: \.isAirConditioner),
              let ac = info["ac"] as? [String: Any] else { return }
        if let ago = ((ac["auto"] as? [String: Any])?["ranAgo"] as? NSNumber)?.doubleValue {
            HomeBridgeSync.reportsRan = true
            HomeBridgeSync.bridgeRanAt = Date().addingTimeInterval(-ago)
        }
        HomeBridgeSync.bridgeNote = (ac["auto"] as? [String: Any])?["note"] as? String
        HomeBridgeSync.bridgeIdle = (ac["auto"] as? [String: Any])?["enabled"] as? Bool == false || ac["on"] as? Bool == false
        if ac["ok"] as? Bool == true {
            HomeBridgeSync.acOKAt = Date()
            HomeBridgeSync.bridgeACFailing = false
            HomeBridgeSync.bridgeACError = nil
        } else if ac["ok"] as? Bool == false, let e = ac["error"] as? String, !e.isEmpty {
            HomeBridgeSync.bridgeACError = e
            HomeBridgeSync.bridgeACFailing = true   // the bridge can't reach the AC: Equinox runs Smart itself
        }
        // A change made here that the bridge never received: send it again, and don't read the old one back.
        if HomeBridgeSync.needsPush {
            if Date().timeIntervalSince(HomeBridgeSync.localChangeAt) > 10 { await sendSmartAutoToBridge() }
            return
        }
        // The AC and the bridge both have the change: back to the bridge.
        if Date() < HomeBridgeSync.handsOnUntil, Date().timeIntervalSince(HomeBridgeSync.userChangeAt) > 45,
           let au = ac["auto"] as? [String: Any], let sp = (au["setpoint"] as? NSNumber)?.doubleValue, let s = smart[a.id],
           au["enabled"] as? Bool == s.enabled,
           abs(sp - (s.fahrenheit ? (Double(s.setpoint) - 32) * 5 / 9 : Double(s.setpoint))) < 0.6,
           !a.isOn || !s.enabled || (s.expectMode == nil && s.force != true) {
            HomeBridgeSync.handsOnUntil = .distantPast
        }
        guard bridgeOwnsAuto, Date().timeIntervalSince(HomeBridgeSync.localChangeAt) > 20,
              let au = ac["auto"] as? [String: Any],
              let en = au["enabled"] as? Bool,
              let sp = (au["setpoint"] as? NSNumber)?.doubleValue,
              let band = (au["band"] as? NSNumber)?.doubleValue else { return }
        // Bridge firmware up to 1.11.29 could take Turbo's own 30 to 32 for the set temperature. Correct it there
        // instead of copying it here.
        if en, sp >= 30, let mine = smart[a.id], mine.enabled,
           (mine.fahrenheit ? Double(mine.setpoint - 32) * 5 / 9 : Double(mine.setpoint)) < 30 {
            pushSmartAutoToBridge()
            return
        }
        if let src = au["source"] as? String { Govee.shared.acOnly[a.id] = (src == "ac") }
        var s = smart[a.id] ?? SmartAuto(enabled: false, setpoint: 21, fahrenheit: a.fahrenheit)
        let f = s.fahrenheit
        let spU = f ? Int((sp * 9 / 5 + 32).rounded()) : Int(sp.rounded())
        let bU = max(1, Int((f ? band * 9 / 5 : band).rounded()))
        guard s.enabled != en || s.setpoint != spU || (s.band ?? SmartAuto.defaultBand(fahrenheit: f)) != bU else { return }
        s.enabled = en; s.setpoint = spU; s.band = bU
        HomeBridgeSync.suppressPush = true
        smart[a.id] = s
        HomeBridgeSync.suppressPush = false
    }

    /// Keep the bridge's Smart Auto in step with the app (setpoint, band, on/off). Debounced.
    func pushSmartAutoToBridge() {
        guard bridgeHasAC, !HomeBridgeSync.suppressPush else { return }
        HomeBridgeSync.localChangeAt = Date()
        HomeBridgeSync.needsPush = true
        // When this phone is sending the AC a command itself, give that time to arrive: the bridge then sees it
        // done instead of sending it (and beeping) a second time.
        let wait: Double = Date() < HomeBridgeSync.handsOnUntil ? 6 : 1.5
        HomeBridgeSync.schedule(after: wait) { [weak self] in await self?.sendSmartAutoToBridge() }
    }

    /// Stays due (even across launches) until the bridge has answered, so a change made while it was busy or
    /// this phone was away isn't lost.
    private func sendSmartAutoToBridge() async {
        guard let body = homeBridgeConfig().body else { return }
        let change = HomeBridgeSync.localChangeAt
        do {
            _ = try await HomeBridgeAPI.send(body, HomeBridgeLink.stored)
            HomeBridgeSync.pushError = nil
        } catch {
            if !Task.isCancelled { HomeBridgeSync.pushError = error.localizedDescription }
            return
        }
        if HomeBridgeSync.localChangeAt == change { HomeBridgeSync.needsPush = false }
        HomeBridgeSync.localChangeAt = Date()
    }
}

@MainActor
enum HomeBridgeSync {
    private static var task: Task<Void, Never>?
    static var suppressPush = false
    static var localChangeAt = Date.distantPast
    static var acOKAt = Date.distantPast
    /// Firmware 1.11.25+ reports when Smart last actually ran, and what it decided.
    static var reportsRan = false
    static var bridgeRanAt = Date.distantPast
    static var bridgeNote: String?
    static var bridgeIdle = false
    /// Why the bridge didn't take the last change, and why it can't reach the AC.
    static var pushError: String?
    static var bridgeACError: String?
    /// This phone runs Smart until then, after a change made on it.
    static var handsOnUntil: Date {
        get { UserDefaults.standard.object(forKey: "homeBridge.handsOnUntil") as? Date ?? .distantPast }
        set { UserDefaults.standard.set(newValue, forKey: "homeBridge.handsOnUntil") }
    }
    /// A Smart or scene change the bridge hasn't confirmed receiving. Dropped after 6 hours, so an old change
    /// can't overwrite a newer one made in Apple Home.
    static var needsPush: Bool {
        get {
            guard let at = UserDefaults.standard.object(forKey: "homeBridge.pushDueSince") as? Date else { return false }
            return Date().timeIntervalSince(at) < 6 * 3600
        }
        set { UserDefaults.standard.set(newValue ? Date() : nil, forKey: "homeBridge.pushDueSince") }
    }
    /// Watchdog state: when the AC started looking wrong, the person's last Smart change, and takeover.
    /// Kept across launches, so background checks half an hour apart add up.
    static var wrongSince: [String: Date] {
        get { UserDefaults.standard.dictionary(forKey: "homeBridge.wrongSince") as? [String: Date] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: "homeBridge.wrongSince") }
    }
    static var userChangeAt = Date.distantPast
    static var kick: Set<String> = []   // run Smart now as if the person asked, once
    static var takeoverUntil: Date {
        get { UserDefaults.standard.object(forKey: "homeBridge.takeoverUntil") as? Date ?? .distantPast }
        set { UserDefaults.standard.set(newValue, forKey: "homeBridge.takeoverUntil") }
    }
    /// What the bridge last reported about its own link to the AC. Kept across launches.
    static var bridgeACFailing: Bool {
        get { UserDefaults.standard.bool(forKey: "homeBridge.acFailing") }
        set { UserDefaults.standard.set(newValue, forKey: "homeBridge.acFailing") }
    }
    static func schedule(after seconds: Double, _ work: @escaping @MainActor () async -> Void) {
        task?.cancel()
        task = Task {
            await BackgroundTime.run {
                try? await Task.sleep(for: .seconds(seconds))
                if Task.isCancelled { return }
                await work()
            }
        }
    }
}

// MARK: - Screen

struct HomeBridgeView: View {
    @EnvironmentObject var store: Store
    @StateObject private var finder = HomeBridgeFinder()
    @State private var link = HomeBridgeLink.stored
    @State private var status: String?
    @State private var busy = false
    @State private var manualHost = ""
    @State private var bridgeAC: [String: Any]?

    var body: some View {
        Form {
            Section {
                Text("The Keystone Bridge (ESP32) can put the AC in Apple Home as a proper thermostat tile, and run Smart Auto itself around the clock: it switches between cool and heat around your setpoint using the Govee reading, with this phone off or away. Equinox hands it your ConnectLife login so it can talk to the AC directly.")
                    .font(.footnote)
            }

            if link.isSet {
                Section {
                    LabeledContent("Bridge", value: link.host)
                    if let d = link.lastSent { LabeledContent("Last sent", value: d.formatted(date: .abbreviated, time: .shortened)) }
                    if let a = bridgeAC {
                        LabeledContent("AC on the bridge", value: (a["ok"] as? Bool) == true ? "talking to ConnectLife" : ((a["error"] as? String) ?? "starting…"))
                        if let auto = a["auto"] as? [String: Any], (auto["enabled"] as? Bool) == true {
                            LabeledContent("Smart Auto", value: String(format: "%.1f° ± %.1f°", (auto["setpoint"] as? Double) ?? 0, (auto["band"] as? Double) ?? 0))
                        }
                        if let r = a["room"] as? Double { LabeledContent("Room (bridge)", value: String(format: "%.1f°C", r)) }
                    }
                    Button { Task { await send() } } label: {
                        Label(busy ? "Sending…" : "Send AC to Apple Home", systemImage: "arrow.up.circle")
                    }
                    .disabled(busy)
                    Button("Stop using the bridge", role: .destructive) {
                        link = HomeBridgeLink()
                        HomeBridgeLink.stored = link
                        finder.start()
                    }
                } footer: {
                    Text("While the bridge has the AC, Smart Auto runs there and Equinox just sends it your changes. The first send restarts the bridge (about 20 s) so Home sees the new tile. Remove the Matter copy of the AC from Home if you don't want two tiles.")
                }
            } else {
                Section {
                    if finder.searching { HStack { ProgressView(); Text("Looking for the bridge…") } }
                    ForEach(finder.found, id: \.self) { f in
                        Button { Task { await pair(f.host, f.port) } } label: { LabeledContent(f.name, value: f.host) }
                    }
                    Button("Search again") { finder.start() }
                    HStack {
                        TextField("Or type its IP", text: $manualHost).keyboardType(.decimalPad)
                        Button("Pair") { Task { await pair(manualHost.trimmingCharacters(in: .whitespaces), 8080) } }
                            .disabled(manualHost.isEmpty)
                    }
                } header: {
                    Text("Pair")
                } footer: {
                    Text("Needs bridge firmware 1.5 or newer. Update it from the Keystone app (Bridge › Firmware).")
                }
            }
            if let status { Section { Text(status).font(.footnote) } }
        }
        .navigationTitle("Keystone Bridge")
        .onAppear {
            link = HomeBridgeLink.stored
            if !link.isSet { finder.start() } else { Task { await loadInfo() } }
        }
        .onDisappear { finder.stop() }
    }

    private func loadInfo() async {
        guard let info = try? await HomeBridgeAPI.info(host: link.host, port: link.port) else { return }
        bridgeAC = info["ac"] as? [String: Any]
    }

    private func pair(_ host: String, _ port: Int) async {
        guard !host.isEmpty else { return }
        busy = true
        defer { busy = false }
        do {
            let info = try await HomeBridgeAPI.info(host: host, port: port)
            guard info["ac"] != nil else {
                status = "This bridge's firmware is too old for the AC. Update it from Keystone (Bridge › Firmware), then pair here."
                return
            }
            let token = try await HomeBridgeAPI.claim(host: host, port: port)
            link = HomeBridgeLink(host: host, port: port, token: token)
            HomeBridgeLink.stored = link
            busy = false
            await send()
        } catch {
            status = "Couldn't pair: \(error.localizedDescription)"
        }
    }

    private func send() async {
        let built = store.homeBridgeConfig()
        guard let body = built.body else { status = built.problem; return }
        busy = true
        defer { busy = false }
        do {
            let restart = try await HomeBridgeAPI.send(body, link)
            link.lastSent = .now
            HomeBridgeLink.stored = link
            status = restart ? "Sent. The bridge is restarting to add the AC to Apple Home (about 20 s). It shows up under the bridge; no new pairing needed."
                             : "Sent. The bridge is up to date."
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            await loadInfo()
        } catch {
            status = error.localizedDescription
        }
    }
}
