// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import AppKit
import Foundation
import SwiftUI
import Testing

@testable import WSurf
import WSurfVault

/// A Passwords window with a stand-in for its content, over a profile catalog of its own: showing the real content would build the
/// credentials page, which opens a vault.
@MainActor
final class PasswordsWindowRig {
    private final class Built {
        var profileIDs: [UUID] = []
    }

    let file: URL
    let catalog: ProfileStore
    /// The selection the window follows: like a browser window's own, over the shared catalog.
    let selection: ProfileStore
    let controller: PasswordsWindow
    private let built: Built

    init() {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("profiles-\(UUID()).json")
        self.file = file
        let catalog = ProfileStore(file: file)
        let selection = ProfileStore.selection(profile: .original(), catalog: catalog)
        let built = Built()
        self.built = built
        self.catalog = catalog
        self.selection = selection
        controller = PasswordsWindow(profiles: { selection }, autosaveName: nil) { profile in
            built.profileIDs.append(profile.id)
            let controller = NSViewController()
            controller.view = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
            return controller
        }
    }

    /// The profile of every content the window built, in order.
    var builtProfileIDs: [UUID] {
        built.profileIDs
    }

    /// How many Passwords windows are showing, whichever rig made them.
    static var openWindowCount: Int {
        NSApp.windows.filter { PasswordsWindow.isPasswordsWindow($0) && $0.isVisible }.count
    }

    func tearDown() {
        controller.window?.close()
        try? FileManager.default.removeItem(at: file)
    }
}

@MainActor
@Suite(.serialized)
struct PasswordsWindowTests {
    @Test func showingTwiceGivesOneWindow() throws {
        let rig = PasswordsWindowRig()
        defer { rig.tearDown() }

        rig.controller.show()
        let first = try #require(rig.controller.window)
        rig.controller.show()

        #expect(rig.controller.window === first)
        #expect(PasswordsWindowRig.openWindowCount == 1)
        #expect(rig.builtProfileIDs.count == 1, "a second show keeps the content, so an open editor is not dropped")
        #expect(first.title == "Passwords")
    }

    @Test func targetedShowsKeepTheWindowAndReplaceTheExactVaultAndCredential() throws {
        let rig = PasswordsWindowRig()
        defer { rig.tearDown() }
        rig.controller.show()
        let window = try #require(rig.controller.window)
        let first = PasswordsWindow.Target(profileID: rig.controller.profile.id, vaultID: UUID(), credentialID: UUID())
        rig.controller.show(target: first)
        let request = try #require(rig.controller.route.request)
        #expect(request.target == first)
        let second = PasswordsWindow.Target(profileID: first.profileID, vaultID: UUID(), credentialID: first.credentialID)
        rig.controller.show(target: second)
        #expect(rig.controller.route.request?.target == second)
        #expect(rig.controller.route.request?.id != request.id)
        #expect(rig.controller.window === window && rig.builtProfileIDs.count == 1)
        window.close()
        #expect(rig.controller.route.request == nil)
    }

    enum PendingSheet: CaseIterable {
        case none, editor, importReview, lockedDestination, unlockDestination, newInCurrentVault
    }

