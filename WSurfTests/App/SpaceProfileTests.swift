// SPDX-FileCopyrightText: 2026 Kavoye
// SPDX-License-Identifier: Apache-2.0 AND BUSL-1.1
// Modified for WSurf by wsagency in 2026; based on Linen by Kavoye.
// Linen portions: Apache-2.0; WSurf modifications: BUSL-1.1. See NOTICE.

import AppKit
import Foundation
import os
import Testing
import WebKit
import WSurfCore
import WSurfVault

@testable import WSurf

/// Spaces with their own sign-ins: a separate space is a new profile, and choosing a space of another profile is
/// the profile switch WSurf already does. Deleting a space never deletes a profile.
@MainActor
@Suite(.serialized, .boundedWebViews)
struct SpaceProfileTests {
    @MainActor
    private final class Fixture {
        let app = BrowserApplication()
        let file = FileManager.default.temporaryDirectory.appending(path: "space-profiles-\(UUID())").appending(path: "profiles.json")
        let suite = AppDatabase.defaultsSuite("SpaceProfileTests-\(UUID().uuidString)")
        let catalog: ProfileStore
        let work: Profile
        let coordinator: AppCoordinator
        private let savedNotices: UserDefaults

        init() {
            savedNotices = SpaceSwitchNotice.defaults
            catalog = ProfileStore(file: file)
            work = catalog.add(name: "Work", symbol: "briefcase", color: .blue)
            let selection = ProfileStore.selection(profile: .original(), catalog: catalog)
            coordinator = AppCoordinator(browser: BrowserModel(context: .shared(for: .original()), windowID: UUID()), profiles: selection)
            app.register(coordinator)
            coordinator.prepareBrowser(restoring: false, show: false)
            // The explanation was seen, so choosing a space of another profile switches without a sheet.
            SpaceSwitchNotice.defaults = UserDefaults(suiteName: suite)!
            SpaceSwitchNotice.stopAsking()
        }

        func close(keeping otherOwners: Set<UUID> = []) {
            app.windows.forEach { $0.closeWindow() }
            SpaceSwitchNotice.defaults.removePersistentDomain(forName: suite)
            SpaceSwitchNotice.defaults = savedNotices
            for profile in catalog.profiles where !profile.isOriginal && !otherOwners.contains(profile.id) {
                BrowserProfileContext.forget(profile.id)
                SpaceStore.forget(profile.id)
                ProfileSettingsStore.forget(profile.id)
                try? FileManager.default.removeItem(at: profile.supportDirectory)
            }
            try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
        }
    }

    // MARK: - Separate sign-ins

    @Test(arguments: [false, true])
    func switchingToAnEmptySpaceClosesAPeekOverAnActivePin(dismissalStarted: Bool) async throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let coordinator = fixture.coordinator
        let browser = coordinator.browser
        let store = SpaceStore(profile: browser.context.profile, file: nil)
        let other = store.add(name: "Other")
        browser.adoptSpaces(from: store)
        let pin = browser.addPage("https://peek-pin.example.test/")
        browser.pin(pin)
        browser.activate(pin)
        let peek = browser.makePeekTab(try #require(URL(string: "about:blank")), from: pin)
        coordinator.peek.show(peek, from: pin.id, at: .zero)
        let page = peek.page
        let generation = page.credentialGeneration
        try #require(coordinator.shownPeek === peek)

        if dismissalStarted {
            let retired = peek.onPageRetired
            peek.onPageRetired = { outgoing in
                retired?(outgoing)
                // Start dismissal after the switch has begun, before it installs the replacement.
                #expect(coordinator.peek.dismiss(using: browser, clock: TestClock()))
                #expect(!peek.isClosed && page.credentialGeneration > generation)
                #expect(page.vaultScope == .unavailable)
                browser.switchSpace(to: other.id)
            }
            let otherEngine: BrowserEngine = page.engine == .webKit ? .chromium : .webKit
            try #require(await peek.replaceEngine(with: otherEngine))
            peek.onPageRetired = retired
            let replacement = try #require(peek.liveView)
            #expect(replacement !== page && replacement.engine == otherEngine)
            #expect(replacement.vaultScope == .unavailable)
            #expect(replacement.credentialGeneration > 0)
            #expect(throws: CredentialVaultError.unauthorized) {
                try replacement.vaultScope.manager(for: UUID())
            }
            #expect(browser.vaultScope(for: peek) == .unavailable)
            coordinator.peek.show(peek, from: pin.id, at: .zero)
            coordinator.keepPeek()
            #expect(!browser.tabs.contains { $0 === peek })
        } else {
            browser.switchSpace(to: other.id)
        }

