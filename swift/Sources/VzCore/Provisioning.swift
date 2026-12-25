import Virtualization
import Foundation

/// The account macOS creates in place of Setup Assistant on a guest's first boot.
public struct Provisioning: Decodable, Equatable {
    public let username: String
    public let fullName: String
    public let password: String
    public let autoLogin: Bool

    /// The password travels in a file because argv is visible to every user through `ps`.
    public static func load(from path: String) throws -> Provisioning {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        do { return try JSONDecoder().decode(Provisioning.self, from: data) }
        catch { throw ConfigError.badField("provision file") }
    }
}

/// Start options that provision the guest. The framework validates the account here, before boot.
@available(macOS 27.0, *)
public func provisioningStartOptions(_ p: Provisioning) throws -> VZMacOSVirtualMachineStartOptions {
    let guest = VZMacGuestProvisioningOptions()
    guest.username = p.username
    guest.fullName = p.fullName
    guest.password = p.password
    guest.logsInAutomatically = p.autoLogin
    guest.enablesRemoteLogin = true
    let options = VZMacOSVirtualMachineStartOptions()
    try options.setGuestProvisioning(guest)
    return options
}

/// `check-provision PATH`: the framework's verdict on an account, without a VM, so a bad one
/// is caught before a restore rather than at first boot.
public func runCheckProvision(_ args: [String]) -> Never {
    do {
        guard let path = args.first else { throw ConfigError.badField("check-provision needs a PATH") }
        guard #available(macOS 27.0, *) else {
            throw ConfigError.unsupported("unattended macOS setup requires a macOS 27 or newer host")
        }
        _ = try provisioningStartOptions(Provisioning.load(from: path))
    } catch {
        let f = Wire.errorFields(error)
        Wire.emitError(domain: f.domain, code: f.code, f.message)
        exit(1)
    }
    Wire.emit(["type": "provision_ok"])
    exit(0)
}
