import Foundation

/// One reading, or one averaged hour once it's older than a week.
struct HistorySample: Codable, Identifiable, Equatable {
    var t: Date
    var ac: Double?       // AC's own sensor
    var govee: Double?    // linked Govee, if fresh
    var set: Double?      // setpoint (Smart Auto's target when Auto is on)
    var mode: Int?        // ACMode raw value, nil when off
    /// Coldest and warmest room reading inside an averaged hour.
    var lo: Double?
    var hi: Double?
    /// True when the temperatures are Fahrenheit. Missing in readings from before 1.9.0.
    var f: Bool?
    var id: Date { t }

    var room: Double? { govee ?? ac }
    /// What the AC was doing then: "cool", "heat", "other", or nil for off.
    var phase: String? { mode.map { $0 == ACMode.cool.rawValue ? "cool" : $0 == ACMode.heat.rawValue ? "heat" : "other" } }

    func inUnit(fahrenheit: Bool) -> HistorySample {
        guard let f, f != fahrenheit else { return self }
        func c(_ v: Double?) -> Double? { v.map { fahrenheit ? $0 * 9 / 5 + 32 : ($0 - 32) * 5 / 9 } }
        var s = self
        s.ac = c(ac); s.govee = c(govee); s.set = c(set); s.lo = c(lo); s.hi = c(hi); s.f = fahrenheit
        return s
    }
}

/// Everything kept for every AC: each minute for the last week, one averaged reading per hour before that.
/// Nothing is ever deleted. An hourly year is about 1 MB.
struct HistoryData: Codable, Equatable {
    var recent: [String: [HistorySample]] = [:]
    var archive: [String: [HistorySample]] = [:]

    static let keepMinutes: TimeInterval = 7 * 24 * 3600

    private static func hour(_ d: Date) -> Int { Int((d.timeIntervalSinceReferenceDate / 3600).rounded(.down)) }

    /// Turn whole hours older than a week into one reading each. Returns true when the archive changed.
    @discardableResult
    mutating func roll(now: Date = Date()) -> Bool {
        let cutoff = Self.hour(now.addingTimeInterval(-Self.keepMinutes))
        var changed = false
        for (id, list) in recent {
            guard let first = list.first, Self.hour(first.t) < cutoff else { continue }
            let old = list.filter { Self.hour($0.t) < cutoff }
            recent[id] = list.filter { Self.hour($0.t) >= cutoff }
            let hours = Dictionary(grouping: old) { Self.hour($0.t) }.values.map(Self.average)
            archive[id] = Self.union(archive[id] ?? [], hours, key: Self.hour)
            changed = true
        }
        return changed
    }

    static func average(_ samples: [HistorySample]) -> HistorySample {
        let unit = samples.last?.f
        let s = samples.map { u in unit.map { u.inUnit(fahrenheit: $0) } ?? u }.sorted { $0.t < $1.t }
        func mean(_ v: [Double]) -> Double? { v.isEmpty ? nil : ((v.reduce(0, +) / Double(v.count)) * 10).rounded() / 10 }
        let rooms = s.compactMap(\.room)
        // The mode it spent most of the hour in, and the last set temperature in that mode.
        let counts = Dictionary(grouping: s, by: \.mode).mapValues(\.count)
        let mode = counts.max { ($0.value, $0.key ?? -1) < ($1.value, $1.key ?? -1) }?.key ?? nil
        return HistorySample(t: s[s.count / 2].t, ac: mean(s.compactMap(\.ac)), govee: mean(s.compactMap(\.govee)),
                             set: s.last { $0.mode == mode && $0.set != nil }?.set, mode: mode,
                             lo: rooms.min(), hi: rooms.max(), f: unit)
    }

    /// Both lists together, oldest first. Where both have the same slot, `a` wins.
    private static func union(_ a: [HistorySample], _ b: [HistorySample], key: (Date) -> Int) -> [HistorySample] {
        var seen: [Int: HistorySample] = [:]
        for s in b { seen[key(s.t)] = s }
        for s in a { seen[key(s.t)] = s }
        return seen.values.sorted { $0.t < $1.t }
    }

    /// Adds what another copy (the backup, another phone) has. Never removes anything.
    mutating func merge(_ other: HistoryData, now: Date = Date()) {
        for (id, list) in other.archive { archive[id] = Self.union(archive[id] ?? [], list, key: Self.hour) }
        for (id, list) in other.recent {
            recent[id] = Self.union(recent[id] ?? [], list) { Int($0.timeIntervalSinceReferenceDate / 50) }
        }
        roll(now: now)
    }

    func samples(_ id: String, since: Date, fahrenheit: Bool) -> [HistorySample] {
        ((archive[id] ?? []) + (recent[id] ?? [])).filter { $0.t >= since }.map { $0.inUnit(fahrenheit: fahrenheit) }
    }

    func first(_ id: String) -> Date? { archive[id]?.first?.t ?? recent[id]?.first?.t }
    var count: Int { recent.values.map(\.count).reduce(0, +) + archive.values.map(\.count).reduce(0, +) }
}
