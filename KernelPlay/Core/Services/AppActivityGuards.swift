import UIKit

/// Keeps the screen awake while at least one feature needs it (a game session, the Wi-Fi
/// transfer server…). Features hold and release named reasons so one of them finishing does
/// not let the screen dim while another still needs it.
@MainActor
enum IdleTimerGuard {
    private static var reasons: Set<String> = []

    static func hold(_ reason: String) {
        reasons.insert(reason)
        apply()
    }

    static func release(_ reason: String) {
        reasons.remove(reason)
        apply()
    }

    private static func apply() {
        let disabled = !reasons.isEmpty
        if UIApplication.shared.isIdleTimerDisabled != disabled {
            UIApplication.shared.isIdleTimerDisabled = disabled
        }
    }
}

/// Runs a short critical job (flushing saves) with extra time granted by iOS after the app
/// moves to the background, so the job is not frozen halfway through.
@MainActor
enum BackgroundWork {
    static func run(_ name: String, _ work: @escaping @Sendable () async -> Void) {
        let token = Token()
        token.id = UIApplication.shared.beginBackgroundTask(withName: name) {
            token.end()
        }
        Task { @MainActor in
            await work()
            token.end()
        }
    }

    @MainActor
    private final class Token {
        var id: UIBackgroundTaskIdentifier = .invalid

        func end() {
            guard id != .invalid else { return }
            UIApplication.shared.endBackgroundTask(id)
            id = .invalid
        }
    }
}
