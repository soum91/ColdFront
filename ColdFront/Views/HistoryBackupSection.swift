import SwiftUI
import UniformTypeIdentifiers

struct HistoryBackupSection: View {
    @ObservedObject private var backup = HistoryBackup.shared
    @ObservedObject private var history = History.shared
    @State private var picking = false

    var body: some View {
        Section {
            LabeledContent("Readings", value: "\(history.data.count)")
                // On one row, not the Section: there it would be attached to every row and open several pickers.
                .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { backup.picked($0) }
            if backup.isOn {
                LabeledContent("Backed up to", value: (backup.inICloud ? "iCloud Drive, " : "") + (backup.folder ?? "folder"))
                LabeledContent("Last backup", value: backup.busy ? "Backing up…"
                               : backup.lastDone?.formatted(date: .abbreviated, time: .shortened) ?? "Not yet")
                if !backup.inICloud {
                    Text("This folder doesn't look like it's in iCloud Drive. If it's on this iPhone, it goes when the iPhone does.")
                        .font(.caption).foregroundStyle(.orange)
                }
                Button("Back up now") { Task { await backup.run() } }.disabled(backup.busy)
                Button("Choose another folder") { picking = true }.disabled(backup.busy)
                Button("Stop backing up", role: .destructive) { backup.turnOff() }.disabled(backup.busy)
            } else {
                Button { picking = true } label: { Label("Back up to iCloud Drive", systemImage: "icloud") }
            }
            if let e = backup.error { Text(e).font(.caption).foregroundStyle(.red) }
        } header: {
            Text("Temperature history")
        } footer: {
            Text("Pick a folder in iCloud Drive once. Equinox then saves a copy there every 6 hours while it's in use. After reinstalling, pick the same folder and the history comes back. Every minute is kept for a week, hourly averages after that, for good.")
        }
    }
}
