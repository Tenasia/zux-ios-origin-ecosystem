import Network

public enum LocalNetwork {
    /// `kDNSServiceErr_PolicyDenied`: what Bonjour browse/advertise reports when Local Network access is denied.
    public static let policyDeniedCode: Int32 = -65570

    public static func isPolicyDenied(_ error: NWError) -> Bool {
        if case .dns(let code) = error { return code == policyDeniedCode }
        return false
    }
}
