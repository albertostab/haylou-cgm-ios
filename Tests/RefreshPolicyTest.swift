import Foundation
@main struct RefreshPolicyTest {
    static func main() {
        let now = Date(timeIntervalSince1970: 1800000000)
        precondition(RefreshPolicy.bleCheckDue(lastSuccess: now.addingTimeInterval(-60), lastAttempt: now.addingTimeInterval(-20), now: now))
        precondition(!RefreshPolicy.bleCheckDue(lastSuccess: now.addingTimeInterval(-10), lastAttempt: now.addingTimeInterval(-20), now: now))
        precondition(!RefreshPolicy.bleCheckDue(lastSuccess: nil, lastAttempt: now.addingTimeInterval(-5), now: now))
        precondition(RefreshPolicy.findPhoneCheckDue(lastCheck: nil, now: now))
        precondition(!RefreshPolicy.findPhoneCheckDue(lastCheck: now.addingTimeInterval(-4), now: now))
        precondition(RefreshPolicy.findPhoneCheckDue(lastCheck: now.addingTimeInterval(-5), now: now))
        precondition(RefreshPolicy.isSensorStream(uuid: "FFE1", bytes: 180))
        precondition(!RefreshPolicy.isSensorStream(uuid: "FFE1", bytes: 0))
        precondition(!RefreshPolicy.isSensorStream(uuid: "000005FF", bytes: 180))
        var stream = BLEStreamSummary()
        precondition(stream.observe(key: "FFE1", state: 0, now: now) == 1)
        precondition(stream.observe(key: "FFE1", state: 2, now: now) == 1)
        for t in 1...1800 {
            let count = stream.observe(key: "FFE1", state: 2, now: now.addingTimeInterval(Double(t)))
            precondition(count == (t % 60 == 0 ? 60 : nil))
        }
        precondition(stream.observe(key: "other", state: 2, now: now) == 1)
        print("PASS: BLE event checks and failure retry rate limits")
    }
}
