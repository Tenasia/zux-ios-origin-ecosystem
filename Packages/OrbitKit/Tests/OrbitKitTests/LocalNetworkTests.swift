import Network
import Testing
@testable import OrbitKit

struct LocalNetworkTests {
    @Test func policyDeniedMapsFromDNSError() {
        #expect(LocalNetwork.isPolicyDenied(.dns(-65570)))
        #expect(LocalNetwork.isPolicyDenied(.dns(DNSServiceErrorType(LocalNetwork.policyDeniedCode))))
    }

    @Test func otherErrorsAreNotDenial() {
        #expect(!LocalNetwork.isPolicyDenied(.dns(-65537))) // unknown
        #expect(!LocalNetwork.isPolicyDenied(.posix(.ECONNREFUSED)))
        #expect(!LocalNetwork.isPolicyDenied(.posix(.EPERM)))
    }
}
