import ActivityKit
import Foundation
import UIKit

final class LiveSession {
    private typealias Session = Activity<BridgeActivityAttributes>
    private var current: Session? {
        Session.activities.first { $0.activityState == .active || $0.activityState == .stale }
    }

    var running: Bool { current != nil }

    func start(log: (String) -> Void) {
        guard UIApplication.shared.applicationState == .active, !running else { return }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            log("Live Activity disabilitata nelle impostazioni iOS")
            return
        }
        do {
            let state = BridgeActivityAttributes.ContentState(requestedAt: nil)
            _ = try Session.request(attributes: BridgeActivityAttributes(startedAt: Date()),
                                    content: ActivityContent(state: state, staleDate: nil), pushType: nil)
            log("Live Activity RT2 avviata dopo inizializzazione Bluetooth")
        } catch {
            log("Live Activity non avviata, codice \((error as NSError).code)")
        }
    }

    func sent(at date: Date, reading: Date) {
        guard let activity = current else { return }
        let state = BridgeActivityAttributes.ContentState(requestedAt: date)
        Task {
            await activity.update(ActivityContent(state: state, staleDate: reading.addingTimeInterval(720)))
        }
    }

    func stop() {
        for activity in Session.activities {
            Task { await activity.end(nil, dismissalPolicy: .immediate) }
        }
    }
}
