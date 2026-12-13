import Foundation

/// Selects work that fits an actual execution opportunity; does not create runtime.
enum RefreshPolicy {
    static func findPhoneCheckDue(lastCheck: Date?, now: Date) -> Bool {
        now.timeIntervalSince(lastCheck ?? .distantPast) >= 5
    }
    static func bleCheckDue(lastSuccess: Date?, lastAttempt: Date?, now: Date) -> Bool {
        now.timeIntervalSince(lastSuccess ?? .distantPast) >= 55 &&
        now.timeIntervalSince(lastAttempt ?? .distantPast) >= 15
    }
}
