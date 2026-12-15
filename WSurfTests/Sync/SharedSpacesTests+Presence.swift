// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import Foundation
import Testing
import WSurfCore

@testable import WSurf

extension SharedSpacesTests {
    private func connect(_ mac: Mac, clock: TestClock = TestClock()) -> SyncRouter {
        let id = UUID().uuidString
        let presence = SharedTabPresence(host: mac.host, clock: clock) { id }
        mac.host.presence = presence
        presence.attach(mac.engine)
        let router = SyncRouter(state: .init(), persist: { _ in }, tabs: nil, vaults: nil, additional: [mac.host.catalog, presence])
        mac.engine.delegate = router
        return router
    }

    @Test func loadedSharedTabReportsItsMacWithoutPublishingLocalPages() async throws {
        let cloud = FakeSyncCloud(now: Date.init)
        let studio = Mac(cloud, name: "Studio")
        let router = connect(studio)
        defer { studio.finish(); withExtendedLifetime(router) {} }
        let first = studio.browser.addPage("https://example.test/same")
        _ = studio.browser.addPage(first.urlString)
        first.discardDeferredSession()
        _ = first.page
        try await studio.sync()
        #expect(cloud.recordCount == 0)
        try await studio.host.share(try #require(studio.store.spaces.first), in: studio.profile)
        try await studio.sync()
        let records = try #require(cloud.records(in: "shared-tab-presence"))
        #expect(records.count == 1)
        let record = try #require(records.first)
        let payload = String(decoding: record.payload, as: UTF8.self)
        #expect(payload.contains("Studio"))
        #expect(!payload.contains("example.test"))
        let before = cloud.writeCount
        try await studio.sync()
        #expect(cloud.writeCount == before)
        cloud.bump(record.id) // Refresh the server tag while a wake or unload is queued.
        first.unloadUntilShown()
        try await studio.sync()
        let updated = try #require(cloud.record(record.id))
        let snapshot = try JSONDecoder().decode(SharedTabPresence.Snapshot.self, from: updated.payload)
        #expect(snapshot.loaded.isEmpty && snapshot.name == nil)
        #expect(cloud.writeCount == before + 1)
    }

    @Test func badgesFollowTheExactRowAndNeverWakeTheReceivingMac() async throws {
        let cloud = FakeSyncCloud(now: Date.init)
        let studio = Mac(cloud, name: "Studio")
        let air = Mac(cloud, name: "Air")
        let routers = [connect(studio), connect(air)]
        defer { studio.finish(); air.finish(); withExtendedLifetime(routers) {} }
        let url = "https://example.test/twins"
        let first = studio.browser.addPage(url)
        let second = studio.browser.addPage(url)
        let local = air.browser.addPage(url)
        let pin = studio.browser.pinned("https://example.test/pin")
        let localOnly = studio.browser.addPage("https://example.test/local")
        localOnly.staysInItsWindow = true
        for tab in [first, pin, localOnly] {
            tab.discardDeferredSession()
            _ = tab.page
        }
        try await studio.host.share(try #require(studio.store.spaces.first), in: studio.profile)
        try await studio.sync()
        try await air.engine.fetchNow() // Already advanced the cursor before joining.
        try await air.host.enable(.spaces, for: air.profile)
        try await air.host.join(try #require(air.host.availableSpaces(for: air.profile).first), in: air.profile)
        try await air.sync()
        let copy = try #require(air.browser.tab(id: first.id))
        let other = try #require(air.browser.tab(id: second.id))
        let favorite = try #require(air.browser.page(for: pin.pinID))
        #expect(copy.loadedOnOtherMacs == ["Studio"])
        #expect(favorite.loadedOnOtherMacs == ["Studio"])
        #expect(other.loadedOnOtherMacs.isEmpty && local.loadedOnOtherMacs.isEmpty)
        #expect(copy.isDeferred && !copy.isMaterialised && !favorite.isMaterialised)
        #expect(air.browser.tab(id: localOnly.id) == nil)
        #expect(first.loadedOnOtherMacs.isEmpty)
        copy.discardDeferredSession()
        _ = copy.page
        #expect(copy.loadedOnOtherMacs.isEmpty)
        try await air.sync()
        first.unloadUntilShown()
        try await studio.sync()
        #expect(first.loadedOnOtherMacs == ["Air"])
        #expect(!first.isMaterialised && first.isDeferred)
        copy.unloadUntilShown()
        try await air.sync()
        try await studio.sync()
        #expect(copy.loadedOnOtherMacs.isEmpty && first.loadedOnOtherMacs.isEmpty)
        studio.host.presence?.setTerminating(true)
        try await studio.engine.sendNow()
        try await air.engine.fetchNow()
        #expect(favorite.loadedOnOtherMacs.isEmpty)
        studio.host.presence?.setTerminating(false)
        try await studio.sync()
        try await air.sync()
        #expect(favorite.loadedOnOtherMacs == ["Studio"])
        air.host.pause(.pins, for: air.profile)
        #expect(favorite.loadedOnOtherMacs.isEmpty)
    }

    @Test func staleOrUnverifiedReportsDoNotLeaveALoadedBadge() async throws {
        let start = Date()
        let cloud = FakeSyncCloud(now: { start })
        let studio = Mac(cloud, name: "Studio", sharesSpaceTabs: true)
        let air = Mac(cloud, name: "Air", sharesSpaceTabs: true)
        let clock = TestClock()
        let routers = [connect(studio), connect(air, clock: clock)]
        defer { studio.finish(); air.finish(); withExtendedLifetime(routers) {} }
        let secondWindow = studio.addWindow()
        let tab = studio.browser.addPage("https://example.test/window")
        studio.browser.scheduleSave()
        let second = try #require(secondWindow.page(at: tab.urlString))
        second.discardDeferredSession()
        _ = second.page
        try await studio.host.share(try #require(studio.store.spaces.first), in: studio.profile)
        try await studio.sync()
        try await air.host.enable(.spaces, for: air.profile)
        try await air.host.join(try #require(air.host.availableSpaces(for: air.profile).first), in: air.profile)
        try await air.sync()
        let copy = try #require(air.browser.page(at: tab.urlString))
        #expect(copy.loadedOnOtherMacs == ["Studio"])
        #expect(tab.loadedOnOtherMacs.isEmpty && !tab.isMaterialised)
        air.host.presence?.now = { start.addingTimeInterval(SharedTabPresence.lifetime + 1) }
        air.host.presence?.update()
        #expect(copy.loadedOnOtherMacs.isEmpty)
        air.host.presence?.now = { start }
        await air.host.presence?.refresh(force: true)
        #expect(copy.loadedOnOtherMacs == ["Studio"])
        air.host.permitsSharing = { _ in false }
        air.host.presence?.update()
        #expect(copy.loadedOnOtherMacs.isEmpty)
        air.host.permitsSharing = nil
        await air.host.presence?.refresh(force: true)
        #expect(copy.loadedOnOtherMacs == ["Studio"])
        air.engine.available = false
        await air.host.presence?.refresh(force: true)
        #expect(copy.loadedOnOtherMacs.isEmpty)
        air.engine.available = true
        try #require(await waitUntil { clock.pendingCount == 1 })
        clock.advance(by: .seconds(120))
        #expect(await waitUntil { copy.loadedOnOtherMacs == ["Studio"] })
        let record = try #require(cloud.records(in: SharedTabPresence.zone)?.first)
        cloud.switchUser("different")
        await air.engine.simulateAccount(.switchAccounts(user: cloud.user))
        await studio.engine.simulateAccount(.switchAccounts(user: cloud.user))
        #expect(copy.loadedOnOtherMacs.isEmpty)
        #expect(studio.host.presence?.record(for: record.id) == nil)
        #expect(cloud.recordCount == 0)
    }

    @Test func theMacNameFieldAndSharedTabLabelUseTheSameDefaults() {
        let restore = PerfProbe.snapshotDefaults([DeviceInfo.localNameKey])
        defer { restore() }
        DeviceInfo.setLocalName("  Studio West  ")
        #expect(StageMode.defaults.string(forKey: DeviceInfo.localNameKey) == "Studio West")
        #expect(DeviceInfo.computerName == "Studio West")
        #expect(DeviceInfo.tabLabel == "Studio West")
        DeviceInfo.setLocalName("")
        #expect(DeviceInfo.localName() == nil)
        #expect(DeviceInfo.computerName == DeviceInfo.systemName)
    }

    @Test func macNamesAreLocalAndAnEmptyOverrideRestoresTheSystemDefault() throws {
        let name = AppDatabase.defaultsSuite(UUID().uuidString)
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        DeviceInfo.setLocalName("  Studio\n  West ", in: defaults)
        #expect(DeviceInfo.localName(in: defaults) == "Studio West")
        DeviceInfo.setLocalName(String(repeating: "x", count: 100), in: defaults)
        #expect(DeviceInfo.localName(in: defaults)?.count == 64)
        DeviceInfo.setLocalName("   ", in: defaults)
        #expect(DeviceInfo.localName(in: defaults) == nil)
    }
}
