import Foundation

/// Uses the lowest-RTT recent probe to minimize error from asymmetric queueing.
struct ScreenClockEstimate {
    private struct Probe: Sendable {
        let received: Int64
        let roundTrip: Double
        let offset: Double
    }
    private var probes: [Probe] = []

    static func nowUs() -> Int64 { Int64(DispatchTime.now().uptimeNanoseconds / 1000) }

    mutating func observe(sent: Int64, phone: Int64, received: Int64) {
        guard sent > 0, phone >= 0, received >= sent, received - sent <= 1_000_000 else { return }
        let rtt = Double(received - sent)
        probes.append(Probe(received: received, roundTrip: rtt, offset: Double(sent) + rtt / 2 - Double(phone)))
        if probes.count > 8 { probes.removeFirst() }
    }

    func estimate(ptsUs: UInt64, decodedAt: Int64) -> (ageMs: Double, rttMs: Double)? {
        guard let probe = probes.filter({ decodedAt - $0.received <= 20_000_000 }).min(by: { $0.roundTrip < $1.roundTrip }) else { return nil }
        let age = Double(decodedAt) - (Double(ptsUs) + probe.offset)
        // Older senders and some encoders put a relative PTS here. Only show timestamps consistent with capture uptime.
        guard (-probe.roundTrip / 2...5_000_000).contains(age) else { return nil }
        return (max(0, age) / 1000, probe.roundTrip / 1000)
    }
}
