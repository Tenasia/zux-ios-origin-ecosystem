import Testing
@testable import OrbitKit

@Test func protocolVersionIsOne() {
    #expect(OrbitKit.protocolVersion == 1)
}