        #expect(browser.activeTab === pin)
        #expect(browser.currentSpaceID == other.id)
        #expect(coordinator.peek.tab == nil && coordinator.shownPeek == nil)
        #expect(page.credentialGeneration > generation)
        #expect(peek.isClosed != dismissalStarted)
    }

    @Test(arguments: ["", "-retry"])
    func aCutoverMarkerWithdrawsLiveSpaceVaultAccess(suffix: String) async throws {
        try await withColdSelectedVaultPage { profile, reader, page, selected in
            let cutover = profile.supportDirectory.appending(path: "Credentials.vault.cutover-v1" + suffix)
            let stamp = await reader.membershipStamp()
            let generation = page.credentialGeneration

            try Data("fixture".utf8).write(to: cutover)
            #expect(await reader.membershipStamp() != stamp)
            try #require(await waitUntil(timeout: .seconds(5)) { page.vaultScope == .unavailable })
            #expect(page.credentialGeneration > generation)
            try FileManager.default.removeItem(at: cutover)
            #expect(await waitUntil { page.vaultScope == selected })
        }
    }

    @Test func aVaultFileACLWithdrawsLiveSpaceVaultAccess() async throws {
        try await withColdSelectedVaultPage { profile, reader, page, selected in
            let file = profile.supportDirectory.appending(path: "Credentials.vault")
            let stamp = await reader.membershipStamp()
            let generation = page.credentialGeneration
            let comparedKeys: Set<FileAttributeKey> = [.systemFileNumber, .size, .modificationDate, .posixPermissions]
            let before = try FileManager.default.attributesOfItem(atPath: file.path).filter { comparedKeys.contains($0.key) } as NSDictionary
            defer { try? changeACL(["-N"], of: file) }

            try changeACL(["+a", "everyone deny read"], of: file)
            let after = try FileManager.default.attributesOfItem(atPath: file.path).filter { comparedKeys.contains($0.key) } as NSDictionary
            #expect(after == before)
            await #expect(throws: CredentialStoreError.self) { try await reader.listing() }
            #expect(await reader.membershipStamp() != stamp)
            try #require(await waitUntil(timeout: .seconds(5)) { page.vaultScope == .unavailable })
            #expect(page.credentialGeneration > generation)

            try changeACL(["-N"], of: file)
            #expect(await waitUntil { page.vaultScope == selected })
        }
    }

    @Test func aDanglingVaultSymlinkAndTargetACLFollowStoreAccessDecisions() async throws {
        try await withColdSelectedVaultPage { profile, reader, page, selected in
            let vault = profile.supportDirectory.appending(path: "Credentials.vault")
            let target = profile.supportDirectory.appending(path: "Credentials.vault.linked-target")
            let stubBytes = try Data(contentsOf: vault)
            defer { try? changeACL(["-N"], of: target) }

            try FileManager.default.removeItem(at: vault)
            VaultStateChanges.shared.forgetMembership(profile.id)
            try #require(await waitUntil(timeout: .seconds(5)) { page.vaultScope == selected })
            let absentStamp = await reader.membershipStamp()
            let absentGeneration = page.credentialGeneration

            try FileManager.default.createSymbolicLink(atPath: vault.path, withDestinationPath: target.lastPathComponent)
            await #expect(throws: CredentialStoreError.self) { try await reader.listing() }
            #expect(await reader.membershipStamp() != absentStamp)
            try #require(await waitUntil(timeout: .seconds(5)) { page.vaultScope == .unavailable })
            #expect(page.credentialGeneration > absentGeneration)

            try stubBytes.write(to: target)
            try #require(await waitUntil(timeout: .seconds(5)) { page.vaultScope == selected })
            let linkedStamp = await reader.membershipStamp()
            let linkedGeneration = page.credentialGeneration

            try changeACL(["+a", "everyone deny read"], of: target)
            await #expect(throws: CredentialStoreError.self) { try await reader.listing() }
            #expect(await reader.membershipStamp() != linkedStamp)
            try #require(await waitUntil(timeout: .seconds(5)) { page.vaultScope == .unavailable })
            #expect(page.credentialGeneration > linkedGeneration)

            try changeACL(["-N"], of: target)
            try #require(await waitUntil(timeout: .seconds(5)) { page.vaultScope == selected })
        }
    }

    private func changeACL(_ arguments: [String], of file: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/chmod")
        process.arguments = arguments + [file.path]
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
    }

    private func withColdSelectedVaultPage(
        _ verify: (Profile, ProfileVaultStore, BrowserPage, BrowserVaultScope) async throws -> Void
    ) async throws {
        try await VaultManagerFixture.with(vaults: [.locked]) { profile, _, vaults in
            let fixture = Fixture()
            defer { fixture.close(keeping: [profile.id]) }
            let owner = try #require(fixture.catalog.adopt(id: profile.id, name: profile.name, symbol: profile.symbol, color: profile.color))
            let vaultID = try #require(vaults.first?.vaultID)
            let reader = try CredentialManager.store(for: profile)
            VaultStateChanges.shared.forgetMembership(profile.id)
            let browser = BrowserModel(context: .shared(for: fixture.work), database: .temporary())
            defer { browser.closeAllTabs(saving: false) }
            browser.vaultProfileCatalog = fixture.catalog
            let store = SpaceStore(profile: fixture.work, file: fixture.file.deletingLastPathComponent().appending(path: "selected-vault-spaces.json"))
            let home = try #require(store.spaces.first)
            _ = try store.saveEditorChoice(.init(name: "Selected", symbol: "key", vault: .init(profileID: owner.id, vaultID: vaultID)), editing: home)
            browser.adoptSpaces(from: store)
            let page = browser.newTab().page
            let selected = BrowserVaultScope.selected(owner: owner, vaultID: vaultID)
            try #require(await waitUntil { page.vaultScope == selected })
            try await verify(profile, reader, page, selected)
        }
    }

    @Test func aColdSpaceVaultScopeTracksVaultsWrittenByAnotherStore() async throws {
        try await VaultManagerFixture.with(vaults: []) { profile, _, _ in
            let fixture = Fixture()
            defer { fixture.close(keeping: [profile.id]) }
            let owner = try #require(fixture.catalog.adopt(id: profile.id, name: profile.name, symbol: profile.symbol, color: profile.color))
            let reader = try CredentialManager.store(for: profile)
            nonisolated(unsafe) let defaults = ProfileSettingsStore.defaults(for: profile)
            let writer = ProfileVaultStore(profileID: profile.id, directory: profile.supportDirectory, defaults: defaults)
            try #require(reader !== writer)
            let firstProof = VaultFixtures.proof(1), removedProof = VaultFixtures.proof(2)
            let access = VaultAccess(profileID: profile.id, epoch: 1, deadline: .now.advanced(by: .seconds(60)))
            let first = try await writer.createVault(name: "Authorizer", unlock: firstProof, authorizedBy: .firstVault(lease: access))
            try await writer.unlock(
                vaultID: first, credentialID: firstProof.credentialID, prf: firstProof.prf, confirmMigration: false,
                access: access, verifying: nil, scratchWarning: nil
            )
            let authority = VaultCreationAuthority.unlockedVault(vaultID: first, access: access)
            let removed = try await writer.createVault(name: "Remove", unlock: removedProof, authorizedBy: authority)
            let browser = BrowserModel(context: .shared(for: fixture.work), database: .temporary())
            defer { browser.closeAllTabs(saving: false) }
            browser.vaultProfileCatalog = fixture.catalog
            let store = SpaceStore(profile: fixture.work, file: fixture.file.deletingLastPathComponent().appending(path: "external-vault-spaces.json"))
            let home = try #require(store.spaces.first)
            let chosen = try store.saveEditorChoice(.init(name: "Selected", symbol: "key", vault: .init(profileID: owner.id, vaultID: removed)), editing: home)
            browser.adoptSpaces(from: store)
            let page = browser.newTab().page
            try #require(await waitUntil { page.vaultScope == .selected(owner: owner, vaultID: removed) })
            let before = page.credentialGeneration

            let removalAccess = VaultAccess(profileID: profile.id, epoch: 2, deadline: .now.advanced(by: .seconds(60)))
            try await writer.unlock(
                vaultID: removed, credentialID: removedProof.credentialID, prf: removedProof.prf, confirmMigration: false,
                access: removalAccess, verifying: nil, scratchWarning: nil
            )
            try await writer.deleteEmptyVault(vaultID: removed, using: removalAccess)
            #expect(try await reader.listing().map(\.vaultID) == [first])
            try #require(await waitUntil { page.vaultScope == .unavailable })
            #expect(page.credentialGeneration > before)

            let added = try await writer.createVault(name: "New", unlock: VaultFixtures.proof(3), authorizedBy: authority)
            let newChoice = SpaceEditor.Choice(name: "New", symbol: "key", vault: .init(profileID: owner.id, vaultID: added))
            _ = try store.saveEditorChoice(newChoice, editing: chosen)
            #expect(await waitUntil { page.vaultScope == .selected(owner: owner, vaultID: added) })
            await writer.close()
        }
    }

    @Test func vaultRoutingCoalescesUnreadableProfileCatalogLookups() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "profiles.json")
        try Data("unreadable".utf8).write(to: file)
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let catalog = ProfileStore(file: file, readForVaultRecovery: { file in
            defer { reads.withLock { $0 += 1 } }
            return try Data(contentsOf: file)
        })
        let selection = ProfileStore.selection(profile: .original(), catalog: catalog)
        for _ in 0..<100 {
            #expect(catalog.profilesForVaultRouting == nil && selection.profilesForVaultRouting == nil)
        }
        try #require(await waitUntil { reads.withLock { $0 } == 1 })

        let repaired = directory.appending(path: "repaired.json")
        let owner = ProfileStore(file: repaired).add(name: "Recovered")
        try Data(contentsOf: repaired).write(to: file, options: .atomic)
        for _ in 0..<100 {
            #expect(selection.profilesForVaultRouting == nil)
        }
        #expect(reads.withLock { $0 } == 1)
        try #require(await waitUntil { selection.profilesForVaultRouting?.contains(owner) == true })
        #expect(reads.withLock { $0 } == 2)
    }

    @Test func anUnplacedTabUsesOnlyACompleteProfilesCommonVaultScope() async throws {
        try await VaultManagerFixture.with(vaults: [.unlocked, .locked]) { owner, _, vaults in
            let selected = try #require(vaults.last)
            try await checkCommonScope(owner: owner, selected: selected)
        }
    }

    private func checkCommonScope(owner: Profile, selected: FixtureVault) async throws {
        let fixture = Fixture()
        defer { fixture.close(keeping: [owner.id]) }
        let profile = fixture.work
        let localOwner = try #require(fixture.catalog.adopt(id: owner.id, name: owner.name, symbol: owner.symbol, color: owner.color))
        let browser = BrowserModel(context: .shared(for: profile), database: .temporary())
        defer { browser.closeAllTabs(saving: false) }
        browser.vaultProfileCatalog = fixture.catalog
        let file = fixture.file.deletingLastPathComponent().appending(path: "vault-spaces.json")
        let store = SpaceStore(profile: profile, file: file)
        let home = try #require(store.spaces.first)
        browser.adoptSpaces(from: store)
        let tab = browser.newTab()
        browser.unplacedSpaceRows.insert(.tab(tab.id))
        tab.spaceID = nil

        #expect(browser.vaultScope(for: tab) == .profile(profile))
        let second = store.add(name: "Same sign-ins")
        browser.adoptSpaces(from: store)
        #expect(browser.vaultScope(for: tab) == .profile(profile))
        browser.adoptSpaces([home.id])
        #expect(browser.vaultScope(for: tab) == .unavailable)
        browser.adoptSpaces(from: store)

        let page = tab.page
        let beforeEdit = page.credentialGeneration
        let reference = SpaceVaultReference(profileID: owner.id, vaultID: selected.vaultID)
        let choice = SpaceEditor.Choice(name: "Chosen vault", symbol: "key", vault: reference)
        let edited = try store.saveEditorChoice(choice, editing: second)
        #expect(browser.vaultScope(for: tab) == .unavailable)
        #expect(page.credentialGeneration > beforeEdit)
        _ = try store.saveEditorChoice(choice, editing: home)
        #expect(!selected.manager.isUnlocked)
        #expect(browser.vaultScope(for: tab) == .selected(owner: localOwner, vaultID: reference.vaultID))

        let missing = SpaceVaultReference(profileID: UUID(), vaultID: reference.vaultID)
        let inaccessible = SpaceEditor.Choice(name: "Unavailable vault", symbol: "key", vault: missing)
        let missingSpace = try store.saveEditorChoice(inaccessible, editing: edited)
        #expect(browser.vaultScope(for: tab) == .unavailable)
        _ = try store.saveEditorChoice(choice, editing: missingSpace)
        #expect(browser.vaultScope(for: tab) == .selected(owner: localOwner, vaultID: reference.vaultID))

        try await VaultManagerFixture.unlock(selected)
        let beforeDeletion = page.credentialGeneration
        try await selected.manager.deleteEmptyVault(authorizedEpoch: #require(selected.manager.authorizationEpoch))
        #expect(fixture.catalog.verifiedProfiles?.contains(localOwner) == true)
        #expect(browser.vaultScope(for: tab) == .unavailable)
        #expect(page.credentialGeneration > beforeDeletion)
    }

    @Test func linksKeepTheirOpenersPlacementInPeekAndInNewWindows() async throws {
        try await VaultManagerFixture.with(vaults: [.locked]) { owner, _, vaults in
            let fixture = Fixture()
            defer { fixture.close(keeping: [owner.id]) }
            let home = Space(id: UUID(), name: "Link opener", symbol: "person", color: .blue)
            let browsing = try fixture.catalog.addProfile(forFirstSpace: home)
            let browser = BrowserModel(context: .shared(for: browsing), windowID: UUID())
            let source = AppCoordinator(browser: browser, profiles: .selection(profile: browsing, catalog: fixture.catalog))
            fixture.app.register(source)
            source.prepareBrowser(restoring: false, show: false)
            let localOwner = try #require(fixture.catalog.adopt(id: owner.id, name: owner.name, symbol: owner.symbol, color: owner.color))
            let vaultID = try #require(vaults.first).vaultID
            let choice = SpaceEditor.Choice(name: "Chosen vault", symbol: "key", vault: .init(profileID: owner.id, vaultID: vaultID))
            let store = try #require(source.context.spaces)
            let selected = try store.saveEditorChoice(choice)
            source.refreshSpaces()
            browser.switchSpace(to: selected.id)
            let unplaced = browser.addPage("https://unplaced-link.example.test/")
            browser.unplacedSpaceRows.insert(.tab(unplaced.id))
            unplaced.spaceID = nil
            let url = try #require(URL(string: "about:blank"))
            let peek = browser.makePeekTab(url, from: unplaced)
            defer { browser.dismissPeekTab(peek) }
            let peekPage = peek.page
            #expect(peek.spaceID == nil && browser.unplacedSpaceRows.contains(.tab(peek.id)))
            #expect(peekPage.vaultScope == .unavailable)
            let before = peekPage.credentialGeneration
            let edited = try store.saveEditorChoice(choice, editing: home)
            #expect(peekPage.vaultScope == .selected(owner: localOwner, vaultID: vaultID))
            #expect(peekPage.credentialGeneration > before)
            let old = SpaceEditor.Choice(name: home.name, symbol: home.symbol, vault: home.vault)
            _ = try store.saveEditorChoice(old, editing: edited)
            #expect(peekPage.vaultScope == .unavailable)

            let pinned = browser.pinned("https://pinned-link.example.test/")
            browser.unplacedSpaceRows.insert(.tab(pinned.id))
            let pinnedPeek = browser.makePeekTab(url, from: pinned)
            defer { browser.dismissPeekTab(pinnedPeek) }
            #expect(pinnedPeek.spaceID == selected.id && !browser.unplacedSpaceRows.contains(.tab(pinnedPeek.id)))
            let newWindow = try #require(source.openLinkInNewWindow(url, from: pinned))
            let opened = try #require(newWindow.browser.activeTab)
            #expect(opened.spaceID == selected.id && newWindow.browser.currentSpaceID == selected.id)
            #expect(!newWindow.browser.unplacedSpaceRows.contains(.tab(opened.id)))
            #expect(opened.page.vaultScope == .selected(owner: localOwner, vaultID: vaultID))

            let looseWindow = try #require(source.openLinkInNewWindow(url, from: unplaced))
            let loose = try #require(looseWindow.browser.activeTab)
            #expect(loose.spaceID == nil && looseWindow.browser.unplacedSpaceRows.contains(.tab(loose.id)))
            #expect(loose.page.vaultScope == .unavailable)
        }
    }

    @Test func anUnplacedTabFailsClosedWhileSpaceMembershipIsUnloaded() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let profile = fixture.work
        let browser = BrowserModel(context: .shared(for: profile), database: .temporary())
        defer { browser.closeAllTabs(saving: false) }
        let tab = browser.newTab()
        browser.unplacedSpaceRows.insert(.tab(tab.id))
        #expect(browser.vaultScope(for: tab) == .unavailable)

        let file = fixture.file.deletingLastPathComponent().appending(path: "unreadable-spaces.json")
        try Data("invalid".utf8).write(to: file)
        let store = SpaceStore(profile: profile, file: file)
        browser.adoptSpaces(from: store)
        #expect(browser.pendingSpaceStore != nil)
        #expect(browser.vaultScope(for: tab) == .unavailable)

        let recovered = Space(id: UUID(), name: "Recovered", symbol: "key", color: .blue)
        try JSONEncoder().encode([recovered]).write(to: file)
        browser.adoptSpaces(from: store)
        #expect(browser.pendingSpaceStore == nil)
        #expect(browser.vaultScope(for: tab) == .profile(profile))
    }

    @Test func openingVaultSettingsUsesTheCallingSpaceEvenWhenAnotherSpaceAlreadyHasSettings() async throws {
        try await VaultManagerFixture.with(vaults: [.unlocked, .unlocked]) { owner, _, vaults in
            let fixture = Fixture()
            defer { fixture.close(keeping: [owner.id]) }
            let coordinator = fixture.coordinator, browser = coordinator.browser
            _ = try #require(fixture.catalog.adopt(id: owner.id, name: owner.name, symbol: owner.symbol, color: owner.color))
            let first = SpaceVaultReference(profileID: owner.id, vaultID: vaults[0].vaultID)
            let second = SpaceVaultReference(profileID: owner.id, vaultID: vaults[1].vaultID)
            let local = SpaceEditor.Choice(name: "Local Work", symbol: "briefcase", sharing: .separate, vault: first)
            let work = try await coordinator.saveSpace(local, editing: nil, openedIn: coordinator.context.profile.id)
            try #require(await waitUntil { coordinator.context.profile.id == work.profile.id })
            coordinator.openSettings(.sync)
            let previous = try #require(browser.activeTab)
            let choice = SpaceEditor.Choice(name: "Studio Work", symbol: "briefcase", sharing: .profile(work.profile.id), vault: second)
            let joined = try await coordinator.saveSpace(choice, editing: nil, openedIn: work.profile.id)
            browser.switchSpace(to: joined.id)
            coordinator.openSettings(.autofill)
            let settings = try #require(browser.activeTab)
            #expect(settings !== previous)
            #expect(browser.currentSpaceID == joined.id && settings.spaceID == joined.id)
            #expect(browser.vaultScope().contains(vaults[1].manager) && !browser.vaultScope().contains(vaults[0].manager))
            coordinator.routeSettings(to: .profiles)
            #expect(settings.urlString == SystemPages.settingsURL(.profiles).absoluteString)
            #expect(previous.urlString == SystemPages.settingsURL(.sync).absoluteString)
            browser.switchSpace(to: work.id)
            coordinator.openSettings(.sync)
            #expect(browser.activeTab === previous)
            #expect(browser.vaultScope().contains(vaults[0].manager) && !browser.vaultScope().contains(vaults[1].manager))
        }
    }

    @Test func aSeparateSpaceIsANewProfileWhoseFirstSpaceItIs() async throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let coordinator = fixture.coordinator

        let space = try #require(coordinator.createSpace(name: "Side project", symbol: "hammer", sharing: .separate))

        let created = try #require(fixture.catalog.profiles.first { $0.name == "Side project" })
        #expect(created.symbol == "hammer")
        #expect(SpaceStore.shared(for: created)?.spaces == [space])
        #expect(created.supportDirectory != Profile.original().supportDirectory)
        #expect(created.databaseURL != Profile.original().databaseURL)
        #expect(await waitUntil { coordinator.profiles.current.id == created.id })
        #expect(coordinator.context.profile.id == created.id)
        #expect(coordinator.browser.currentSpaceID == space.id)
    }

    @Test func separateSignInsKeepTheChosenVaultAcrossReopeningAndForeignEdits() async throws {
        try await VaultManagerFixture.with(vaults: [.locked, .locked]) { owner, _, vaults in
            let fixture = Fixture()
            defer { fixture.close(keeping: [owner.id]) }
            let catalog = fixture.catalog, coordinator = fixture.coordinator
            _ = try #require(catalog.adopt(id: owner.id, name: owner.name, symbol: owner.symbol, color: owner.color,
                                          publicationSource: ProfilePublicationSource(macName: "Fixture Mac")))
            let ref = SpaceVaultReference(profileID: owner.id, vaultID: vaults[1].vaultID)
            let choice = SpaceEditor.Choice(name: "Side project", symbol: "hammer", sharing: .separate, vault: ref)
            let origin = coordinator.context.profile.id
            let created = try await coordinator.saveSpace(choice, editing: nil, openedIn: origin)
            #expect(created.profile.id != owner.id && created.profile.id != origin)
            #expect(created.space.vault == ref)
            #expect(ProfileStore(file: fixture.file).verifiedProfiles?.contains(created.profile) == true)
            #expect(SpaceStore(profile: created.profile, file: created.profile.spacesFile).spaces == [created.space])
            try #require(await waitUntil { coordinator.context.profile.id == created.profile.id })
            let websiteData = coordinator.context.dataStore
            #expect(websiteData.identifier == created.profile.id)
            try await checkIndependentCookies(websiteData, owner.makeDataStore())

            await coordinator.switchProfile(to: fixture.work)
            let clear = SpaceEditor.Choice(name: "Renamed", symbol: "star")
            let edited = try await coordinator.saveSpace(clear, editing: created, openedIn: fixture.work.id)
            #expect(edited.space.id == created.id && edited.space.vault == nil)
            #expect(SpaceStore(profile: created.profile, file: created.profile.spacesFile).spaces == [edited.space])
            #expect(coordinator.context.profile.id == fixture.work.id)
        }
    }

    private func checkIndependentCookies(_ space: WKWebsiteDataStore, _ owner: WKWebsiteDataStore) async throws {
        let domain = "\(UUID().uuidString.lowercased()).example.test"
        func cookie(_ value: String) throws -> HTTPCookie {
            try #require(HTTPCookie(properties: [.domain: domain, .path: "/", .name: "session", .value: value]))
        }
        let spaceCookie = try cookie("space"), ownerCookie = try cookie("owner")
        await owner.httpCookieStore.setCookie(ownerCookie)
        await space.httpCookieStore.setCookie(spaceCookie)
        func matches(_ cookie: HTTPCookie) -> Bool {
            cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")) == domain && cookie.name == "session"
        }
        let inSpace = await space.httpCookieStore.allCookies().filter(matches)
        let inOwner = await owner.httpCookieStore.allCookies().filter(matches)
        #expect(inSpace.map(\.value) == ["space"])
        #expect(inOwner.map(\.value) == ["owner"])
        await space.httpCookieStore.deleteCookie(spaceCookie)
        await owner.httpCookieStore.deleteCookie(ownerCookie)
    }

    @Test func anUnavailableVaultCannotCreateAProfileOrReplaceAnExistingChoice() async throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let coordinator = fixture.coordinator
        let ref = SpaceVaultReference(profileID: fixture.work.id, vaultID: UUID())
        let choice = SpaceEditor.Choice(name: "Uncommitted", symbol: "book", sharing: .separate, vault: ref)
        let missing = SpaceVaultReference(profileID: UUID(), vaultID: UUID())
        let held = Space(id: UUID(), name: "Keep me", symbol: "key", color: .blue, vault: missing)
        let profile = try fixture.catalog.addProfile(forFirstSpace: held)
        let before = fixture.catalog.profiles
        await #expect(throws: SpaceEditorError.vaultUnavailable) {
            try await coordinator.saveSpace(choice, editing: nil, openedIn: coordinator.context.profile.id)
        }
        let picker = SpaceVaultPicker(.init(), selected: missing)
        #expect(picker.vault == missing)
        let edit = SpaceEditor.Choice(name: "Still unavailable", symbol: "book", vault: picker.vault)
        await #expect(throws: SpaceEditorError.vaultUnavailable) {
            try await coordinator.saveSpace(edit, editing: SpaceEntry(space: held, profile: profile), openedIn: coordinator.context.profile.id)
        }
        #expect(SpaceStore(profile: profile, file: profile.spacesFile).spaces == [held])
        picker.selectItem(at: 0)
        #expect(picker.vault == nil)
        #expect(fixture.catalog.profiles == before)
        #expect(ProfileStore(file: fixture.file).verifiedProfiles == before)
    }

    @Test func aFirstRunCanChooseTheProfileDefaultWithoutCreatingAVault() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "profiles.json")
        let catalog = ProfileStore(file: file)
        #expect(try catalog.profilesForSpaceEditor() == [.original()])
        #expect(ProfileStore(file: file).verifiedProfiles == [.original()])
        try await VaultManagerFixture.with(vaults: []) { empty, _, _ in
            let choices = await SpaceVaultPicker.Choices.load(from: [empty, .privateBrowsing()])
            #expect(choices.options.isEmpty && !choices.hasUnreadableProfile)
            let picker = SpaceVaultPicker(choices, selected: nil)
            #expect(picker.numberOfItems == 1)
            #expect(try picker.selectedReference() == nil)
            let store = try CredentialManager.store(for: empty)
            #expect(await store.openState() == .firstRun)
        }
    }

    @Test func aCatalogWriteFailureDoesNotExposeAnUnboundProfileOrDuplicateARetry() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let catalog = fixture.catalog
        let before = catalog.profiles
        let ref = SpaceVaultReference(profileID: fixture.work.id, vaultID: UUID())
        let space = Space(id: UUID(), name: "Retry", symbol: "book", color: .blue, vault: ref)
        let backup = fixture.file.appendingPathExtension("saved")
        try FileManager.default.moveItem(at: fixture.file, to: backup)
        try FileManager.default.createDirectory(at: fixture.file, withIntermediateDirectories: false)
        #expect(throws: (any Error).self) { try catalog.addProfile(forFirstSpace: space) }
        #expect(catalog.profiles == before)
        try FileManager.default.removeItem(at: fixture.file)
        try FileManager.default.moveItem(at: backup, to: fixture.file)
        let profile = try catalog.addProfile(forFirstSpace: space)
        #expect(catalog.profiles == before + [profile])
        #expect(SpaceStore(profile: profile, file: profile.spacesFile).spaces == [space])
    }

    @Test func vaultPickerDistinguishesSameNamedProfilesAndMasksTheNameAfterLock() async throws {
        try await VaultManagerFixture.with(vaults: [.unlocked]) { owner, _, vaults in
            let vault = try #require(vaults.first)
            let epoch = try #require(vault.manager.authorizationEpoch)
            _ = try await vault.manager.renameVault("Fixture Passwords", authorizedEpoch: epoch)
            var published = owner
            published.publicationOrigin = .published(ProfilePublicationSource(macName: "Fixture Mac"))
            let local = Profile(id: UUID(), name: owner.name, symbol: "key", color: .red)
            let duplicate = Profile(id: UUID(), name: owner.name, symbol: "key", color: .gray)
            let profiles = [local, duplicate, published, .privateBrowsing()]
            #expect(local.vaultPickerLabel(among: profiles) != duplicate.vaultPickerLabel(among: profiles))
            let choices = await SpaceVaultPicker.Choices.load(from: profiles)
            let selected = SpaceVaultReference(profileID: owner.id, vaultID: vault.vaultID)
            let picker = SpaceVaultPicker(choices, selected: selected)
            #expect(choices.options.map(\.id) == [selected])
            #expect(picker.titleOfSelectedItem?.contains("Fixture Mac") == true)
            #expect(picker.titleOfSelectedItem?.contains("Fixture Passwords") == true)
            vault.manager.lock(reason: .manual)
            #expect(await waitUntil { picker.titleOfSelectedItem?.contains("Fixture Passwords") == false })
            #expect(picker.titleOfSelectedItem?.contains(String(localized: "Vault \(1) (locked)")) == true)
            #expect(picker.vault == selected)
        }
    }

    @Test func theNativeNewAndEditSheetsSaveTheChosenVault() async throws {
        try await VaultManagerFixture.with(vaults: [.locked]) { owner, _, vaults in
            let fixture = Fixture()
            defer { fixture.close(keeping: [owner.id]) }
            let coordinator = fixture.coordinator
            _ = try #require(fixture.catalog.adopt(id: owner.id, name: owner.name, symbol: owner.symbol, color: owner.color))
            let reference = SpaceVaultReference(profileID: owner.id, vaultID: try #require(vaults.first).vaultID)
            coordinator.showBrowser(activate: false)
            let window = try #require(coordinator.nativeWindow)

            @MainActor func controls(in view: NSView) -> [NSView] {
                [view] + view.subviews.flatMap { controls(in: $0) }
            }
            @MainActor func submit(_ title: String, answer: @MainActor ([NSView], SpaceVaultPicker) throws -> Void) async throws {
                try #require(await waitUntil { window.attachedSheet?.contentView != nil })
                let sheet = try #require(window.attachedSheet)
                do {
                    let views = controls(in: try #require(sheet.contentView))
                    let vault = try #require(views.compactMap { $0 as? SpaceVaultPicker }.first)
                    try answer(views, vault)
                    let button = try #require(views.compactMap { $0 as? NSButton }.first { $0.title == title })
                    button.performClick(nil)
                } catch {
                    window.endSheet(sheet, returnCode: .alertSecondButtonReturn)
                    throw error
                }
            }

            coordinator.showNewSpaceEditor()
            try await submit(String(localized: "Create Space")) { views, vault in
                let name = try #require(views.compactMap { $0 as? NSTextField }.first { $0.placeholderString == String(localized: "Space Name") })
                name.stringValue = "Sheet fixture"
                let signIns = try #require(views.compactMap { $0 as? NSPopUpButton }.first { $0.accessibilityLabel() == String(localized: "Sign-ins and data") })
                signIns.selectItem(withTitle: String(localized: "Separate sign-ins and data"))
                vault.select(try #require(vault.itemArray.first { $0.representedObject as? SpaceVaultReference == reference }))
            }
            try #require(await waitUntil { coordinator.currentSpace?.name == "Sheet fixture" })
            let entry = SpaceEntry(space: try #require(coordinator.currentSpace), profile: coordinator.context.profile)
            #expect(entry.profile.id != owner.id && entry.space.vault == reference)
            await coordinator.switchProfile(to: fixture.work)
            coordinator.showSpaceEditor(for: entry)
            try await submit(String(localized: "Save")) { _, vault in
                #expect(vault.vault == reference)
                vault.selectItem(at: 0)
            }
            try #require(await waitUntil {
                guard let saved = SpaceStore.shared(for: entry.profile)?.space(id: entry.id) else { return false }
                return saved.vault == nil
            })
            let reopened = try #require(SpaceStore(profile: entry.profile, file: entry.profile.spacesFile).space(id: entry.id))
            #expect(reopened.vault == nil)
            #expect(coordinator.context.profile.id == fixture.work.id)
        }
    }

    @Test func aSpaceSharingAnotherProfilesSignInsJoinsThatProfile() async throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let coordinator = fixture.coordinator
        let profileCount = fixture.catalog.profiles.count

        let space = try #require(coordinator.createSpace(name: "Clients", symbol: "person.2", sharing: .profile(fixture.work.id)))

        #expect(fixture.catalog.profiles.count == profileCount)
        #expect(SpaceStore.shared(for: fixture.work)?.spaces.last == space)
        #expect(await waitUntil { coordinator.profiles.current.id == fixture.work.id })
        #expect(coordinator.browser.currentSpaceID == space.id)
    }

    @Test func theNewProfileIsNotTheDeveloperProfile() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let trust = MCPTrustStore(storage: MemoryTrustStorage())
        trust.loadIfNeeded()
        try trust.setDeveloperProfile(Profile.originalID)

        _ = fixture.coordinator.createSpace(name: "Side project", symbol: "hammer", sharing: .separate)

        let created = try #require(fixture.catalog.profiles.first { $0.name == "Side project" })
        #expect(!MCPDeveloperAccess.isDeveloperProfile(created, trust: trust))
        #expect(trust.developerProfileID == Profile.originalID)
    }

    // MARK: - Switching

    @Test func choosingASpaceOfAnotherProfileSwitchesAndLandsInIt() async throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let coordinator = fixture.coordinator
        let second = try #require(SpaceStore.shared(for: fixture.work)).add(name: "Work B")
        let left = coordinator.browser.newTab()

        await coordinator.switchProfile(to: fixture.work, landingIn: second.id)

        #expect(coordinator.profiles.current.id == fixture.work.id)
        #expect(coordinator.browser.currentSpaceID == second.id)
        #expect(coordinator.browser.activeTab?.spaceID == second.id)
        #expect(!coordinator.browser.tabs.contains { $0 === left })
        #expect(coordinator.notice == fixture.work.name)
        #expect(!coordinator.isSwitchingProfile)
    }

    @Test func theSwitcherListsEveryProfilesSpacesInProfileOrder() async throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let coordinator = fixture.coordinator
        let entries = coordinator.spaceEntries
        let index = try #require(entries.firstIndex { $0.profile.id == fixture.work.id })

        #expect(entries.prefix(index).allSatisfy { $0.profile.isOriginal })
        #expect(entries.count == index + 1)
        #expect(coordinator.showsSpaceSwitcher)

        coordinator.switchToSpace(at: index)

        #expect(await waitUntil { coordinator.profiles.current.id == fixture.work.id })
        #expect(coordinator.browser.currentSpaceID == entries[index].id)
    }

    @Test func theSwitcherExplainsAProfileSwitchUntilToldNotTo() throws {
        let saved = SpaceSwitchNotice.defaults
        let suite = AppDatabase.defaultsSuite("SpaceSwitchNotice-\(UUID().uuidString)")
        let defaults = try #require(UserDefaults(suiteName: suite))
        SpaceSwitchNotice.defaults = defaults
        defer {
            defaults.removePersistentDomain(forName: suite)
            SpaceSwitchNotice.defaults = saved
        }

        #expect(SpaceSwitchNotice.isNeeded)
        SpaceSwitchNotice.stopAsking()
        #expect(!SpaceSwitchNotice.isNeeded)
    }

    @Test func aPrivateWindowListsNoSpaces() {
        let coordinator = AppCoordinator(browser: BrowserModel(context: .shared(for: .privateBrowsing()), windowID: UUID()))
        defer { coordinator.browser.closeAllTabs(saving: false) }

        #expect(coordinator.spaceEntries.isEmpty)
        #expect(!coordinator.showsSpaceSwitcher)
        #expect(coordinator.createSpace(name: "Nope", symbol: "star", sharing: .separate) == nil)
    }

    // MARK: - Deleting

    @Test func deletingASpaceNeverRemovesItsProfile() async throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let coordinator = fixture.coordinator
        await coordinator.switchProfile(to: fixture.work)
        let store = try #require(SpaceStore.shared(for: fixture.work))
        let first = try #require(store.spaces.first)
        let extra = try #require(coordinator.createSpace(name: "Extra", symbol: "star"))

        coordinator.deleteSpace(extra)

        #expect(store.spaces == [first])
        #expect(fixture.catalog.profiles.contains { $0.id == fixture.work.id })
        #expect(!coordinator.canDeleteSpace(first))
        coordinator.deleteSpace(first)
        #expect(store.spaces == [first])
        #expect(fixture.catalog.profiles.contains { $0.id == fixture.work.id })
        let personal = try #require(coordinator.spaceEntries.first { $0.profile.isOriginal })
        #expect(!coordinator.canDeleteSpace(personal.space))
    }

    @Test func spacesNeverEraseAProfileOrChooseTheDeveloperProfile() throws {
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let files = [
            "WSurf/App/AppCoordinator+Spaces.swift",
            "WSurf/Profiles/Space.swift",
            "WSurf/Web/Model/BrowserModel+Spaces.swift",
            "WSurf/UI/Sidebar/Spaces/SpaceEditor.swift",
            "WSurf/UI/Sidebar/Spaces/SidebarSpaceSwitcher.swift",
        ]
        for file in files {
            let source = try String(contentsOf: root.appending(path: file), encoding: .utf8)
            for name in ["Profile.erase", "profiles.remove", ".remove(profile", "prepareToRemove", "setDeveloperProfile", "MCPTrustStore"] {
                #expect(!source.contains(name), "\(file) names \(name)")
            }
        }
    }

    // MARK: - The editor

    @Test func theEditorOffersEachProfilesSignInsOrSeparateOnes() {
        let work = Profile(id: UUID(), name: "Work", symbol: "briefcase", color: .blue)

        #expect(SpaceEditor.SharingOption(profile: work).title.contains("Work"))
        #expect(SpaceEditor.sharing(work.id) == .profile(work.id))
        #expect(SpaceEditor.sharing(nil) == .separate)
        #expect(SpaceEditor.choice(name: " Clients ", symbol: "person.2", sharing: .separate)?.sharing == .separate)
    }
}
