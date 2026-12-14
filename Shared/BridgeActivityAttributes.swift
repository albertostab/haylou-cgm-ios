import ActivityKit
import Foundation

// No glucose values, identifiers or credentials on the Lock Screen.
struct BridgeActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        let requestedAt: Date?
    }
    let startedAt: Date
}
