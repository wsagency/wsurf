// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import Foundation
import Testing
import WSurfCore

@testable import WSurf

/// Nothing reaches CloudKit unless the feature's own flag, the signed entitlements and the environment all allow it, and the install
/// ID is readable. Tab sharing and vault sync each have a flag and neither enables the other.
@MainActor
struct CloudSyncGateTests {
    /// What is missing from an otherwise complete build.
    enum Gap: CaseIterable {
        case flag
        case containerKey
        case ourContainer
        case cloudKitService
        case pushEnvironment
        case nothing
    }

    /// `tabs` and `vaults` are the two hidden flags; `missing: .flag` clears the one under test.
    private func inputs(
        missing gap: Gap = .nothing, tabs: Bool = true, vaults: Bool = true, tests: Bool = false, staged: Bool = false, owns: Bool = true
    ) -> CloudSyncGate.Inputs {
        var entitlements: [String: Any] = [
            "com.apple.developer.icloud-container-identifiers": [CloudSyncGate.container, "iCloud.example.other"],
            "com.apple.developer.icloud-services": ["CloudKit"],
            "com.apple.developer.aps-environment": "production",
        ]
        switch gap {
        case .containerKey:
            entitlements["com.apple.developer.icloud-container-identifiers"] = nil
        case .ourContainer:
            entitlements["com.apple.developer.icloud-container-identifiers"] = ["iCloud.example.other"]
        case .cloudKitService:
            entitlements["com.apple.developer.icloud-services"] = ["CloudDocuments"]
        case .pushEnvironment:
            entitlements["com.apple.developer.aps-environment"] = nil
        case .flag, .nothing:
            break
        }
        let held = entitlements
        return CloudSyncGate.Inputs(
            tabsFlag: tabs && gap != .flag,
            vaultFlag: vaults && gap != .flag,
            isRunningTests: tests,
            isStaged: staged,
            ownsSession: owns,
            entitlement: { held[$0] }
        )
    }

    @Test(arguments: Gap.allCases)
    func syncNeedsTheFlagAndEveryEntitlement(missing gap: Gap) {
        #expect(CloudSyncGate.allowsTabs(inputs(missing: gap)) == (gap == .nothing))
    }

    @Test(arguments: Gap.allCases)
    func vaultSyncNeedsItsOwnFlagAndEveryEntitlement(missing gap: Gap) {
        #expect(CloudSyncGate.allowsVaults(inputs(missing: gap)) == (gap == .nothing))
    }

    @Test func eachFeatureNeedsItsOwnFlag() {
        #expect(CloudSyncGate.allowsTabs(inputs(vaults: false)) && !CloudSyncGate.allowsVaults(inputs(vaults: false)))
        #expect(CloudSyncGate.allowsVaults(inputs(tabs: false)) && !CloudSyncGate.allowsTabs(inputs(tabs: false)))
        #expect(!CloudSyncGate.allowsTabs(inputs(tabs: false, vaults: false)) && !CloudSyncGate.allowsVaults(inputs(tabs: false, vaults: false)))
    }

    @Test func entitledMacCanOfferSyncBeforeThePersonChoosesACategory() {
        var eligible = inputs(tabs: false, vaults: false)
        eligible.offersMacSync = true
        #expect(CloudSyncGate.canOfferMacSync(eligible))
        #expect(!CloudSyncGate.allowsTabs(eligible) && !CloudSyncGate.allowsVaults(eligible))
        for var excluded in [inputs(missing: .cloudKitService), inputs(staged: true), inputs(tests: true), inputs(owns: false)] {
            excluded.offersMacSync = true
            #expect(!CloudSyncGate.canOfferMacSync(excluded))
        }
    }

    @Test func nothingIsAllowedWithoutAnyEntitlement() {
        let bare = CloudSyncGate.Inputs(
            tabsFlag: true, vaultFlag: true, isRunningTests: false, isStaged: false, ownsSession: true, entitlement: { _ in nil }
        )

        #expect(!CloudSyncGate.allowsTabs(bare) && !CloudSyncGate.allowsVaults(bare))
    }

