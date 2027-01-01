import UIKit

/// Lets a command finish when the app is closed right after a tap.
@MainActor
enum BackgroundTime {
    static func run(_ work: @MainActor () async -> Void) async {
        var id = UIBackgroundTaskIdentifier.invalid
        id = UIApplication.shared.beginBackgroundTask {
            UIApplication.shared.endBackgroundTask(id)
            id = .invalid
        }
        await work()
        if id != .invalid { UIApplication.shared.endBackgroundTask(id) }
    }
}
