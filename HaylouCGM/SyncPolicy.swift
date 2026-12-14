import Foundation
enum SyncPolicy {
    static func retryDelay(_ attempt: Int) -> Double {
        min(300, 2 * pow(2, Double(min(max(0, attempt), 8))))
    }
    static func shouldSend(timestamp: Int64, previous: Int64, now: Date) -> Bool {
        let age = now.timeIntervalSince1970 - Double(timestamp) / 1000
        return timestamp > previous && age >= -120 && age <= 720
    }
}

struct WeatherDelivery {
    private(set) var pending: Int64?
    private var retried = false
    private var sent: Date?

    mutating func requested(_ timestamp: Int64, at now: Date) {
        retried = pending == timestamp
        pending = timestamp
        sent = now
    }

    mutating func response() { pending = nil }

    func retryDue(_ timestamp: Int64, at now: Date) -> Bool {
        guard pending == timestamp, !retried, let sent else { return false }
        let age = now.timeIntervalSince1970 - Double(timestamp) / 1000
        return now.timeIntervalSince(sent) >= 15 && (-120...720).contains(age)
    }
}
