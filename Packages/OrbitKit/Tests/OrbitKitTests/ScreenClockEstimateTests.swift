import Testing
@testable import OrbitKit

struct ScreenClockEstimateTests {
    @Test func mapsCaptureTimeAndRejectsRelativeTimestamps() throws {
        var estimate = ScreenClockEstimate()
        estimate.observe(sent: 1_000_000, phone: 8_002_000, received: 1_004_000)
        estimate.observe(sent: 1_005_000, phone: 8_005_000, received: 1_050_000)
        let result = try #require(estimate.estimate(ptsUs: 8_030_000, decodedAt: 1_055_000))
        #expect(result.ageMs == 25)
        #expect(result.rttMs == 4)
        #expect(estimate.estimate(ptsUs: 0, decodedAt: 1_055_000) == nil)
        #expect(estimate.estimate(ptsUs: 8_030_000, decodedAt: 24_000_000) == nil)
    }
}
