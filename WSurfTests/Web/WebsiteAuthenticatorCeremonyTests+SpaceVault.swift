// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import AppKit
import Testing

@testable import WSurf
@testable import WSurfVault

extension WebsiteAuthenticatorCeremonyTests {
    @Test(.boundedWebViews, arguments: [false, true])
    func aRestoredSpaceUsesOnlyItsChosenVaultForPasskeys(legacyPin: Bool) async throws {
        try await withFixture { fixture in
            try await VaultManagerFixture.with(vaults: [.unlocked, .unlocked]) { owner, _, vaults in
                let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: directory) }
                let profiles = ProfileStore(file: directory.appending(path: "profiles.json"))
                for profile in [owner, fixture.profile] {
                    _ = try #require(profiles.adopt(id: profile.id, name: profile.name, symbol: profile.symbol, color: profile.color))
                }
                let spaceID = UUID()
                let spaceFile = directory.appending(path: "Spaces.json")
                let space: [String: Any] = [
                    "id": spaceID.uuidString, "name": "Work", "symbol": "briefcase", "color": "blue",
                    "vault": ["profileID": owner.id.uuidString, "vaultID": vaults[1].vaultID.uuidString],
                ]
                let otherID = UUID()
                let other: [String: Any] = [
                    "id": otherID.uuidString, "name": "Other", "symbol": "key", "color": "gray",
                    "vault": ["profileID": owner.id.uuidString, "vaultID": vaults[0].vaultID.uuidString],
                ]
                let saved = [space, other]
                try JSONSerialization.data(withJSONObject: saved).write(to: spaceFile, options: .atomic)
                let spaces = SpaceStore(profile: fixture.profile, file: spaceFile)
                let browser = BrowserModel(context: fixture.page.context, database: .temporary())
                defer { browser.cancelPendingSave() }
                let coordinator = AppCoordinator(browser: browser, profiles: .selection(profile: fixture.profile, catalog: profiles))
                defer { withExtendedLifetime(coordinator) {} }
                browser.adoptSpaces(from: spaces)
                browser.bindCallbacks(to: fixture.tab)
                if legacyPin {
                    let url = try #require(fixture.page.url)
                    let pin = ProfilePin(id: UUID(), orderKey: "A", kind: .tab, url: url.absoluteString, pinnedURL: url, requiresSpacePlacement: nil)
                    fixture.tab.pinID = pin.id
                    browser.tabs.append(fixture.tab)
                    browser.applyProfilePins([pin])
                    #expect(fixture.tab.spaceID == nil && browser.unplacedSpaceRows.contains(.tab(fixture.tab.id)))
                } else {
                    fixture.tab.spaceID = spaceID
                }

                let user = User()
                let context = try await fixture.context(.create)
                for denied in [fixture.manager, vaults[0].manager] {
                    await #expect(throws: WebsiteAuthenticatorError.self) {
                        try await WebsiteAuthenticator.perform(creation(), context: context, manager: denied, in: fixture.window, interaction: user)
                    }
                }
                #expect(user.prompts.isEmpty)
                let manager = vaults[1].manager
                let passwordOrigin = "https://saved-password.example.test"
                let password = VaultFixtures.account(username: "saved-password", origin: passwordOrigin)
                try await VaultManagerFixture.save([password], in: vaults[1])
                let route = await CredentialRouting.route(scope: fixture.page.vaultScope, origin: passwordOrigin, username: password.username)
                guard case .manager(let routed) = route else {
                    Issue.record("The page did not route to its Space's unlocked vault")
                    return
                }
                #expect(routed === manager)
                let registration = try await WebsiteAuthenticator.perform(creation(), context: context, manager: manager, in: fixture.window, interaction: user)
                user.respond = { .approved(choice: $0.choices.first?.id) }
                let assertion = try await WebsiteAuthenticator.perform(
                    assertion(allow: [registration.result.credentialID]), context: fixture.context(.get), manager: manager, in: fixture.window, interaction: user
                )
                #expect(assertion.result.signature != nil)
                #expect(try await fixture.manager.snapshot().accounts.isEmpty)
                #expect(try await vaults[0].manager.snapshot().accounts.isEmpty)
                if legacyPin {
                    let generation = fixture.page.credentialGeneration
                    browser.switchSpace(to: otherID)
                    #expect(fixture.page.vaultScope.contains(vaults[0].manager))
                    #expect(fixture.page.credentialGeneration > generation)
                    await #expect(throws: WebsiteAuthenticatorError.self) {
                        try await WebsiteAuthenticator.perform(
                            self.assertion(allow: [registration.result.credentialID]), context: fixture.context(.get),
                            manager: manager, in: fixture.window, interaction: user
                        )
                    }
                    let beforeUnpin = fixture.page.credentialGeneration
                    browser.unpin(fixture.tab)
                    #expect(fixture.tab.spaceID == nil && browser.unplacedSpaceRows.contains(.tab(fixture.tab.id)))
                    #expect(fixture.page.vaultScope == .unavailable)
                    #expect(fixture.page.credentialGeneration > beforeUnpin)
                }
            }
        }
    }
}
