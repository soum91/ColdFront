import XCTest
@testable import ColdFront

/// An AC behind ConnectLife. Commands can be ignored, like the real one sometimes does.
actor FakeAC: ACCloud {
    var status: [String: String]
    var commands: [[String: String]] = []
    var ignoreNext = 0

    init(_ status: [String: String]) { self.status = status }
    func ignore(_ n: Int) { ignoreNext = n }
    func become(_ s: [String: String]) { status.merge(s) { $1 } }
    func appliances() async throws -> [Appliance] {
        [Appliance(json: ["deviceId": "ac", "puid": "p", "deviceTypeCode": "006", "deviceFeatureCode": "299",
                          "offlineState": "1", "statusList": status])!]
    }
    func set(puid: String, properties: [String: String]) async throws {
        commands.append(properties)
        if ignoreNext > 0 { ignoreNext -= 1; return }
        status.merge(properties) { $1 }
    }
    func energy(for a: Appliance, stat: String) async throws -> (total: Double?, curve: [String: Double]) { (nil, [:]) }
}

/// The app's own code from the button to the command, with the AC on a Keystone Bridge that never answers.
@MainActor
final class StoreCommandTests: XCTestCase {
    private func make(on: Bool = true, mode: ACMode = .cool, temp: Int = 16, room: Int = 17, set: Int = 16,
                      bridge: Bool = true) async -> (Store, FakeAC) {
        for k in ["smartAuto.v2", "homeBridge", "homeBridge.handsOnUntil", "homeBridge.takeoverUntil",
                  "homeBridge.pushDueSince", "homeBridge.wrongSince", "homeBridge.acFailing", "turboWatch.v2"] { UserDefaults.standard.removeObject(forKey: k) }
        HomeBridgeSync.acOKAt = .distantPast
        TurboGuardStore.watches = [:]
        TurboGuardStore.normal = [:]
        TurboGuardStore.doubtful = [:]
        HomeBridgeSync.userChangeAt = .distantPast
        HomeBridgeSync.kick = []
        if bridge { HomeBridgeLink.stored = HomeBridgeLink(host: "127.0.0.1", port: 9, token: "t", lastSent: .now) }
        let ac = FakeAC([P.power: on ? "1" : "0", P.mode: "\(mode.rawValue)", P.target: "\(temp)", P.indoor: "\(room)",
                         P.unit: "0", P.turbo: "0", P.sleep: "0", P.eco: "0", P.mute: "0", P.fan: "0"])
        let store = Store(cloud: ac)
        store.smart["ac"] = SmartAuto(enabled: true, setpoint: set, fahrenheit: false, lastSwitch: Date())
        await store.refresh()
        // The bridge was fine a moment ago and has everything, so it is in charge.
        HomeBridgeSync.needsPush = false
        HomeBridgeSync.acOKAt = .now
        HomeBridgeSync.reportsRan = false
        HomeBridgeSync.bridgeIdle = false
        XCTAssertEqual(store.bridgeOwnsAuto, bridge)
        return (store, ac)
    }
    private func wait(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }

    /// Jan 1 2027: 16 to 23 with the room at 17, by tapping +.
    func testRaisingSetTempHeats() async {
        let (store, ac) = await make()
        for t in 17...23 { store.setTemp(store.appliances[0], t) }
        await wait(2.5)
        let s = await ac.status, sent = await ac.commands
        XCTAssertEqual(s[P.mode], "1")
        XCTAssertEqual(s[P.target], "23")
        XCTAssertEqual(sent.count, 1, "one command for seven taps: \(sent)")
    }

    /// Then turned off and on from the app: came back in cool.
    func testTurningOnHeats() async {
        let (store, ac) = await make(on: false, set: 23)
        store.setPower(store.appliances[0], true)
        await wait(1.5)
        let first = await ac.commands.first
        XCTAssertEqual(first?[P.power], "1")
        XCTAssertEqual(first?[P.mode], "1")
        XCTAssertEqual(first?[P.target], "23")
    }

    func testIgnoredCommandIsSentAgain() async {
        let (store, ac) = await make()
        await ac.ignore(1)
        store.setTemp(store.appliances[0], 23)
        await wait(16)
        let s = await ac.status
        XCTAssertEqual(s[P.mode], "1")
        XCTAssertEqual(s[P.target], "23")
    }

    func testCoolsWhenSetBelowRoom() async {
        let (store, ac) = await make(mode: .heat, temp: 23, room: 22, set: 23)
        store.setTemp(store.appliances[0], 18)
        await wait(2.5)
        let s = await ac.status
        XCTAssertEqual(s[P.mode], "2")
        XCTAssertEqual(s[P.target], "18")
    }

    /// Jan 1 2027, 22:54: set 20, heating with Turbo, room at 31, phone on 5G, bridge not stopping it.
    func testPhoneStopsRunawayTurbo() async {
        let (store, ac) = await make(mode: .heat, temp: 20, room: 20, set: 20)
        HomeBridgeSync.acOKAt = .distantPast
        XCTAssertTrue(store.bridgeOwnsAuto)
        await ac.become([P.turbo: "1", P.target: "32", P.indoor: "31"])
        await store.refresh()
        await wait(1)
        let s = await ac.status
        XCTAssertEqual(s[P.turbo], "0")
        XCTAssertEqual(s[P.mode], "2")
        XCTAssertEqual(s[P.target], "20")
    }

    /// The same from a background check, with the app closed.
    func testBackgroundCheckStopsRunawayTurbo() async {
        let (store, ac) = await make(mode: .heat, temp: 20, room: 20, set: 20)
        HomeBridgeSync.acOKAt = .distantPast
        await ac.become([P.turbo: "1", P.target: "32", P.indoor: "31"])
        await store.backgroundTick()
        let s = await ac.status
        XCTAssertEqual(s[P.turbo], "0")
        XCTAssertEqual(s[P.mode], "2")
    }

    /// Turbo on its way to the set temperature is left alone.
    func testWorkingTurboIsLeftAlone() async {
        let (store, ac) = await make(mode: .heat, temp: 20, room: 17, set: 20)
        await ac.become([P.turbo: "1", P.target: "32"])
        await store.refresh()
        await wait(1)
        let sent = await ac.commands
        XCTAssertEqual(sent.count, 0, "\(sent)")
    }

    func testWithoutBridge() async {
        let (store, ac) = await make(bridge: false)
        store.setTemp(store.appliances[0], 23)
        await wait(2.5)
        let s = await ac.status
        XCTAssertEqual(s[P.mode], "1")
    }

    func testWidgetButtons() async throws {
        let (store, ac) = await make(on: false, set: 23)
        let on = store.smartCommand(store.appliances[0], turningOn: true)
        try await store.commit("ac", on)
        let s = await ac.status
        XCTAssertEqual(s[P.power], "1")
        XCTAssertEqual(s[P.mode], "1")
    }
}
