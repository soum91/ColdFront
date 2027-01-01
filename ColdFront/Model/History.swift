import Foundation

/// Temperature log, one sample per minute per AC, recorded whenever Equinox polls (foreground every 20 s, plus
/// iOS background refreshes). ConnectLife keeps no temperature history, so anything from while the app wasn't
/// running simply isn't there. Kept for good: see HistoryData.
@MainActor
final class History: ObservableObject {
    static let shared = History()

    @Published var data = HistoryData()
    var log: [String: [HistorySample]] { data.recent }
    private var lastSave = Date.distantPast
    private var lastShared = Date.distantPast
    private var archiveDirty = false

    private func file(_ name: String) -> URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(name)
    }

    init() {
        data.recent = read("history.json")
        data.archive = read("history-archive.json")
        archiveDirty = data.roll()
    }

    /// A file that exists but can't be read is set aside, so the next save can't overwrite it.
    private func read(_ name: String) -> [String: [HistorySample]] {
        let url = file(name)
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        if let d = try? Data(contentsOf: url), let v = try? JSONDecoder().decode([String: [HistorySample]].self, from: d) { return v }
        try? FileManager.default.moveItem(at: url, to: file("unreadable-\(Int(Date().timeIntervalSince1970))-\(name)"))
        return [:]
    }

    func record(_ store: Store) {
        let now = Date()
        for a in store.appliances where a.isAirConditioner {
            if let last = data.recent[a.id]?.last, now.timeIntervalSince(last.t) < 55 { continue }
            let g = Govee.shared.reading(for: a.id).flatMap { r -> Double? in
                guard r.isFresh else { return nil }
                return a.fahrenheit ? r.tempC * 9 / 5 + 32 : r.tempC
            }
            let setpoint: Double? = {
                guard a.isOn else { return nil }
                if let s = store.smartAuto(a) { return Double(s.target(for: a)) }
                return a.mode.allowsTemperature ? store.normalTarget(a).map(Double.init) : nil
            }()
            data.recent[a.id, default: []].append(HistorySample(t: now, ac: a.indoorTemp.map(Double.init), govee: g, set: setpoint,
                               mode: a.isOn ? a.mode.rawValue : nil, f: a.fahrenheit))
        }
        if data.roll(now: now) { archiveDirty = true }
        if now.timeIntervalSince(lastSave) > 300 { save() }
        if now.timeIntervalSince(lastShared) > 240 { publishShared() }
        HistoryBackup.shared.runIfDue()
    }

    /// Last 12 h per AC, bucketed small, for the widgets' graph (they can't read the app's own files).
    func publishShared() {
        lastShared = Date()
        let end = Date(), start = end.addingTimeInterval(-12 * 3600)
        var out: [String: ACHistoryWire] = [:]
        for (id, list) in log {
            let recent = list.filter { $0.t >= start }
            let room = recent.compactMap { s in (s.govee ?? s.ac).map { TempPoint(t: s.t, v: $0) } }
            var set: [TempPoint] = []
            var last: Double?
            for s in recent {
                guard let v = s.set, v != last else { continue }
                set.append(TempPoint(t: s.t, v: v)); last = v
            }
            out[id] = ACHistoryWire(room: TempSeries.bucket(room, from: start, to: end, step: 15 * 60), set: set,
                                    phases: PhaseSeries.build(recent.map { PhasePoint(t: $0.t, phase: $0.phase) }, from: start, to: end, step: 5 * 60))
        }
        AppGroup.write(out, ACHistoryWire.file)
    }

    func save() {
        lastSave = Date()
        write(data.recent, "history.json")
        if archiveDirty, write(data.archive, "history-archive.json") { archiveDirty = false }
    }

    @discardableResult
    private func write(_ v: [String: [HistorySample]], _ name: String) -> Bool {
        guard let d = try? JSONEncoder().encode(v) else { return false }
        return (try? d.write(to: file(name), options: .atomic)) != nil
    }

    /// Bring in a backup.
    func merge(_ other: HistoryData) {
        data.merge(other)
        archiveDirty = true
        save()
    }

    func samples(_ a: Appliance, since: Date) -> [HistorySample] {
        data.samples(a.id, since: since, fahrenheit: a.fahrenheit)
    }
}
