import Foundation
import Testing

/// Issue #100: Apple rejects an upload whose app code uses a required-reason
/// API without declaring it in the app's own PrivacyInfo.xcprivacy. The app's
/// only such use is UserDefaults for its own settings (saved servers, last
/// server, the allowed-plaintext list) — reason CA92.1, data read and written
/// only by this app (its app group holds shared files, not defaults). MercuryKit ships its own manifest
/// for its systemUptime use, so that is deliberately not declared here.
@Suite("Privacy manifest")
struct PrivacyManifestTests {
    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    private static func manifest() throws -> [String: Any] {
        let url = repoRoot.appending(path: "Mercury/PrivacyInfo.xcprivacy")
        let data = try Data(contentsOf: url)
        let object = try PropertyListSerialization.propertyList(from: data, format: nil)
        return try #require(object as? [String: Any])
    }

    private static func declaredReasons() throws -> [String: [String]] {
        let accessed = try #require(manifest()["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
        var declarations: [String: [String]] = [:]
        for (index, entry) in accessed.enumerated() {
            let category = try #require(
                entry["NSPrivacyAccessedAPIType"] as? String,
                "Missing or invalid NSPrivacyAccessedAPIType at index \(index)")
            try #require(!category.isEmpty, "Empty category at index \(index)")
            try #require(declarations[category] == nil, "Duplicate category \(category)")
            declarations[category] = try #require(
                entry["NSPrivacyAccessedAPITypeReasons"] as? [String],
                "Missing or invalid NSPrivacyAccessedAPITypeReasons for \(category)")
        }
        return declarations
    }

    @Test func declaresUserDefaultsForThisAppOnly() throws {
        #expect(try Self.declaredReasons() == ["NSPrivacyAccessedAPICategoryUserDefaults": ["CA92.1"]])
    }

    @Test func declaresNoTrackingAndOnlyThePushTokenAsCollectedData() throws {
        // Matches PRIVACY.md: the only data leaving for a developer-run service
        // is the optional Mercury Push device token, used to deliver notifications.
        let manifest = try Self.manifest()
        #expect(manifest["NSPrivacyTracking"] as? Bool == false)
        #expect((manifest["NSPrivacyTrackingDomains"] as? [String])?.isEmpty == true)
        let collected = try #require(manifest["NSPrivacyCollectedDataTypes"] as? [[String: Any]])
        #expect(collected.count == 1)
        let entry = try #require(collected.first)
        #expect(entry["NSPrivacyCollectedDataType"] as? String == "NSPrivacyCollectedDataTypeDeviceID")
        #expect(entry["NSPrivacyCollectedDataTypeLinked"] as? Bool == false)
        #expect(entry["NSPrivacyCollectedDataTypeTracking"] as? Bool == false)
        #expect(entry["NSPrivacyCollectedDataTypePurposes"] as? [String]
            == ["NSPrivacyCollectedDataTypePurposeAppFunctionality"])
    }

    /// Substring smoke check only. The built app's resource is verified separately.
    @Test func scannedAPISymbolsHaveDeclaredCategories() throws {
        let categories: [String: [String]] = [
            "NSPrivacyAccessedAPICategoryUserDefaults": ["UserDefaults", "@AppStorage"],
            "NSPrivacyAccessedAPICategorySystemBootTime": ["systemUptime", "mach_absolute_time"],
            "NSPrivacyAccessedAPICategoryFileTimestamp": [
                "creationDate", "modificationDate", "contentModificationDate",
                "attributesOfItem", "getattrlist", "fstat(", "lstat(",
            ],
            "NSPrivacyAccessedAPICategoryDiskSpace": [
                "volumeAvailableCapacity", "volumeTotalCapacity", "systemFreeSize", "statfs",
            ],
            "NSPrivacyAccessedAPICategoryActiveKeyboards": ["activeInputModes"],
        ]
        // ChatCore links statically into the app, so its code counts too.
        let roots = ["Mercury", "Shared", "MercuryWidgets", "MercuryShare", "Packages/MercuryCore/Sources"]
        let sources = try roots.flatMap { root in
            let paths = try FileManager.default
                .subpathsOfDirectory(atPath: Self.repoRoot.appending(path: root).path)
                .filter { $0.hasSuffix(".swift") }
            try #require(!paths.isEmpty, "No Swift sources under \(root)")
            return paths.map { "\(root)/\($0)" }
        }
        var used: Set<String> = []
        for path in sources {
            let text = try String(contentsOf: Self.repoRoot.appending(path: path), encoding: .utf8)
            let code = text.split(separator: "\n")
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                .joined(separator: "\n")
            for (category, symbols) in categories where symbols.contains(where: code.contains) {
                used.insert(category)
            }
        }
        let undeclared = used.subtracting(try Self.declaredReasons().keys)
        #expect(undeclared.isEmpty, "undeclared: \(undeclared)")
    }
}
