import Foundation

/// Selects work that fits an actual execution opportunity; does not create runtime.
enum RefreshPolicy {
    // Limit the opaque fast path to the observed 180-byte FFE1 stream.
    static func isSensorStream(uuid: String, bytes: Int) -> Bool {
        uuid == "FFE1" && bytes == 180
    }

    static func findPhoneCheckDue(lastCheck: Date?, now: Date) -> Bool {
        now.timeIntervalSince(lastCheck ?? .distantPast) >= 5
    }
    static func bleCheckDue(lastSuccess: Date?, lastAttempt: Date?, now: Date) -> Bool {
        now.timeIntervalSince(lastSuccess ?? .distantPast) >= 55 &&
        now.timeIntervalSince(lastAttempt ?? .distantPast) >= 15
    }
}

/// Keep the first sample, state transitions and one summary per minute per characteristic.
struct BLEStreamSummary {
    private var streams: [String: (time: Date, state: Int, pending: Int)] = [:]

    mutating func observe(key: String, state: Int, now: Date) -> Int? {
        let previous = streams[key]
        let count = (previous?.pending ?? 0) + 1
        if let old = previous, old.state == state, (0..<60).contains(now.timeIntervalSince(old.time)) {
            streams[key] = (old.time, state, count)
            return nil
        }
        streams[key] = (now, state, 0)
        return count
    }
}
