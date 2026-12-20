import Foundation
@testable import KeeForge

/// Stands in for `UIApplication`'s background tasks: records each end and runs a task's expiration handler on demand.
@MainActor
final class RecordingBackgroundTaskSystem {
    private(set) var started: [UInt] = []
    private(set) var ended: [UInt] = []
    private var expirations: [UInt: @MainActor @Sendable () -> Void] = [:]
    var isAvailable = true
    var expiresWhileStarting = false

    var system: AppBackgroundTaskManager.System {
        .init(begin: { [self] _, expire in
            guard isAvailable else { return nil }
            let identifier = UInt(started.count + 1)
            started.append(identifier)
            expirations[identifier] = expire
            if expiresWhileStarting { expire() }
            return identifier
        }, end: { [self] identifier in
            ended.append(identifier)
        })
    }

    func expire(_ identifier: UInt) {
        expirations[identifier]?()
    }
}
