// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import Foundation
import Testing
import WSurfCore

@testable import WSurf

extension SharedSpacesTests {
    @Test func aSyncedLegacyPinAndPinnedFolderUseTheReceivingWindowsSpace() async throws {
        let cloud = FakeSyncCloud()
        let studio = Mac(cloud), air = Mac(cloud)
        defer { studio.finish(); air.finish() }
        air.browser.adoptSpaces(from: air.store)
        let url = try #require(URL(string: "https://legacy-pin.example.test/"))
        let pin = ProfilePin(id: UUID(), orderKey: "A", kind: .tab, url: url.absoluteString, pinnedURL: url, requiresSpacePlacement: true)
        let folder = ProfilePin(id: UUID(), orderKey: "B", kind: .folder, title: "Kept", isPinned: true, requiresSpacePlacement: true)
        let nested = ProfilePin(id: UUID(), parentID: folder.id, orderKey: "A", kind: .tab, url: url.absoluteString, requiresSpacePlacement: true)
        studio.browser.pinStore.publish([pin, folder, nested])
        air.browser.pinStore.publish([pin, folder, nested])
        let legacyChild = try #require(air.browser.page(for: nested.id))
        #expect(legacyChild.pinnedURL == nil)
        #expect(air.browser.vaultScope(for: legacyChild) == .profile(air.profile))
        _ = try await studio.host.publishProfile(studio.profile)
        try await studio.sync()
        try await air.host.enable(.profiles, for: air.profile)
        try await air.host.joinProfile(try #require(air.host.available(.profiles, for: air.profile).first), in: air.profile)

        for id in [pin.id, nested.id] {
            let tab = try #require(air.browser.page(for: id))
            #expect(air.browser.isPinned(.tab(tab.id)) && tab.spaceID == nil)
            #expect(air.browser.unplacedSpaceRows.contains(.tab(tab.id)))
            #expect(air.browser.vaultScope(for: tab) == .profile(air.profile))
            let opened = air.browser.newTab(activate: false, after: tab)
            #expect(opened.spaceID == air.browser.currentSpaceID)
            #expect(!air.browser.unplacedSpaceRows.contains(.tab(opened.id)))
            #expect(air.browser.vaultScope(for: opened) == .profile(air.profile))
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
