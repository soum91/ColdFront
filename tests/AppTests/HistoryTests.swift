import XCTest
import SwiftUI
@testable import ColdFront

@MainActor
final class HistoryTests: XCTestCase {
    private let now = Date()

    /// A reading a minute for the last week, hourly before that: `days` of it, alternating modes.
    private func make(days: Double) -> HistoryData {
        var d = HistoryData()
        var t = now.addingTimeInterval(-days * 86400)
        while t < now {
            let h = t.timeIntervalSince(now) / 3600
            let mode: Int? = [2, 1, nil, 2, 0][abs(Int(h / 14)) % 5]
            let daily: Double = 2.5 * sin(h / 9), yearly: Double = 2 * sin(h / 900)
            let room: Double = 21 + daily + yearly
            let set: Double? = mode == nil ? nil : (mode == 1 ? 23 : 19)
            d.recent["ac", default: []].append(HistorySample(t: t, ac: room.rounded(), govee: room,
                                                             set: set, mode: mode, f: false))
            t = t.addingTimeInterval(now.timeIntervalSince(t) > 7.1 * 86400 ? 1800 : 60)
        }
        d.roll(now: now)
        return d
    }

    func testNothingIsDeleted() {
        let d = make(days: 400)
        XCTAssertLessThan(abs(d.first("ac")!.timeIntervalSince(now.addingTimeInterval(-400 * 86400))), 3600)
        XCTAssertGreaterThan(d.archive["ac"]!.count, 9300)
        XCTAssertLessThan(d.archive["ac"]!.count, 9500)
        XCTAssertGreaterThan(d.recent["ac"]!.count, 7 * 1440 - 5)
        var again = d
        XCTAssertFalse(again.roll(now: now))
        XCTAssertEqual(again, d)
    }

    func testAnHourKeepsItsModeAndExtremes() {
        let t = Date(timeIntervalSinceReferenceDate: 3600 * 100)
        var s: [HistorySample] = []
        for i in 0..<60 {
            let cooling = i < 20
            s.append(HistorySample(t: t.addingTimeInterval(Double(i) * 60), ac: 20, govee: i == 5 ? 15 : 20,
                                   set: cooling ? 18 : 24, mode: cooling ? 2 : 1, f: false))
        }
        let a = HistoryData.average(s)
        XCTAssertEqual(a.mode, 1); XCTAssertEqual(a.set, 24); XCTAssertEqual(a.lo, 15); XCTAssertEqual(a.hi, 20)
    }

    /// What 1.8.x saved must still load, with its modes.
    func testOldFileStillLoads() throws {
        let old = #"{"ac":[{"t":789000000,"ac":17,"govee":18.3,"set":23,"mode":1},{"t":789000060,"ac":17}]}"#
        let v = try JSONDecoder().decode([String: [HistorySample]].self, from: Data(old.utf8))
        XCTAssertEqual(v["ac"]?.map(\.phase), ["heat", nil])
    }

    func testFahrenheit() {
        let s = HistorySample(t: now, ac: 20, govee: nil, set: 25, mode: 2, f: false).inUnit(fahrenheit: true)
        XCTAssertEqual(s.ac!, 68, accuracy: 0.01); XCTAssertEqual(s.set!, 77, accuracy: 0.01)
    }

    func testBackupRestoresIntoAFreshInstall() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let mine = make(days: 30)
        XCTAssertEqual(try HistoryBackup.sync(folder: dir, mine: mine), mine)
        var fresh = HistoryData()
        fresh.recent["ac"] = [HistorySample(t: now.addingTimeInterval(120), ac: 20, mode: 2, f: false)]
        let restored = try HistoryBackup.sync(folder: dir, mine: fresh)
        XCTAssertEqual(restored.archive, mine.archive)
        XCTAssertGreaterThan(restored.recent["ac"]!.count, mine.recent["ac"]!.count - 5)
        XCTAssertEqual(restored.recent["ac"]!.last!.t.timeIntervalSince(now), 120, accuracy: 0.01)
    }

    func testAnUnreadableBackupIsLeftAlone() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = dir.appendingPathComponent(HistoryBackup.fileName)
        try Data("not json".utf8).write(to: f)
        XCTAssertThrowsError(try HistoryBackup.sync(folder: dir, mine: make(days: 8)))
        XCTAssertEqual(try String(contentsOf: f, encoding: .utf8), "not json")
    }

    func testAMissingFolderIsAnError() {
        XCTAssertThrowsError(try HistoryBackup.sync(folder: URL(fileURLWithPath: "/nope/\(UUID().uuidString)"), mine: HistoryData()))
    }

    func testColorsFollowTheModeAtTheTime() {
        let start = now.addingTimeInterval(-6000)
        var pts: [PhasePoint] = []
        for i in 0..<100 {
            let phase: String? = i < 50 ? "cool" : i < 80 ? "heat" : nil
            pts.append(PhasePoint(t: start.addingTimeInterval(Double(i) * 60 + 1), phase: phase))
        }
        XCTAssertEqual(PhaseSeries.build(pts, from: start, to: now, step: 300).map(\.phase), ["cool", "heat", nil])
    }

    /// Pictures of the real chart, kept with the build to look at.
    func testRenderCharts() throws {
        let saved = History.shared.data
        defer { History.shared.data = saved }
        let a = Appliance(json: ["deviceId": "ac", "puid": "p", "deviceTypeCode": "006", "deviceFeatureCode": "299",
                                 "statusList": [P.power: "1", P.mode: "1", P.unit: "0", P.target: "23"]])!
        let out = URL(fileURLWithPath: "/tmp/equinox-charts")
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        for (name, days, range) in [("24h", 7.0, 86400.0), ("7d", 7, HistoryChart.week), ("1y-with-9-days", 9, HistoryChart.year),
                                    ("6m", 400, HistoryChart.halfYear), ("all", 400, HistoryChart.all)] {
            History.shared.data = make(days: days)
            let r = ImageRenderer(content: HistoryChart(appliance: a, range: range).padding(18)
                .frame(width: 375).background(Color(white: 0.1)).environment(\.colorScheme, .dark))
            r.scale = 2
            let image = try XCTUnwrap(r.uiImage)
            try image.pngData()?.write(to: out.appendingPathComponent("\(name).png"))
        }
    }
}
