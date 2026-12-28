import Virtualization
import Testing
@testable import VzCore

struct MacOS27SDKCompatibilityTests {
    @Test func testGuestProvisioningOptionsCanBeAttachedToMacStartOptions() throws {
#if compiler(>=6.4)
        guard #available(macOS 27.0, *) else {
            Issue.record("the macOS 27 provisioning API requires a macOS 27 host"); return
        }

        let provisioning = VZMacGuestProvisioningOptions()
        provisioning.fullName = "CI User"
        provisioning.username = "ci-user"
        provisioning.password = "temporary"
        provisioning.enablesRemoteLogin = true
        provisioning.logsInAutomatically = false

        #expect(provisioning.fullName == "CI User")
        #expect(provisioning.username == "ci-user")
        #expect(provisioning.enablesRemoteLogin)
        #expect(!provisioning.logsInAutomatically)

        let startOptions = VZMacOSVirtualMachineStartOptions()
        try startOptions.setGuestProvisioning(provisioning)
#else
        Issue.record("the macOS 27 provisioning API requires Swift 6.4 or newer"); return
#endif
    }
}