    @Test(arguments: PendingSheet.allCases)
    func targetingASecondVaultWaitsForTheOpenSheetThenFocusesTheRequestedRow(pending: PendingSheet) async throws {
        try await VaultManagerFixture.with(vaults: [.unlocked, .unlocked]) { profile, _, vaults in
            let first = VaultFixtures.account(username: "first")
            let wanted = VaultFixtures.account(id: first.id, username: "wanted")
            try await VaultManagerFixture.save([first], in: vaults[0])
            try await VaultManagerFixture.save([VaultFixtures.account(username: "other"), wanted], in: vaults[1])
            let exchange = CredentialExchangeCoordinator()
            let model = CredentialSettingsModel(profile: profile, exchange: exchange, verifyUser: { _ in })
            let selection = CredentialSelection(), route = PasswordsWindow.Route()
            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: PasswordsWindow.defaultContentSize),
                styleMask: [.titled], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = NSHostingView(rootView: ScrollViewReader { proxy in
                ScrollView {
                    VStack {
                        CredentialSettings(model: model, selection: selection, showsHeader: false, passwordsRoute: route)
                    }
                    .environment(\.settingsScrollProxy, proxy)
                }
            })
            window.orderBack(nil)
            try #require(await waitUntil { model.isLoaded && model.selectedVaultID == vaults[0].vaultID })
            switch pending {
            case .none:
                break
            case .editor, .lockedDestination, .unlockDestination, .newInCurrentVault:
                try await model.beginEditing(accountID: first.id)
                model.draft?.displayName = "Unsaved name"
            case .importReview:
                let csv = Data("url,username,password\nhttps://import.example,import,example-only\n".utf8)
                try await exchange.beginCSVImport(csv, into: vaults[0].manager, owner: model.owner) { _ in }
                try #require(model.importReview != nil)
            }
            let destination = pending == .newInCurrentVault ? vaults[0] : vaults[1]
            let target = pending == .newInCurrentVault ? VaultFixtures.account(username: "newly saved") : wanted
            route.request = .init(target: .init(profileID: profile.id, vaultID: destination.vaultID, credentialID: target.id))
            if pending != .none {
                try await Task.sleep(for: .milliseconds(150))
                #expect(model.selectedVaultID == vaults[0].vaultID)
                if pending == .importReview {
                    #expect(model.importReview != nil)
                    model.cancelImport()
                } else {
                    #expect(model.draft?.displayName == "Unsaved name")
                    if pending == .lockedDestination || pending == .unlockDestination {
                        destination.manager.lock(reason: .manual)
                    } else if pending == .newInCurrentVault {
                        try await VaultManagerFixture.save([first, target], in: destination)
                        #expect(!model.summaries.contains { $0.id == target.id })
                    }
                    model.cancelEditing()
                }
            }
            if pending == .lockedDestination {
                try #require(await waitUntil { model.selectedVaultID == destination.vaultID && !model.isUnlocked })
                await model.select(vaultID: vaults[0].vaultID)
                try await Task.sleep(for: .milliseconds(150))
                #expect(model.selectedVaultID == vaults[0].vaultID && model.isLoaded)
            } else {
                if pending == .unlockDestination {
                    try #require(await waitUntil { model.selectedVaultID == destination.vaultID && !model.isUnlocked })
                    try await VaultManagerFixture.unlock(destination)
                }
                let focused = await waitUntil { model.selectedVaultID == destination.vaultID && selection.cursor == target.id }
                #expect(focused && selection.ownsKeyboard)
                #expect(model.summaries.first { $0.id == selection.cursor }?.username == target.username)
            }
            window.contentView = nil
        }
    }

    @Test func closingDropsTheContentAndTheNextShowBuildsANewOne() throws {
        let rig = PasswordsWindowRig()
        defer { rig.tearDown() }
        rig.controller.show()
        let window = try #require(rig.controller.window)
        #expect(window.contentViewController != nil)

        window.close()

        #expect(window.contentViewController == nil, "the page's unlocked session goes with its content")
        #expect(rig.controller.boundProfileID == nil)
        rig.controller.show()
        #expect(rig.controller.window === window)
        #expect(window.contentViewController != nil)
        #expect(rig.builtProfileIDs.count == 2)
    }

    @Test func theWindowIsNotRestorableAndStaysOnItsOwnSpace() throws {
        let rig = PasswordsWindowRig()
        defer { rig.tearDown() }
        rig.controller.show()
        let window = try #require(rig.controller.window)

        #expect(!window.isRestorable)
        #expect(window.level == .normal)
        #expect(!window.collectionBehavior.contains(.canJoinAllSpaces))
        #expect(!window.collectionBehavior.contains(.stationary))
        #expect(!window.isReleasedWhenClosed)
        #expect(window.contentMinSize == PasswordsWindow.minimumContentSize)
        #expect(!window.isExcludedFromWindowsMenu)
        #expect(PasswordsWindow.frameAutosaveName == "WSurfPasswordsWindow")
    }

    @Test func showingCreatesNoBrowserWindow() {
        let rig = PasswordsWindowRig()
        defer { rig.tearDown() }
        let app = BrowserApplication.shared
        let before = app.windows.count

        rig.controller.show()

        #expect(app.windows.count == before)
    }

    @Test func aPrivateProfileBindsToTheOneToReturnTo() throws {
        let rig = PasswordsWindowRig()
        defer { rig.tearDown() }
        let work = rig.catalog.add(name: "Work")
        rig.selection.markCurrent(work)
        rig.selection.markCurrent(.privateBrowsing())
        #expect(rig.selection.isPrivate)

        rig.controller.show()

        #expect(rig.controller.profile.id == work.id)
        #expect(rig.builtProfileIDs == [work.id])
    }

    @Test func theWindowNeverJoinsTheTabBarOfAnotherWindow() throws {
        let rig = PasswordsWindowRig()
        defer { rig.tearDown() }
        rig.controller.show()

        #expect(try #require(rig.controller.window).tabbingMode == .disallowed)
    }

    /// Links of the window open in a browser window of the window's profile, never another profile's: its cookies and history are
    /// not this vault's, and its Settings are not this profile's.
    @Test func linksOpenInAWindowOfTheWindowsProfileNotAnotherProfilesWindow() throws {
        let rig = PasswordsWindowRig()
        defer { rig.tearDown() }
        let work = rig.catalog.add(name: "Work")
        let app = BrowserApplication()
        func window(of profile: Profile) -> AppCoordinator {
            let context = BrowserProfileContext.shared(for: profile)
            let coordinator = AppCoordinator(
                browser: BrowserModel(context: context, windowID: UUID(), database: .temporary()),
                profiles: ProfileStore.selection(profile: profile, catalog: rig.catalog)
            )
            app.register(coordinator)
            return coordinator
        }
        let personal = window(of: .original())
        let workWindow = window(of: work)
        defer {
            personal.closeWindow()
            if !workWindow.isClosed {
                workWindow.closeWindow()
            }
        }

        app.focus(workWindow)
        #expect(app.externalLinkTarget === workWindow)
        #expect(app.externalLinkTarget(for: .original()) === personal, "the focused window is another profile's")
        #expect(app.externalLinkTarget(for: work) === workWindow)
        #expect(PasswordsWindowContent.linkTarget(in: app, for: .original()) === personal)

        workWindow.closeWindow()
        #expect(app.externalLinkTarget(for: work) == nil, "no window of the profile: the caller opens a new one")
        #expect(app.externalLinkTarget(for: .original()) === personal)
    }

    @Test func refocusingTheOpenWindowRebindsItsContentToTheLastBrowserProfile() throws {
        let rig = PasswordsWindowRig()
        defer { rig.tearDown() }
        let work = rig.catalog.add(name: "Work")
        rig.selection.markCurrent(work)
        rig.controller.show()
        let window = try #require(rig.controller.window)
        rig.selection.markCurrent(.original())
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        #expect(rig.builtProfileIDs == [work.id, Profile.original().id])
    }

    @Test func aProfileSwitchRebindsTheContentOfTheOpenWindow() throws {
        let rig = PasswordsWindowRig()
        defer { rig.tearDown() }
        let work = rig.catalog.add(name: "Work")
        rig.selection.markCurrent(work)
        rig.controller.show()
        let window = try #require(rig.controller.window)

        rig.selection.markCurrent(.original())
        rig.controller.show()

        #expect(rig.controller.window === window)
        #expect(rig.builtProfileIDs == [work.id, Profile.original().id])
    }
}