    @Test func testsStagingAndSecondCopiesNeverSync() {
        for allows in [CloudSyncGate.allowsTabs, CloudSyncGate.allowsVaults] {
            #expect(!allows(inputs(tests: true)))
            #expect(!allows(inputs(staged: true)))
            #expect(!allows(inputs(owns: false)))
            #expect(allows(inputs()))
        }
    }

    private func signedGate(_ environment: String, push: String? = nil) -> CloudSyncGate.Inputs {
        var gate = inputs(tabs: false, vaults: false)
        gate.offersMacSync = true
        let base = gate.entitlement
        gate.entitlement = { name in
            switch name {
            case "com.apple.developer.icloud-container-environment":
                environment
            case "com.apple.developer.aps-environment":
                push ?? environment.lowercased()
            default:
                base(name)
            }
        }
        return gate
    }

    @Test(arguments: ["Development", "Production"])
    func environmentCanOnlyClaimAnEmptySyncDirectory(_ environment: String) throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appending(path: CloudSyncEnvironment.marker)
        let gate = signedGate(environment)
        var inactive = gate
        inactive.ownsSession = false
        #expect(!CloudSyncEnvironment.prepare(inactive, in: root))
        #expect(!CloudSyncEnvironment.prepare(signedGate("Other"), in: root))
        #expect(!CloudSyncEnvironment.prepare(signedGate(environment, push: "mismatch"), in: root))
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        #expect(CloudSyncEnvironment.prepare(gate, in: root))
        try Data([1]).write(to: root.appending(path: "iCloudSync.json"))
        #expect(CloudSyncEnvironment.prepare(gate, in: root))
        let other = signedGate(environment == "Development" ? "Production" : "Development")
        #expect(!CloudSyncEnvironment.prepare(other, in: root))
        #expect(try Data(contentsOf: marker) == Data(environment.utf8))
        try Data().write(to: marker)
        #expect(!CloudSyncEnvironment.prepare(gate, in: root))
        try FileManager.default.removeItem(at: marker)
        #expect(!CloudSyncEnvironment.prepare(gate, in: root))
    }

    @Test(arguments: [
        "iCloudSync.json", "iCloudTabs.json", "iCloudSharedSpaces.json.opt-outs", "iCloudMacSettings.json",
        "Credentials.sync", "Profiles/0E000000-0000-4000-A000-000000000003/Credentials.sync", "profiles.json",
    ])
    func unknownLegacyStateCannotStartInAnotherEnvironment(_ path: String) throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let state = root.appending(path: path)
        try FileManager.default.createDirectory(at: state.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let saved = Data([7, 9])
        try saved.write(to: state)
        #expect(!CloudSyncEnvironment.prepare(signedGate("Production"), in: root))
        #expect(try Data(contentsOf: state) == saved)
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: CloudSyncEnvironment.marker).path))
    }

    @Test func installIDIsCreatedOnceAndReused() throws {
        let storage = MemoryInstallIDStorage()

        let first = try #require(InstallID.resolve(storage))
        let second = InstallID.resolve(storage)

        #expect(UUID(uuidString: first) != nil)
        #expect(second == first)
        #expect(storage.writes == 1)
    }

    @Test func unreadableInstallIDStopsSync() {
        let storage = MemoryInstallIDStorage(value: UUID().uuidString)
        storage.failsReads = true

        #expect(InstallID.resolve(storage) == nil)
        #expect(storage.writes == 0)
    }

    @Test func invalidStoredInstallIDIsReplaced() throws {
        let storage = MemoryInstallIDStorage(value: "not-a-uuid")

        let resolved = try #require(InstallID.resolve(storage))

        #expect(resolved != "not-a-uuid")
        #expect(UUID(uuidString: resolved) != nil)
        #expect(storage.value == resolved)
    }
}
