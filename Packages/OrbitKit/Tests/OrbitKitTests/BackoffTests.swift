import Testing
@testable import OrbitKit

struct BackoffTests {
    @Test func sequenceWithoutJitterAndCap() {
        var b = Backoff()
        // random 0.5 is the middle of the jitter range: exactly the base step
        let delays = (0..<9).map { _ in b.next(random: 0.5) }
        #expect(delays == [1, 2, 4, 8, 16, 30, 30, 30, 30])
    }

    @Test func jitterStaysWithinBoundsAndCap() {
        for _ in 0..<500 {
            var b = Backoff()
            for base in Backoff.steps + [30, 30] {
                let d = b.next()
                #expect(d >= base * 0.8 - 1e-9 && d <= min(30, base * 1.2) + 1e-9)
            }
        }
        var b = Backoff()
        #expect(b.next(random: 0) == 0.8)
        for _ in 0..<5 { _ = b.next(random: 1) }
        #expect(b.next(random: 1) == 30)
    }

    @Test func resetsOnlyAfterEnoughOnlineTime() {
        var b = Backoff()
        for _ in 0..<4 { _ = b.next(random: 0.5) }
        #expect(b.next(afterOnline: 29, random: 0.5) == 16) // short stay: keeps growing
        #expect(b.next(afterOnline: 30, random: 0.5) == 1)  // 30 s online: starts over
        b.reset()
        #expect(b.attempt == 0)
    }
}
