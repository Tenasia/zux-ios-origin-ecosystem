import ServiceManagement
import Testing
@testable import OrbitKit

private final class FakeService: LoginItemService, @unchecked Sendable {
    var status: SMAppService.Status = .notRegistered
    var calls: [String] = []
    func register() throws { calls.append("register"); status = .enabled }
    func unregister() throws { calls.append("unregister"); status = .notRegistered }
}

@MainActor struct LoginItemTests {
    @Test func readsStatusWithoutRegistering() {
        let fake = FakeService()
        let item = LoginItem(service: fake)
        #expect(item.status == .notRegistered)
        #expect(!item.isOn)
        #expect(fake.calls.isEmpty)
    }

    @Test func toggleCallsRegisterThenUnregister() {
        let fake = FakeService()
        let item = LoginItem(service: fake)
        item.setEnabled(true)
        #expect(item.status == .enabled && item.isOn)
        item.setEnabled(true) // already on: no second register
        item.setEnabled(false)
        #expect(fake.calls == ["register", "unregister"])
        #expect(!item.isOn)
    }

    @Test func requiresApprovalCountsAsOn() {
        let fake = FakeService()
        fake.status = .requiresApproval
        let item = LoginItem(service: fake)
        #expect(item.isOn)
        item.setEnabled(false)
        #expect(fake.calls == ["unregister"])
    }

    @Test func realDebugServiceReadsNotRegistered() {
        // Reads the real status only; never calls register().
        #expect(LoginItem().status != .enabled)
    }
}
