import Foundation
import MercuryKit
import Testing

/// The APNs environment must follow how the build was signed, not Debug vs Release: a Release
/// build installed from Xcode carries `aps-environment = development`, so its token is a sandbox
/// token, and reporting it as production makes APNs reject every push (BadDeviceToken).
@Suite("Push environment")
struct PushEnvironmentTests {
    /// A provisioning profile as Xcode embeds it: a CMS envelope around an XML plist.
    static func profile(entitlements: String) -> Data {
        let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0">
            <dict>
                <key>Name</key><string>iOS Team Provisioning Profile</string>
                <key>Entitlements</key>
                <dict>\(entitlements)</dict>
            </dict>
            </plist>
            """
        return Data([0x30, 0x82, 0x4e, 0x1f, 0x06, 0x09, 0x2a, 0x86, 0x48]) + Data(plist.utf8)
            + Data([0xa0, 0x82, 0x0d, 0x00, 0x31, 0x82])
    }

    @Test func developmentProfileIsSandbox() {
        let data = Self.profile(entitlements: "<key>aps-environment</key><string>development</string>")
        #expect(PushCoordinator.environment(provisioningProfile: data) == .sandbox)
    }

    @Test func macDevelopmentProfileIsSandbox() {
        let data = Self.profile(
            entitlements: "<key>com.apple.developer.aps-environment</key><string>development</string>")
        #expect(PushCoordinator.environment(provisioningProfile: data) == .sandbox)
    }

    @Test func distributionProfileIsProduction() {
        let data = Self.profile(entitlements: "<key>aps-environment</key><string>production</string>")
        #expect(PushCoordinator.environment(provisioningProfile: data) == .production)
    }

    /// App Store and TestFlight installs carry no embedded profile and always use production.
    @Test func noProfileIsProduction() {
        #expect(PushCoordinator.environment(provisioningProfile: nil) == .production)
    }

    @Test func unreadableProfileIsProduction() {
        #expect(PushCoordinator.environment(provisioningProfile: Data([0x30, 0x82, 0x00])) == .production)
    }
}
