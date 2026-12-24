// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: MIT

import AppKit
import Foundation
import GRDB
import SwiftUI
import Testing
import WSurfCore

@testable import WSurf
@testable import WSurfVault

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

    private func content(
        model: CredentialSettingsModel, selection: CredentialSelection, route: PasswordsWindow.Route,
        list: CredentialListState = CredentialListState(), backupImport: VaultBackupImportRequest? = nil
    ) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack {
                    CredentialSettings(
                        model: model, list: list, selection: selection, showsHeader: false, passwordsRoute: route,
                        initialBackupImport: backupImport
                    )
                }
                .environment(\.settingsScrollProxy, proxy)
            }
        }
    }

    @Test func aStaleSyncReviewCannotResolveAnAccountWithTheSameIDInAnotherVault() async throws {
        try await VaultManagerFixture.with(vaults: [.unlocked, .unlocked]) { profile, _, vaults in
            let first = VaultFixtures.account(username: "first")
            let second = VaultFixtures.account(id: first.id, username: "second")
            try await VaultManagerFixture.save([first], in: vaults[0])
            try await VaultManagerFixture.save([second], in: vaults[1])
            let model = CredentialSettingsModel(profile: profile)
            await model.load()
            let conflict = VaultSyncConflict(id: first.id, kind: .bothChanged, parts: [], local: first, incoming: second)
            let review = CredentialSyncReview(
                vaultID: vaults[0].vaultID, epoch: try #require(model.authorizationEpoch), conflicts: [conflict]
            )
            let unavailable = VaultSync(
                host: CredentialVaultSyncHost(profiles: { [profile] }), state: .init(), persist: { _ in }, excludedProfiles: []
            )

            model.syncReview = review
            await model.resolveSync([first.id], keepLocal: false, review: review, using: unavailable)
            #expect(model.error != nil, "the current review reached the disconnected sync engine")
            await model.select(vaultID: vaults[1].vaultID)
            #expect(model.selectedVaultID == vaults[1].vaultID && model.syncReview == nil)
            model.syncReview = review
            await model.resolveSync([first.id], keepLocal: false, review: review, using: unavailable)
            #expect(model.error == nil, "the stale review was refused before reaching the engine")
            #expect(try await vaults[1].manager.snapshot().accounts.first?.username == second.username)
        }
    }

    @Test func aRouteWaitsForBackupStagingAndItsImportReview() async throws {
        try await VaultManagerFixture.with(vaults: [.unlocked, .unlocked]) { profile, _, vaults in
            let original = vaults[0], destination = vaults[1]
            let target = VaultFixtures.account(username: "target")
            try await VaultManagerFixture.save([target], in: destination)
            let model = CredentialSettingsModel(profile: profile, exchange: CredentialExchangeCoordinator())
            let selection = CredentialSelection(), route = PasswordsWindow.Route()
            await model.load()
            try #require(model.isLoaded && model.selectedVaultID == original.vaultID)
            let source = try VaultBackupCodec.backup(
                of: [VaultFixtures.account(username: "from backup")], files: [:], vaultName: "Backup fixture", exportedAt: .now
            )
            let password = "fixture backup password"
            let encrypted = try await VaultBackupCodec.seal(VaultBackupCodec.encode(source.backup), password: password)
            let request = VaultBackupImportRequest(
                url: URL(fileURLWithPath: "/Fixture.wsurfvault"), container: encrypted, epoch: try #require(model.authorizationEpoch)
            )

            let window = NSWindow(contentRect: NSRect(origin: .zero, size: PasswordsWindow.defaultContentSize),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = NSHostingView(
                rootView: content(model: model, selection: selection, route: route, backupImport: request)
                    .environment(\.accessibilityEnabled, true)
            )
            window.orderBack(nil)
            try #require(await waitUntil { secureField(in: window.attachedSheet?.contentView) != nil })
            let sheet = try #require(window.attachedSheet)
            let field = try #require(secureField(in: sheet.contentView))

            let hold = try await OperationLock.acquire(in: profile.supportDirectory, mode: .exclusive)
            defer { hold.release() }
            route.request = .init(target: .init(profileID: profile.id, vaultID: destination.vaultID, credentialID: target.id))
            try #require(sheet.makeFirstResponder(field))
            let editor = try #require(field.currentEditor() as? NSTextView)
            editor.insertText(password, replacementRange: editor.selectedRange())
            try await press(String(localized: "Open Backup"), in: sheet)
            try #require(await waitUntil { window.attachedSheet == nil && model.isBusy })
            #expect(model.selectedVaultID == original.vaultID && model.pendingBackup != nil)
            #expect(model.importReview == nil && route.request != nil)

            hold.release()
            try #require(await waitUntil { model.importReview != nil && model.pendingBackup == nil && window.attachedSheet != nil })
            #expect(model.selectedVaultID == original.vaultID && route.request != nil)
            let reviewSheet = try #require(window.attachedSheet)
            try await press(String(localized: "Cancel"), in: reviewSheet)
            #expect(await waitUntil {
                window.attachedSheet == nil && model.selectedVaultID == destination.vaultID
                    && selection.cursor == target.id && selection.ownsKeyboard && route.request == nil
            })
        }
    }

    private func secureField(in view: NSView?) -> NSSecureTextField? {
        if let field = view as? NSSecureTextField {
            return field
        }
        return view?.subviews.lazy.compactMap { secureField(in: $0) }.first
    }

    private func press(_ title: String, in sheet: NSWindow) async throws {
        func button(in node: AnyObject) -> AnyObject? {
            if node.accessibilityRole?() == .button, [node.accessibilityTitle?(), node.accessibilityLabel?()].contains(title) {
                return node
            }
            return (node.accessibilityChildren?() ?? []).lazy.compactMap { button(in: $0 as AnyObject) }.first
        }
        let view = try #require(sheet.contentView)
        try #require(await waitUntil { button(in: view)?.isAccessibilityEnabled?() == true }, "Could not press \(title)")
        _ = button(in: view)?.accessibilityPerformPress?()
    }

    @Test func aFailClosedRouteRefreshDropsTheLoadedVaultAndItsReveals() async throws {
        try await VaultManagerFixture.with(vaults: [.unlocked]) { profile, _, vaults in
            let vault = vaults[0]
            let account = VaultFixtures.account(username: "cached")
            try await VaultManagerFixture.save([account], in: vault)
            let model = CredentialSettingsModel(profile: profile, verifyUser: { _ in })
            await model.load()
            try await model.revealPassword(accountID: account.id)
            try #require(model.isLoaded && model.revealedPassword?.accountID == account.id)

            let defaults = ProfileSettingsStore.defaults(for: profile)
            let witness = try #require(defaults.string(forKey: StoreAnchors.witnessKey))
            defaults.set(UUID().uuidString, forKey: StoreAnchors.witnessKey)
            defer { defaults.set(witness, forKey: StoreAnchors.witnessKey) }
            let store = try CredentialManager.store(for: profile)
            guard case .failClosed(let closed) = await store.openState() else {
                Issue.record("The fixture's foreign witness did not close the store")
                return
            }

            #expect(await !model.refreshForPasswordRoute { true })
            #expect(model.failClosed == closed && model.manager == nil)
            #expect(!model.isLoaded && model.summaries.isEmpty && model.revealedPassword == nil)
        }
    }

    enum IntegrityRead: CaseIterable { case routeRefresh, openRow }

    @Test(arguments: IntegrityRead.allCases)
    func anIntegrityFailureDropsTheLoadedVaultAndItsReveals(read: IntegrityRead) async throws {
        try await VaultManagerFixture.with(vaults: [.unlocked]) { profile, _, vaults in
            let vault = vaults[0]
            let account = VaultFixtures.account(username: "cached")
            let other = VaultFixtures.account(username: "other")
            try await VaultManagerFixture.save([account, other], in: vault)
            let model = CredentialSettingsModel(profile: profile, verifyUser: { _ in })
            let selection = CredentialSelection(), list = CredentialListState()
            list.bySite = true
            let window = hostVault(model, selection: selection, list: list)
            defer { window.close() }
            try #require(await waitUntil {
                model.isLoaded && list.rowsByID.count == 2 && list.siteGroups?.first?.ids.count == 2 && selection.order.count == 2
            })
            // The list can publish its rows before SwiftUI attaches its keyboard host to the window.
            func keyboardHost(in view: NSView) -> CredentialListKeyCatcher.CatcherView? {
                if let host = view as? CredentialListKeyCatcher.CatcherView {
                    return host
                }
                return view.subviews.lazy.compactMap { keyboardHost(in: $0) }.first
            }
            let content = try #require(window.contentView)
            try #require(await waitUntil {
                content.layoutSubtreeIfNeeded()
                return keyboardHost(in: content)?.window === window
            })
            let catcher = try #require(keyboardHost(in: content))
            selection.takeKeyboard(cursor: other.id)
            try #require(await waitUntil { window.firstResponder === catcher })
            let epoch = try #require(model.authorizationEpoch)
            try await model.revealPassword(accountID: account.id)
            try #require(model.revealedPassword?.accountID == account.id)

            let store = try CredentialManager.store(for: profile)
            let pool = try await store.openPool()
            try await pool.write { [vaultID = vault.vaultID, id = account.id] in
                try StoreTables.deleteRecord($0, vaultID: vaultID, recordID: id)
            }
            try pool.close()

            let integrityError = CredentialStoreError.integrityFailure(vaultOrdinal: 1)
            try await #require(throws: integrityError) { try await vault.manager.snapshot() }
            switch read {
            case .routeRefresh:
                #expect(await !model.refreshForPasswordRoute { true })
            case .openRow:
                let enter = try #require(NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                    context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
                ))
                catcher.keyDown(with: enter)
            }
            let message = try #require(CredentialSettingsModel.message(for: integrityError))
            try #require(await waitUntil { model.error == message })
            #expect(model.authorizationEpoch == epoch && model.selectedVaultID == vault.vaultID)
            #expect(!model.isLoaded && model.summaries.isEmpty && model.revealedPassword == nil)
            #expect(model.draft == nil)
            #expect(await waitUntil { list.counts == nil && selection.order.isEmpty })
            #expect(list.bySite && list.rowsByID.isEmpty && list.siteGroups == nil && list.counts == nil)
            #expect(selection.order.isEmpty && selection.cursor == nil && !selection.ownsKeyboard)
            #expect(selection.builtRowCount == 0)
            #expect(model.presentation == .locked && !model.isBusy && model.error == message)
            let narrowings = list.narrowCount
            list.query = "cached"
            #expect(list.rows(of: model.summaries).isEmpty && list.narrowCount == narrowings, "the dropped session cannot be searched")
        }
    }

    private func hostVault(
        _ model: CredentialSettingsModel, selection: CredentialSelection, list: CredentialListState = CredentialListState()
    ) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: PasswordsWindow.defaultContentSize),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: content(model: model, selection: selection, route: .init(), list: list)
            .environment(\.accessibilityEnabled, true))
        window.orderBack(nil)
        return window
    }

    @Test(arguments: [false, true])
    func aPasswordReadCannotRevealAfterAnOrdinaryCursorMove(keyboard: Bool) async throws {
        try await VaultManagerFixture.with(vaults: [.unlocked]) { profile, _, vaults in
            let first = VaultFixtures.account(username: "first")
            let other = VaultFixtures.account(username: "other")
            try await VaultManagerFixture.save([first, other], in: vaults[0])
            let model = CredentialSettingsModel(profile: profile, verifyUser: { _ in })
            let selection = CredentialSelection()
            let audit = VaultReadAudit()
            CredentialManager.readAuditsForTesting[profile.id] = audit
            defer { CredentialManager.readAuditsForTesting[profile.id] = nil }
            let window = hostVault(model, selection: selection)
            defer { window.close() }
            // Let the list load and start its merge scan before counting the reveal's snapshot read.
            try #require(await waitUntil { model.isLoaded && selection.order.count == 2 && audit.reads.count >= 2 })
            selection.click(first.id)

            let hold = try await OperationLock.acquire(in: profile.supportDirectory, mode: .exclusive)
            let readsBeforeReveal = audit.reads.count
            let reveal = Task { try await model.revealPassword(accountID: first.id) }
            defer { reveal.cancel(); hold.release() }
            try #require(await waitUntil { audit.reads.count > readsBeforeReveal && audit.reads.last == .snapshot })
            if keyboard {
                selection.moveCursor(by: selection.order.first == first.id ? 1 : -1, extending: false)
            } else {
                selection.click(other.id)
            }
            try #require(selection.cursor == other.id)
            hold.release()
            try await reveal.value
            let didReveal = model.revealedPassword != nil
            #expect(!didReveal)
        }
    }

    @Test func aPasswordRevealCannotFinishAfterRoutingToAnotherRow() async throws {
        try await VaultManagerFixture.with(vaults: [.unlocked]) { profile, _, vaults in
            let vault = vaults[0]
            let first = VaultFixtures.account(username: "first")
            let target = VaultFixtures.account(username: "target")
            try await VaultManagerFixture.save([first, target], in: vault)
            var prompt: CheckedContinuation<Void, Never>?
            let model = CredentialSettingsModel(profile: profile, verifyUser: { _ in
                await withCheckedContinuation { prompt = $0 }
            })
            let selection = CredentialSelection(), route = PasswordsWindow.Route()
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: PasswordsWindow.defaultContentSize),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = NSHostingView(rootView: content(model: model, selection: selection, route: route))
            window.orderBack(nil)
            try #require(await waitUntil { model.isLoaded })
            let epoch = try #require(model.authorizationEpoch)

            let reveal = Task { try await model.revealPassword(accountID: first.id) }
            defer {
                reveal.cancel()
                prompt?.resume()
            }
            try #require(await waitUntil { prompt != nil })
            route.request = .init(target: .init(profileID: profile.id, vaultID: vault.vaultID, credentialID: target.id))
            try #require(await waitUntil { selection.cursor == target.id && route.request == nil })
            #expect(model.authorizationEpoch == epoch)
            prompt?.resume()
            prompt = nil
            try await reveal.value
            let didReveal = model.revealedPassword != nil
            #expect(!didReveal)
        }
    }

    @Test func aRouteWithinTheOpenVaultPreservesUndoAndRedo() async throws {
        try await VaultManagerFixture.with(vaults: [.unlocked]) { profile, _, vaults in
            let vault = vaults[0]
            let target = VaultFixtures.account(username: "target")
            let undone = VaultFixtures.account(username: "undo")
            let redone = VaultFixtures.account(username: "redo")
            try await VaultManagerFixture.save([target, undone, redone], in: vault)
            let model = CredentialSettingsModel(profile: profile, verifyUser: { _ in })
            let selection = CredentialSelection(), route = PasswordsWindow.Route(), list = CredentialListState()
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: PasswordsWindow.defaultContentSize),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = NSHostingView(rootView: content(model: model, selection: selection, route: route, list: list))
            window.orderBack(nil)
            try #require(await waitUntil { model.isLoaded })
            try await model.moveToTrash(ids: [undone.id])
            try await model.moveToTrash(ids: [redone.id])
            await model.undo()
            try #require(model.canUndo && model.canRedo)
            try await model.revealPassword(accountID: redone.id)
            try #require(model.revealedPassword?.accountID == redone.id)
            list.query = "target"
            try #require(await waitUntil { selection.order == [target.id] })

            route.request = .init(target: .init(profileID: profile.id, vaultID: vault.vaultID, credentialID: target.id))
            try #require(await waitUntil { selection.cursor == target.id })
            #expect(model.canUndo && model.canRedo)
            #expect(list.query.isEmpty && selection.order.contains(redone.id))
            #expect(model.revealedPassword == nil)
            await model.redo()
            #expect(!model.summaries.contains { $0.id == redone.id })
            await model.undo()
            await model.undo()
            #expect(Set(model.summaries.map(\.id)) == [target.id, undone.id, redone.id])
            window.contentView = nil
        }
    }

    @Test func aCancelledRouteDoesNotReplayWhenPasswordsRebindsItsProfile() async throws {
        let catalog = PasswordsWindowRig()
        defer { catalog.tearDown() }
        let profile = catalog.catalog.add(name: "With vaults")
        let fixture = try await VaultManagerFixture.make(profile: profile, vaults: [.unlocked, .locked])
        do {
            try await cancelRouteAndRebind(profile, vaults: fixture.vaults, profiles: catalog.selection)
        } catch {
            await VaultManagerFixture.cleanup(profile)
            throw error
        }
        await VaultManagerFixture.cleanup(profile)
    }

    private func cancelRouteAndRebind(_ profile: Profile, vaults: [FixtureVault], profiles: ProfileStore) async throws {
        let first = vaults[0], locked = vaults[1]
        var route: PasswordsWindow.Route?
        var boundModel: CredentialSettingsModel?
        let controller = PasswordsWindow(profiles: { profiles }, autosaveName: nil) { shown in
            guard shown.id == profile.id, let route else {
                let controller = NSViewController()
                controller.view = NSView(frame: NSRect(origin: .zero, size: PasswordsWindow.defaultContentSize))
                return controller
            }
            let model = CredentialSettingsModel(profile: shown)
            boundModel = model
            return NSHostingController(rootView: content(model: model, selection: CredentialSelection(), route: route))
        }
        defer { controller.window?.close() }
        route = controller.route
        profiles.markCurrent(profile)
        controller.show(target: .init(profileID: profile.id, vaultID: locked.vaultID, credentialID: UUID()))
        let firstBinding = try #require(boundModel)
        try #require(await waitUntil { firstBinding.selectedVaultID == locked.vaultID && !firstBinding.isUnlocked })
        // The picker cancels the queued route before asking the model to load its selection.
        try #require(controller.route.cancelForManualVaultSelection(first.vaultID, in: profile.id))
        await firstBinding.select(vaultID: first.vaultID)
        try #require(await waitUntil { firstBinding.selectedVaultID == first.vaultID && firstBinding.isLoaded })
        #expect(controller.route.request == nil)

        profiles.markCurrent(.original())
        controller.show()
        #expect(controller.boundProfileID == Profile.originalID)
        profiles.markCurrent(profile)
        controller.show()
        let secondBinding = try #require(boundModel)
        #expect(secondBinding !== firstBinding)
        try #require(await waitUntil { !secondBinding.isOpening && secondBinding.selectedVaultID != nil })
        #expect(controller.route.request == nil)
        #expect(secondBinding.selectedVaultID == first.vaultID)
    }

    enum PendingSheet: CaseIterable {
        case none, editor, importReview, syncReview, vaultDeletion, lockedDestination, unlockDestination, newInCurrentVault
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
            window.contentView = NSHostingView(rootView: content(model: model, selection: selection, route: route))
            window.orderBack(nil)
            try #require(await waitUntil { model.isLoaded && model.selectedVaultID == vaults[0].vaultID })
            switch pending {
            case .none:
                break
            case .editor, .lockedDestination, .unlockDestination, .newInCurrentVault:
                try await model.beginEditing(accountID: first.id)
                model.draft?.displayName = "Unsaved name"
                if pending == .newInCurrentVault {
                    try #require(await waitUntil { window.attachedSheet != nil })
                }
            case .syncReview:
                let conflict = VaultSyncConflict(id: first.id, kind: .bothChanged, parts: [], local: first, incoming: wanted)
                model.syncReview = .init(vaultID: vaults[0].vaultID, epoch: try #require(model.authorizationEpoch), conflicts: [conflict])
            case .vaultDeletion:
                await model.requestVaultDeletion()
                try #require(model.pendingVaultDeletion?.vaultID == vaults[0].vaultID)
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
                } else if pending == .syncReview {
                    #expect(model.syncReview != nil)
                    model.closeSyncReview()
                } else if pending == .vaultDeletion {
                    #expect(model.pendingVaultDeletion?.vaultID == vaults[0].vaultID)
                    model.cancelVaultDeletion()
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
                #expect(await waitUntil {
                    window.attachedSheet == nil && model.selectedVaultID == destination.vaultID
                        && selection.cursor == target.id && selection.ownsKeyboard && route.request == nil
                })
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
