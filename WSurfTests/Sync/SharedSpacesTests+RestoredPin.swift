// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import Foundation
import Observation
import Testing
import WSurfCore
import WSurfVault

@testable import WSurf

extension SharedSpacesTests {
    @Test func aSyncedLegacyPinAndPinnedFolderUseTheReceivingWindowsSpace() async throws {
        try await VaultManagerFixture.with(vaults: [.unlocked]) { owner, _, vaults in
            try await checkImportedPinPlacement(owner: owner, vaultID: try #require(vaults.first).vaultID)
        }
    }

    private func checkImportedPinPlacement(owner: Profile, vaultID: UUID) async throws {
        let cloud = FakeSyncCloud()
        let studio = Mac(cloud), air = Mac(cloud)
        defer { studio.finish(); air.finish() }
        let catalog = ProfileStore(file: air.dir.appending(path: "profiles.json"))
        let localOwner = try #require(catalog.adopt(id: owner.id, name: owner.name, symbol: owner.symbol, color: owner.color))
        air.browser.vaultProfileCatalog = catalog
        let reference = SpaceVaultReference(profileID: owner.id, vaultID: vaultID)
        let choice = SpaceEditor.Choice(name: "Chosen vault", symbol: "key", vault: reference)
        let selected = try air.store.saveEditorChoice(choice)
        air.browser.adoptSpaces(from: air.store)
        air.browser.switchSpace(to: selected.id)
        let url = try #require(URL(string: "https://legacy-pin.example.test/"))
        let pin = ProfilePin(id: UUID(), orderKey: "A", kind: .tab, url: url.absoluteString, pinnedURL: url, requiresSpacePlacement: true)
        let folder = ProfilePin(id: UUID(), orderKey: "B", kind: .folder, title: "Kept", isPinned: true, requiresSpacePlacement: true)
        let nested = ProfilePin(id: UUID(), parentID: folder.id, orderKey: "A", kind: .tab, url: url.absoluteString, requiresSpacePlacement: true)
        studio.browser.pinStore.publish([pin, folder, nested])
        try #require(air.browser.pinStore.pins.isEmpty)
        _ = try await studio.host.publishProfile(studio.profile)
        try await studio.sync()
        try await air.host.enable(.profiles, for: air.profile)
        try await air.host.joinProfile(try #require(air.host.available(.profiles, for: air.profile).first), in: air.profile)

        for id in [pin.id, nested.id] {
            let tab = try #require(air.browser.page(for: id))
            #expect(try air.browser.pinStore.readForPublication().first { $0.id == id }?.requiresSpacePlacement == true)
            #expect(air.browser.isPinned(.tab(tab.id)) && tab.spaceID == nil)
            #expect(air.browser.unplacedSpaceRows.contains(.tab(tab.id)))
            #expect(air.browser.vaultScope(for: tab) == .selected(owner: localOwner, vaultID: vaultID))
            let opened = air.browser.newTab(activate: false, after: tab)
            #expect(opened.spaceID == air.browser.currentSpaceID)
            #expect(!air.browser.unplacedSpaceRows.contains(.tab(opened.id)))
            #expect(air.browser.vaultScope(for: opened) == .selected(owner: localOwner, vaultID: vaultID))
        }
        let child = try #require(air.browser.page(for: nested.id))
        let page = child.page
        let before = page.credentialGeneration
        air.browser.unpin(try #require(air.browser.folder(id: folder.id)))
        #expect(child.spaceID == nil)
        #expect(page.vaultScope == .unavailable)
        #expect(page.credentialGeneration > before)
    }

    @Test(arguments: [false, true])
    func aSharedSpaceJoinAndRemovalWithdrawAndRestoreVaultAccessInAMicroWindow(checkpointFails: Bool) async throws {
        try await VaultManagerFixture.with(vaults: [.locked]) { owner, _, vaults in
            let cloud = FakeSyncCloud()
            let studio = Mac(cloud), air = Mac(cloud)
            defer { studio.finish(); air.finish() }
            let catalog = ProfileStore(file: air.dir.appending(path: "profiles.json"))
            let localOwner = try #require(catalog.adopt(id: owner.id, name: owner.name, symbol: owner.symbol, color: owner.color))
            let vaultID = try #require(vaults.first).vaultID
            let choice = SpaceEditor.Choice(name: "Chosen vault", symbol: "key", vault: .init(profileID: owner.id, vaultID: vaultID))
            let home = try air.store.saveEditorChoice(choice, editing: #require(air.store.spaces.first))
            air.browser.adoptSpaces(from: air.store)
            air.browser.vaultProfileCatalog = catalog
            let tab = air.browser.addPage("https://micro-vault.example.test/")
            air.browser.unplacedSpaceRows.insert(.tab(tab.id))
            tab.spaceID = nil
            let page = tab.page
            let micro = air.addWindow(kind: .micro)
            micro.adoptSpaces(from: air.store)
            micro.vaultProfileCatalog = catalog
            try #require(micro.adoptTab(tab, from: air.browser))
            try #require(tab.liveView === page)
            #expect(page.vaultScope == .selected(owner: localOwner, vaultID: vaultID))
            let beforeJoin = page.credentialGeneration

            let remote = studio.store.add(name: "Shared")
            try await studio.host.share(remote, in: studio.profile)
            try await studio.sync()
            try await air.host.enable(.spaces, for: air.profile)
            let available = try #require(air.host.availableSpaces(for: air.profile).first)
            let joined: Space
            if checkpointFails {
                let checkpoint = air.dir.appending(path: "shared.json")
                let saved = checkpoint.appendingPathExtension("saved")
                withObservationTracking {
                    _ = air.store.spaces
                } onChange: {
                    // Spaces.json has committed. Block only the subsequent link checkpoint.
                    try? FileManager.default.moveItem(at: checkpoint, to: saved)
                    try? FileManager.default.createDirectory(at: checkpoint, withIntermediateDirectories: false)
                }
                await #expect(throws: SharedCatalogError.storage) { try await air.host.join(available, in: air.profile) }
                try FileManager.default.removeItem(at: checkpoint)
                try FileManager.default.moveItem(at: saved, to: checkpoint)
                joined = try #require(air.store.spaces.first { $0.id != home.id })
            } else {
                joined = try await air.host.join(available, in: air.profile)
            }
            #expect(micro.knownSpaceIDs == [home.id, joined.id])
            #expect(page.vaultScope == .unavailable)
            #expect(page.credentialGeneration > beforeJoin)
            let beforeRemoval = page.credentialGeneration

            if checkpointFails {
                #expect(try await air.host.join(available, in: air.profile).id == joined.id)
            }

            studio.store.remove(remote)
            try await studio.sync()
            try await air.sync()
            #expect(micro.knownSpaceIDs == [home.id])
            #expect(page.vaultScope == .selected(owner: localOwner, vaultID: vaultID))
            #expect(page.credentialGeneration > beforeRemoval)
        }
    }

    @Test(arguments: [false, true])
    func restoringAnOlderWindowSnapshotKeepsTheOriginalSharedFavorite(windowWasClosed: Bool) async throws {
        let cloud = FakeSyncCloud()
        let studio = Mac(cloud), air = Mac(cloud)
        defer { studio.finish(); air.finish() }
        let address = "https://restored-favorite.example.test/"
        let page = studio.browser.addPage(address)
        let local = air.browser.addPage(address)
        try await studio.host.share(try #require(studio.store.spaces.first), in: studio.profile)
        try await studio.sync()
        try await air.host.enable(.spaces, for: air.profile)
        try await air.host.join(try #require(air.host.availableSpaces(for: air.profile).first), in: air.profile)
        let original = try #require(air.browser.tab(id: page.id))
        local.spaceID = nil
        air.browser.unplacedSpaceRows.insert(.tab(local.id))
        air.browser.saveDebounce = .seconds(120)
        air.browser.saveDeadline = .seconds(120)
        air.browser.saveBlocking()
        if windowWasClosed {
            air.browser.markSessionClosed()
            air.browser.closeAllTabs(saving: false)
        }

        studio.browser.addFavorite(page)
        try await studio.sync()
        try await air.sync()
        let pin = try #require(page.pinID)
        try #require(air.browser.pinStore.pins.contains { $0.id == pin && $0.isFavorite })
        air.browser.closeAllTabs(saving: false)

        let restored = BrowserModel(context: air.browser.context, windowID: air.browser.windowID, database: air.browser.database)
        restored.sharesSpaceTabsOverride = false
        defer { restored.closeAllTabs(saving: false) }
        let host = CloudSharedSpaces(
            stateFile: air.dir.appending(path: "shared.json"), profiles: [air.profile], windows: { [weak restored] in [restored].compactMap { $0 } },
            spaces: { _ in air.store }, pins: { _ in restored.pinStore }
        )
        restored.sharedSpacesHost = host
        restored.adoptSpaces(air.store.spaces.map(\.id))
        restored.restoreSession()

        #expect(restored.tabs.filter { $0.urlString == address && $0.isFavorite }.map(\.id) == [original.id])
        #expect(restored.tab(id: original.id)?.pinID == pin)
        let localCopy = try #require(restored.tab(id: local.id))
        #expect(localCopy.pinID == nil && !localCopy.isFavorite && restored.unplacedSpaceRows.contains(.tab(localCopy.id)))
        #expect(restored.tabs.filter { $0.urlString == address }.count == 2)
    }
}
