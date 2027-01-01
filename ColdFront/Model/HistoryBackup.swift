import Foundation

/// Keeps a copy of the temperature history in a folder the person picks once, normally in iCloud Drive.
/// Apple's own iCloud storage needs an entitlement that sideloading doesn't give, a folder picked in Files doesn't.
/// Backing up first reads what's there and adds to it, so a fresh install restores instead of overwriting.
@MainActor
final class HistoryBackup: ObservableObject {
    static let shared = HistoryBackup()
    nonisolated static let fileName = "Equinox temperature history.json"

    @Published private(set) var busy = false
    @Published private(set) var error: String?
    @Published private(set) var lastDone = UserDefaults.standard.object(forKey: "historyBackup.at") as? Date
    @Published private(set) var folder = UserDefaults.standard.string(forKey: "historyBackup.folder")
    @Published private(set) var inICloud = UserDefaults.standard.bool(forKey: "historyBackup.icloud")
    private var lastTry = Date.distantPast
    private var bookmark: Data? {
        get { UserDefaults.standard.data(forKey: "historyBackup.bookmark") }
        set { UserDefaults.standard.set(newValue, forKey: "historyBackup.bookmark") }
    }
    var isOn: Bool { bookmark != nil }

    enum Problem: LocalizedError {
        case message(String)
        var errorDescription: String? { if case .message(let m) = self { return m }; return nil }
    }

    /// The result of the system folder picker.
    func picked(_ result: Result<URL, Error>) {
        switch result {
        case .failure(let e):
            error = "The folder couldn't be opened: \(e.localizedDescription)"
        case .success(let url):
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                bookmark = try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
                folder = url.lastPathComponent
                inICloud = FileManager.default.isUbiquitousItem(at: url) || url.path.contains("/Mobile Documents/")
                UserDefaults.standard.set(folder, forKey: "historyBackup.folder")
                UserDefaults.standard.set(inICloud, forKey: "historyBackup.icloud")
                Task { await run() }
            } catch {
                self.error = "iOS didn't let Equinox keep access to that folder: \(error.localizedDescription)"
            }
        }
    }

    func turnOff() {
        bookmark = nil
        folder = nil
        error = nil
        lastDone = nil
        for k in ["historyBackup.folder", "historyBackup.icloud", "historyBackup.at"] { UserDefaults.standard.removeObject(forKey: k) }
    }

    /// Every 6 hours, or half an hour after a failed try.
    func runIfDue() {
        guard isOn, !busy, Date().timeIntervalSince(lastDone ?? .distantPast) > 6 * 3600,
              Date().timeIntervalSince(lastTry) > 30 * 60 else { return }
        Task { await run() }
    }

    func run() async {
        guard let bookmark, !busy else { return }
        busy = true
        lastTry = Date()
        defer { busy = false }
        let mine = History.shared.data
        await BackgroundTime.run {
            do {
                let (stored, fresh) = try await Task.detached { try Self.sync(bookmark: bookmark, mine: mine) }.value
                if let fresh { self.bookmark = fresh }
                History.shared.merge(stored)
                self.lastDone = Date()
                UserDefaults.standard.set(self.lastDone, forKey: "historyBackup.at")
                self.error = nil
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    /// Off the main thread: iCloud may have to download the file first. Returns what the file holds now, and a
    /// new bookmark when iOS says the old one is out of date.
    private nonisolated static func sync(bookmark: Data, mine: HistoryData) throws -> (HistoryData, Data?) {
        var stale = false
        guard let dir = try? URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else {
            throw Problem.message("The backup folder is gone or was moved. Choose it again.")
        }
        let scoped = dir.startAccessingSecurityScopedResource()
        defer { if scoped { dir.stopAccessingSecurityScopedResource() } }
        let all = try sync(folder: dir, mine: mine)
        let fresh = stale ? try? dir.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil) : nil
        return (all, fresh)
    }

    nonisolated static func sync(folder dir: URL, mine: HistoryData) throws -> HistoryData {
        let url = dir.appendingPathComponent(fileName)
        var all = mine
        if let data = try read(url, in: dir) {
            guard let old = try? JSONDecoder().decode(HistoryData.self, from: data) else {
                throw Problem.message("The backup file in that folder can't be read, so it was left alone. Move or rename it, then back up again.")
            }
            all.merge(old)
        }
        let out = try JSONEncoder().encode(all)
        var coordination: NSError?
        var failure: Error?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &coordination) { u in
            do { try out.write(to: u, options: .atomic) } catch { failure = error }
        }
        if let e = coordination ?? failure { throw Problem.message("Couldn't write the backup: \(e.localizedDescription)") }
        return all
    }

    /// Nil only when there really is no backup yet. Anything else that goes wrong stops the backup, so an
    /// existing file is never replaced unread.
    private nonisolated static func read(_ url: URL, in dir: URL) throws -> Data? {
        let waiting = dir.appendingPathComponent(".\(fileName).icloud")
        if FileManager.default.fileExists(atPath: waiting.path) {
            try? FileManager.default.startDownloadingUbiquitousItem(at: url)
        } else if !FileManager.default.fileExists(atPath: url.path) {
            // Make sure "not there" isn't "no access".
            guard (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) != nil else {
                throw Problem.message("Equinox can't open the backup folder anymore. Choose it again.")
            }
            return nil
        }
        var coordination: NSError?
        var result: Result<Data, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordination) { u in
            result = Result { try Data(contentsOf: u) }
        }
        if let coordination { throw Problem.message("Couldn't read the existing backup: \(coordination.localizedDescription)") }
        do { return try result?.get() } catch {
            throw Problem.message("Couldn't read the existing backup: \(error.localizedDescription)")
        }
    }
}
