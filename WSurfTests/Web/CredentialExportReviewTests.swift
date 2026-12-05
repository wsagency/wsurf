// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import AppKit
import AuthenticationServices
import Foundation
import Synchronization
import Testing

@testable import WSurf
@testable import WSurfVault

/// What the export sheet does with a selection after the vault moved under it: it names what changed or vanished, keeps what is
/// still valid, and the retry sends exactly the reconciled selection.
@MainActor
struct CredentialExportReviewTests {
    private let base = CredentialExchangeCoordinatorTests()

    private func account(_ name: String, password: String? = "pw") -> CredentialAccount {
        var account = base.account(username: name, password: password)
        account.displayName = name
        return account
    }

    private func choose(_ account: CredentialAccount, password: Bool = true) -> [UUID: CredentialExportSelection] {
        [account.id: CredentialExportSelection(accountID: account.id, password: password, passkeyIDs: [], totp: false)]
    }

    /// The comparison the sheet makes when the page cannot vouch for stamps: summaries alone.
    private func summaryOnly(
        selection: [UUID: CredentialExportSelection], shown: [CredentialSummary], fresh: [CredentialSummary]
    ) -> CredentialExportReview {
        CredentialExportReview.reconcile(
            selection: selection, shown: shown, fresh: fresh, shownStamps: [:], freshStamps: nil
        )
    }

    @Test func anUnchangedVaultKeepsTheSelectionAndReportsNothing() {
        let kept = account("kept")
        let shown = [CredentialSummary(kept)]
        let review = summaryOnly(selection: choose(kept), shown: shown, fresh: shown)
        #expect(review.isEmpty && review.selection[kept.id]?.password == true)
    }

    @Test func aDeletedSelectionIsNamedAndDroppedButAnUnselectedOneIsNotReported() {
        let gone = account("gone")
        let other = account("other")
        let review = summaryOnly(
            selection: choose(gone), shown: [CredentialSummary(gone), CredentialSummary(other)], fresh: []
        )
        #expect(review.deleted == ["gone"] && review.changed.isEmpty && review.selection.isEmpty)
    }

    @Test func aRenamedSelectionKeepsItsPartsAndIsNamedAsItIsNow() {
        let before = account("before")
        var after = before
        after.displayName = "after"
        let review = summaryOnly(
            selection: choose(before), shown: [CredentialSummary(before)], fresh: [CredentialSummary(after)]
        )
        #expect(review.changed == ["after"] && review.deleted.isEmpty && review.selection[before.id]?.password == true)
    }

    @Test func aPartThatNoLongerExistsIsDroppedAndTheCredentialIsNamed() {
        let before = account("login")
        var after = before
        after.password = nil
        after.username = ""
        let review = summaryOnly(
            selection: choose(before), shown: [CredentialSummary(before)], fresh: [CredentialSummary(after)]
        )
        #expect(review.changed == ["login"] && review.selection.isEmpty)
    }

    @Test func aSelectedNotesPartThatNoLongerExistsIsDroppedAndTheCredentialIsNamed() {
        var before = account("memo")
        before.notes = [CredentialNote(text: "kept", field: nil)]
        var after = before
        after.notes = nil
        let selection = [before.id: CredentialExportSelection(accountID: before.id, password: true, passkeyIDs: [], totp: false, notes: true)]
        let review = summaryOnly(selection: selection, shown: [CredentialSummary(before)], fresh: [CredentialSummary(after)])

        #expect(review.changed == ["memo"])
        #expect(review.selection[before.id]?.password == true && review.selection[before.id]?.notes == false)

        // Notes alone are a selection; without them nothing is left to send.
        let onlyNotes = [before.id: CredentialExportSelection(accountID: before.id, password: false, passkeyIDs: [], totp: false, notes: true)]
        #expect(onlyNotes[before.id]?.hasParts == true)
        let gone = summaryOnly(selection: onlyNotes, shown: [CredentialSummary(before)], fresh: [CredentialSummary(after)])
        #expect(gone.selection.isEmpty && gone.changed == ["memo"])
    }

    @Test func theRetryOfAReconciledSelectionSendsOnlyWhatSurvived() async throws {
        try await base.withFixture { f in
            let gone = account("gone")
            let renamed = account("renamed")
            try await f.seed([gone, renamed])
            let model = CredentialSettingsModel(profile: f.profile, exchange: f.coordinator, manager: f.manager, verifyUser: { _ in })
            await model.load()
            let epoch = try #require(f.manager.authorizationEpoch)
            let shown = model.summaries
            let shownStamps = try #require(model.exportStamps)
            let sends = Mutex(0)
            f.coordinator.requestSystemExport = { _ in
                CredentialExchangeCoordinator.SystemExport(format: .v1, send: { _ in sends.withLock { $0 += 1 } })
            }
            let selection = choose(gone).merging(choose(renamed)) { first, _ in first }

            // Another writer deletes one chosen credential and renames the other.
            var accounts = try await f.stored().accounts.filter { $0.id != gone.id }
            accounts[accounts.firstIndex { $0.id == renamed.id }!].displayName = "renamed elsewhere"
            _ = try await f.manager.commit(accounts, expectedRevision: model.revision, authorizedEpoch: epoch)

            let refused = await model.exportCredentials(selection: Array(selection.values), epoch: epoch, in: NSWindow())
            #expect(refused == nil && sends.withLock { $0 } == 0)
            #expect(model.transferMessage?.kind == .exportSelectionChanged)

            let review = CredentialExportReview.reconcile(
                selection: selection, shown: shown, fresh: model.summaries,
                shownStamps: shownStamps, freshStamps: model.exportStamps
            )
            #expect(review.deleted == ["gone"] && review.changed == ["renamed elsewhere"])
            #expect(Set(review.selection.keys) == [renamed.id])

            let retry = await model.exportCredentials(selection: Array(review.selection.values), epoch: epoch, in: NSWindow())
            #expect(retry == .transferred && sends.withLock { $0 } == 1)
        }
    }

    /// A password, TOTP seed or passkey key changed elsewhere moves no summary, but it moves the account's stamp.
    @Test func aSecretOnlyChangeIsNamedAndNothingIsSentUntilTheUserClicksAgain() async throws {
        try await base.withFixture { f in
            let login = account("login", password: "before")
            try await f.seed([login])
            let model = CredentialSettingsModel(profile: f.profile, exchange: f.coordinator, manager: f.manager, verifyUser: { _ in })
            await model.load()
            let epoch = try #require(f.manager.authorizationEpoch)
            let shown = model.summaries
            let shownStamps = try #require(model.exportStamps)
            let sends = Mutex(0)
            f.coordinator.requestSystemExport = { _ in
                CredentialExchangeCoordinator.SystemExport(format: .v1, send: { _ in sends.withLock { $0 += 1 } })
            }
            let selection = choose(login)

            var accounts = try await f.stored().accounts
            accounts[0].password = "after"
            _ = try await f.manager.commit(accounts, expectedRevision: model.revision, authorizedEpoch: epoch)

            let refused = await model.exportCredentials(selection: Array(selection.values), epoch: epoch, in: NSWindow())
            #expect(refused == nil && sends.withLock { $0 } == 0)
            #expect(model.transferMessage?.kind == .exportSelectionChanged)
            #expect(model.summaries == shown)
            #expect(model.exportStamps != shownStamps)

            #expect(summaryOnly(selection: selection, shown: shown, fresh: model.summaries).isEmpty)
            let review = CredentialExportReview.reconcile(
                selection: selection, shown: shown, fresh: model.summaries,
                shownStamps: shownStamps, freshStamps: model.exportStamps
            )
            #expect(review.changed == ["login"] && review.deleted.isEmpty && review.selection[login.id]?.password == true)
            #expect(sends.withLock { $0 } == 0)

            let retry = await model.exportCredentials(selection: Array(review.selection.values), epoch: epoch, in: NSWindow())
            #expect(retry == .transferred && sends.withLock { $0 } == 1)
        }
    }

    @Test func aChangeToAnUnselectedAccountIsNotReportedAndStampsAfterThisPagesOwnWriteAreUnknown() async throws {
        try await base.withFixture { f in
            let chosen = account("chosen", password: "one")
            let other = account("other", password: "two")
            try await f.seed([chosen, other])
            let model = CredentialSettingsModel(profile: f.profile, exchange: f.coordinator, manager: f.manager, verifyUser: { _ in })
            await model.load()
            let epoch = try #require(f.manager.authorizationEpoch)
            let shown = model.summaries
            let shownStamps = try #require(model.exportStamps)

            var accounts = try await f.stored().accounts
            accounts[accounts.firstIndex { $0.id == other.id }!].password = "changed"
            _ = try await f.manager.commit(accounts, expectedRevision: model.revision, authorizedEpoch: epoch)
            await model.load()
            let review = CredentialExportReview.reconcile(
                selection: choose(chosen), shown: shown, fresh: model.summaries,
                shownStamps: shownStamps, freshStamps: model.exportStamps
            )
            #expect(review.isEmpty && review.selection[chosen.id]?.password == true)

            var edited = accounts[accounts.firstIndex { $0.id == chosen.id }!]
            edited.displayName = "edited here"
            _ = try await model.save(edited, expectedRevision: model.revision)
            #expect(model.exportStamps == nil)
        }
    }

    // MARK: A credential as one unit

    /// A login with two passkeys, a verification code and notes: four kinds of part.
    private func whole(_ name: String) throws -> CredentialAccount {
        var whole = account(name)
        whole.passkeys = [
            try VaultFixtures.passkey(credentialID: Data(repeating: 1, count: 32)),
            try VaultFixtures.passkey(credentialID: Data(repeating: 2, count: 32)),
        ]
        whole.totp = VaultFixtures.totp()
        whole.notes = [CredentialNote(text: "note", field: nil)]
        return whole
    }

    @Test func selectingAnItemSelectsEveryPart() throws {
        let item = try whole("item")
        let summary = CredentialSummary(item)
        let selection = CredentialExportSelection(allOf: summary)
        #expect(selection.password && selection.totp && selection.notes)
        #expect(selection.passkeyIDs == Set(item.passkeys.map(\.id)))
        #expect(selection.parts(of: summary).selected == 5 && selection.parts(of: summary).offered == 5)

        // A mixed state counts only what is on; a CSV file offers a login and its notes.
        var some = selection
        some.totp = false
        some.passkeyIDs.removeFirst()
        #expect(some.parts(of: summary) == (3, 5))
        let csv = CredentialExportSelection(allOf: summary, csv: true)
        #expect(csv.password && csv.notes && !csv.totp && csv.passkeyIDs.isEmpty)
        #expect(csv.parts(of: summary, csv: true) == (2, 2))
        // A part the credential no longer has is not counted.
        let stale = CredentialExportSelection(accountID: summary.id, password: false, passkeyIDs: [UUID()], totp: false)
        #expect(stale.parts(of: summary) == (0, 5))
    }

    @Test func selectAllSelectsEveryPartOfEveryItem() throws {
        let items = [try whole("one"), account("two"), try whole("three")]
        let summaries = items.map(CredentialSummary.init)
        let all = CredentialExportSelection.setting(true, for: summaries, in: [:])
        #expect(all.count == 3)
        for summary in summaries {
            let selection = try #require(all[summary.id])
            #expect(selection.parts(of: summary).selected == selection.parts(of: summary).offered)
            #expect(selection.hasParts)
        }

        // Select None clears only what it is given, so a search can narrow it.
        let narrowed = CredentialExportSelection.setting(false, for: [summaries[0]], in: all)
        #expect(narrowed.keys.contains(summaries[0].id) == false && narrowed.count == 2)
        #expect(CredentialExportSelection.setting(false, for: summaries, in: all).isEmpty)
    }

    // MARK: Cards and other items

    @Test func aCredentialsItemsAreOnePartTheSheetNamesByKind() throws {
        var login = account("login")
        login.secureItems = [SecureItemFixtures.wifi(), SecureItemFixtures.card()]
        let onlyItems = SecureItemFixtures.account([SecureItemFixtures.address()], name: "home")
        let summaries = [CredentialSummary(login), CredentialSummary(onlyItems)]

        let selection = CredentialExportSelection(allOf: summaries[0])
        #expect(selection.password && selection.secureItems && selection.parts(of: summaries[0]) == (2, 2))
        let alone = CredentialExportSelection(allOf: summaries[1])
        #expect(alone.secureItems && alone.hasParts && !alone.password, "a credential of items only can be exported")
        let csv = CredentialExportSelection(allOf: summaries[0], csv: true)
        #expect(!csv.secureItems && csv.parts(of: summaries[0], csv: true) == (1, 1), "a CSV file holds no items")

        // What the sheet lists follows the selection, kind by kind in a fixed order, and only a card or a document needs Touch ID.
        let both = CredentialExportSelection.setting(true, for: summaries, in: [:])
        #expect(CredentialExportSelection.itemKinds(both, in: summaries) == [.creditCard, .address, .wifi])
        let home = CredentialExportSelection.setting(true, for: [summaries[1]], in: [:])
        #expect(CredentialExportSelection.itemKinds(home, in: summaries) == [.address])
        #expect(CredentialExportSelection.sendsSensitiveItems(Array(both.values), in: summaries))
        #expect(!CredentialExportSelection.sendsSensitiveItems(Array(home.values), in: summaries))
        var loginWithoutItems = selection
        loginWithoutItems.secureItems = false
        #expect(!CredentialExportSelection.sendsSensitiveItems([loginWithoutItems], in: summaries))
        #expect(CredentialExportSelection.itemKinds([login.id: loginWithoutItems], in: summaries).isEmpty)

        // Items that are gone leave the selection, and the credential is named.
        var emptied = login
        emptied.secureItems = nil
        let review = summaryOnly(selection: both, shown: summaries, fresh: [CredentialSummary(emptied), summaries[1]])
        #expect(review.changed == ["login"] && review.selection[login.id]?.secureItems == false)
        #expect(review.selection[login.id]?.password == true && review.selection[onlyItems.id]?.secureItems == true)
    }

    @Test func exportingACardOrADocumentAsksForTouchIDBeforeTheSystemSheetAndOtherItemsDoNot() async throws {
        try await base.withFixture { f in
            let card = SecureItemFixtures.account([SecureItemFixtures.card()], name: "card")
            let wifi = SecureItemFixtures.account([SecureItemFixtures.wifi()], name: "wifi")
            try await f.seed([card, wifi])
            let prompts = Mutex(0)
            let refuses = Mutex(true)
            let model = CredentialSettingsModel(profile: f.profile, exchange: f.coordinator, manager: f.manager, verifyUser: { _ in
                prompts.withLock { $0 += 1 }
                if refuses.withLock({ $0 }) {
                    throw WebsiteAuthenticatorError.notAllowed
                }
            })
            await model.load()
            let epoch = try #require(f.manager.authorizationEpoch)
            let requests = Mutex(0)
            let sends = Mutex(0)
            f.coordinator.requestSystemExport = { _ in
                requests.withLock { $0 += 1 }
                return CredentialExchangeCoordinator.SystemExport(format: .v1, send: { _ in sends.withLock { $0 += 1 } })
            }
            func items(_ account: CredentialAccount) -> [CredentialExportSelection] {
                [CredentialExportSelection(accountID: account.id, password: false, passkeyIDs: [], totp: false, secureItems: true)]
            }

            // A Wi-Fi network leaves under the vault unlock alone.
            let network = await model.exportCredentials(selection: items(wifi), epoch: epoch, in: NSWindow())
            #expect(network == .transferred && prompts.withLock { $0 } == 0 && sends.withLock { $0 } == 1)

            // A card: a refused Touch ID opens no system sheet and sends nothing.
            let refused = await model.exportCredentials(selection: items(card), epoch: epoch, in: NSWindow())
            #expect(refused == nil && prompts.withLock { $0 } == 1)
            #expect(requests.withLock { $0 } == 1 && sends.withLock { $0 } == 1)
            #expect(model.error != nil)

            refuses.withLock { $0 = false }
            let verified = await model.exportCredentials(selection: items(card), epoch: epoch, in: NSWindow())
            #expect(verified == .transferred && prompts.withLock { $0 } == 2 && sends.withLock { $0 } == 2)
        }
    }

    /// Stands in for Touch ID: records each reason, and refuses while `refuses` is set.
    @MainActor
    private final class Prompts {
        var reasons: [String] = []
        var refuses = true
    }

    private func promptingModel(_ f: CredentialExchangeCoordinatorTests.Fixture, _ prompts: Prompts) -> CredentialSettingsModel {
        CredentialSettingsModel(profile: f.profile, exchange: f.coordinator, manager: f.manager, verifyUser: { reason in
            prompts.reasons.append(reason)
            if prompts.refuses {
                throw WebsiteAuthenticatorError.notAllowed
            }
        })
    }

    @Test func exportingAPasswordOrACodeAsksOnceBeforeTheSystemSheetAndALoginWithoutOneDoesNot() async throws {
        try await base.withFixture { f in
            let login = account("login", password: "export-secret")
            let usernameOnly = account("username only", password: nil)
            var coded = account("coded", password: nil)
            coded.totp = TOTPGenerator(
                secret: Data("12345678901234567890".utf8), algorithm: .sha1, period: 30, digits: 8, issuer: "Example", userName: "ada"
            )
            var cardAndLogin = account("card and login", password: "card-export-secret")
            cardAndLogin.secureItems = [SecureItemFixtures.card()]
            try await f.seed([login, usernameOnly, coded, cardAndLogin])
            let prompts = Prompts()
            let model = promptingModel(f, prompts)
            await model.load()
            let epoch = try #require(f.manager.authorizationEpoch)
            let sends = Mutex(0)
            f.coordinator.requestSystemExport = { _ in
                CredentialExchangeCoordinator.SystemExport(format: .v1, send: { _ in sends.withLock { $0 += 1 } })
            }
            func export(_ selection: CredentialExportSelection) async -> CredentialExportOutcome? {
                await model.exportCredentials(selection: [selection], epoch: epoch, in: NSWindow())
            }

            // A login without a password sends no secret and asks for nothing.
            #expect(await export(CredentialExportSelection(accountID: usernameOnly.id, password: true, passkeyIDs: [], totp: false)) == .transferred)
            #expect(prompts.reasons.isEmpty && sends.withLock { $0 } == 1)

            // A refused prompt opens no system sheet and sends nothing.
            let withPassword = CredentialExportSelection(accountID: login.id, password: true, passkeyIDs: [], totp: false)
            #expect(await export(withPassword) == nil)
            #expect(sends.withLock { $0 } == 1)
            #expect(model.error == String(localized: "Authentication didn’t finish. Nothing was exported."))

            prompts.refuses = false
            #expect(await export(withPassword) == .transferred)
            #expect(await export(CredentialExportSelection(accountID: coded.id, password: false, passkeyIDs: [], totp: true)) == .transferred)
            // A card and a password ask once, together.
            let both = CredentialExportSelection(accountID: cardAndLogin.id, password: true, passkeyIDs: [], totp: false, secureItems: true)
            #expect(await export(both) == .transferred)
            let secrets = String(localized: "export saved passwords and verification codes")
            #expect(prompts.reasons == [secrets, secrets, secrets, String(localized: "export saved passwords, cards and documents")])
            #expect(sends.withLock { $0 } == 4)
        }
    }

    @Test func aCSVFileOfPasswordsAsksFirstAndARefusalWritesNoFile() async throws {
        try await base.withFixture { f in
            let login = account("csv login", password: "csv-secret")
            let usernameOnly = account("csv username", password: nil)
            try await f.seed([login, usernameOnly])
            let prompts = Prompts()
            let model = promptingModel(f, prompts)
            await model.load()
            let epoch = try #require(f.manager.authorizationEpoch)
            let directory = FileManager.default.temporaryDirectory.appending(path: "csv-privacy-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            func csv(_ account: CredentialAccount) -> [CredentialExportSelection] {
                [CredentialExportSelection(allOf: CredentialSummary(account), csv: true)]
            }

            // A login without a password asks for nothing, and makes no file: a CSV file holds passwords only.
            #expect(await model.exportCSV(selection: csv(usernameOnly), epoch: epoch, to: directory.appending(path: "usernames.csv")) == false)
            #expect(prompts.reasons.isEmpty)

            let file = directory.appending(path: "passwords.csv")
            #expect(await model.exportCSV(selection: csv(login), epoch: epoch, to: file) == false)
            #expect(!FileManager.default.fileExists(atPath: file.path))
            #expect(model.error == String(localized: "Authentication didn’t finish. Nothing was exported."))

            prompts.refuses = false
            #expect(await model.exportCSV(selection: csv(login), epoch: epoch, to: file))
            #expect(try String(contentsOf: file, encoding: .utf8).contains("csv-secret"))
            let reason = String(localized: "export saved passwords")
            #expect(prompts.reasons == [reason, reason])
        }
    }

    /// A passkey's private key leaving the vault asks like a password: once, before the system's sheet. A refusal opens no sheet, so
    /// nothing is read for the export and nothing is sent.
    @Test func exportingAPasskeyAsksOnceBeforeTheSystemSheet() async throws {
        try await base.withFixture { f in
            let passkey = try base.passkey(9)
            let holder = base.account(username: "", password: nil, passkeys: [passkey])
            try await f.seed([holder])
            let prompts = Prompts()
            let model = promptingModel(f, prompts)
            await model.load()
            let epoch = try #require(f.manager.authorizationEpoch)
            let requests = Mutex(0)
            let sends = Mutex(0)
            f.coordinator.requestSystemExport = { _ in
                requests.withLock { $0 += 1 }
                return CredentialExchangeCoordinator.SystemExport(format: .v1, send: { _ in sends.withLock { $0 += 1 } })
            }
            let onlyThePasskey = [CredentialExportSelection(accountID: holder.id, password: false, passkeyIDs: [passkey.id], totp: false)]
            let audit = VaultReadAudit()
            CredentialManager.readAuditsForTesting[f.profile.id] = audit
            defer { CredentialManager.readAuditsForTesting[f.profile.id] = nil }

            #expect(await model.exportCredentials(selection: onlyThePasskey, epoch: epoch, in: NSWindow()) == nil)
            #expect(requests.withLock { $0 } == 0 && sends.withLock { $0 } == 0, "a refusal opens no sheet")
            #expect(audit.reads.isEmpty, "a refusal reads nothing")
            #expect(model.error == String(localized: "Authentication didn’t finish. Nothing was exported."))

            prompts.refuses = false
            #expect(await model.exportCredentials(selection: onlyThePasskey, epoch: epoch, in: NSWindow()) == .transferred)
            let reason = String(localized: "export saved passkeys")
            #expect(prompts.reasons == [reason, reason])
            #expect(requests.withLock { $0 } == 1 && sends.withLock { $0 } == 1)
        }
    }

    /// The one prompt names what leaves. A passkey that the summaries the stamps vouch for no longer hold (it vanished since the
    /// stamp) is not asked for.
    @Test func theExportPromptNamesPasskeysOnlyWhileTheSummaryHoldsThem() throws {
        let passkey = try base.passkey(10)
        var holder = base.account(username: "ada", password: "passkey-holder-secret", passkeys: [passkey])
        holder.secureItems = [SecureItemFixtures.card()]
        func reason(password: Bool = false, passkeys: Set<UUID> = [], items: Bool = false, of account: CredentialAccount) -> String? {
            let chosen = CredentialExportSelection(accountID: holder.id, password: password, passkeyIDs: passkeys, totp: false, secureItems: items)
            return CredentialSettingsModel.exportReason([chosen], in: [CredentialSummary(account)])
        }
        let ids: Set<UUID> = [passkey.id]
        #expect(reason(passkeys: ids, of: holder) == String(localized: "export saved passkeys"))
        #expect(reason(password: true, passkeys: ids, of: holder) == String(localized: "export saved passkeys, passwords and verification codes"))
        #expect(reason(passkeys: ids, items: true, of: holder) == String(localized: "export saved passkeys, cards and documents"))
        #expect(
            reason(password: true, passkeys: ids, items: true, of: holder)
                == String(localized: "export saved passkeys, passwords, cards and documents")
        )

        var vanished = holder
        vanished.passkeys = []
        #expect(reason(passkeys: ids, of: vanished) == nil)
        #expect(reason(password: true, passkeys: ids, of: vanished) == String(localized: "export saved passwords and verification codes"))
    }

    // MARK: Exchange delta tracking & New & Updated selective export

    @Test func freshCredentialIsClassifiedNewWithoutExchangeBaseline() throws {
        var fresh = base.account(username: "fresh@example.test", password: "pw", passkeys: [try base.passkey(1)], totp: base.generator())
        fresh.notes = [CredentialNote(text: "note", field: nil)]
        fresh.secureItems = [SecureItemFixtures.card()]

        let delta = CredentialExchangeDelta(account: fresh)
        #expect(delta.login == .new)
        #expect(delta.totp == .new)
        #expect(delta.passkeys[fresh.passkeys[0].id] == .new)
        #expect(delta.notes == .new)
        #expect(delta.secureItems == .new)
        #expect(delta.hasNewOrUpdated)
        #expect(!delta.hasObservedExchange)
        #expect(delta.overallState == .new)

        let selected = CredentialExportSelection(newOrUpdatedOf: CredentialSummary(fresh))
        #expect(selected.password && selected.totp && selected.notes && selected.secureItems)
        #expect(selected.passkeyIDs == [fresh.passkeys[0].id])
    }

    @Test func importedBaselineAndSelectiveLocalEditsTrackOnlyChangedParts() async throws {
        try await base.withFixture { f in
            let passkey1 = try base.passkey(2)
            let passkey2 = try base.passkey(3)
            var imported = base.account(username: "imported", password: "initial-pw", passkeys: [passkey1], totp: base.generator())
            imported.notes = [CredentialNote(text: "kept note", field: nil)]
            imported.secureItems = [SecureItemFixtures.card()]
            try await f.seed([imported])

            let memoryKey = try await f.manager.importMemoryKey()
            imported.passwordBase = ExchangeBase(contentHash: try CredentialContent.hash(.password(imported)), itemID: Data([1]))
            imported.totpBase = ExchangeBase(contentHash: try CredentialContent.hash(.totp(imported)), itemID: Data([1]))
            imported.passkeys[0].base = ExchangeBase(contentHash: try CredentialContent.hash(.passkey(passkey1)), itemID: Data([2]))
            imported.secureItemsBase = ExchangeBase(contentHash: try CredentialContent.hash(.secureItems(imported)), itemID: Data([1]))
            imported.importTrace = ImportTrace(
                logins: [memoryKey.login(origin: CredentialExchangeCoordinatorTests.origin, username: imported.username)],
                password: memoryKey.password("initial-pw"),
                note: memoryKey.note("kept note")
            )

            let unchanged = CredentialExchangeDelta(account: imported, importMemoryKey: memoryKey)
            #expect(unchanged.login == .unchanged)
            #expect(unchanged.totp == .unchanged)
            #expect(unchanged.passkeys[passkey1.id] == .unchanged)
            #expect(unchanged.notes == .unchanged)
            #expect(unchanged.secureItems == .unchanged)
            #expect(!unchanged.hasNewOrUpdated)
            #expect(unchanged.hasObservedExchange)
            #expect(unchanged.overallState == .unchanged)
            #expect(!CredentialExportSelection(newOrUpdatedOf: CredentialSummary(imported, importMemoryKey: memoryKey)).hasParts)

            // Password change flags only login as updated.
            var passwordEdited = imported
            passwordEdited.password = "changed-pw"
            let pwSummary = CredentialSummary(passwordEdited, importMemoryKey: memoryKey)
            #expect(pwSummary.exchangeDelta.login == .updated)
            #expect(pwSummary.exchangeDelta.totp == .unchanged)
            #expect(pwSummary.exchangeDelta.overallState == .updated)
            let pwSelection = CredentialExportSelection(newOrUpdatedOf: pwSummary)
            #expect(pwSelection.password && !pwSelection.totp && pwSelection.passkeyIDs.isEmpty && !pwSelection.notes && !pwSelection.secureItems)

            // Adding a website origin flags login as updated via ImportTrace + ImportMemoryKey.
            var originEdited = imported
            originEdited.origins.append("https://second.example.test")
            let originSummary = CredentialSummary(originEdited, importMemoryKey: memoryKey)
            #expect(originSummary.exchangeDelta.login == .updated)
            #expect(CredentialExportSelection(newOrUpdatedOf: originSummary).password)

            // Adding a new passkey, editing notes and secure items flags only those parts.
            var multiEdited = imported
            multiEdited.passkeys.append(passkey2)
            multiEdited.notes = [CredentialNote(text: "updated note", field: nil)]
            multiEdited.secureItems = [SecureItemFixtures.card(number: "4111111111119999")]
            let multiSummary = CredentialSummary(multiEdited, importMemoryKey: memoryKey)
            #expect(multiSummary.exchangeDelta.login == .unchanged)
            #expect(multiSummary.exchangeDelta.totp == .unchanged)
            #expect(multiSummary.exchangeDelta.passkeys[passkey1.id] == .unchanged)
            #expect(multiSummary.exchangeDelta.passkeys[passkey2.id] == .new)
            #expect(multiSummary.exchangeDelta.notes == .updated)
            #expect(multiSummary.exchangeDelta.secureItems == .updated)
            let multiSelection = CredentialExportSelection(newOrUpdatedOf: multiSummary)
            #expect(!multiSelection.password && !multiSelection.totp && multiSelection.passkeyIDs == [passkey2.id])
            #expect(multiSelection.notes && multiSelection.secureItems)
        }
    }

    @Test func exportingNewAndUpdatedRecordsHandoffAndClearsDeltaCounts() async throws {
        try await base.withFixture { f in
            let unchanged = base.account(username: "unchanged", password: "same")
            var created = base.account(username: "created", password: "new-password")
            created.notes = [CredentialNote(text: "fresh note", field: nil)]
            created.secureItems = [SecureItemFixtures.card()]
            let edited = base.account(username: "edited", password: "old-password", totp: base.generator("totp-seed"))

            try await f.seed([unchanged, created, edited])
            let memoryKey = try await f.manager.importMemoryKey()
            let epoch = try #require(f.manager.authorizationEpoch)

            var baselineAccounts = try await f.stored().accounts
            let uIdx = baselineAccounts.firstIndex { $0.id == unchanged.id }!
            baselineAccounts[uIdx].passwordBase = ExchangeBase(
                contentHash: try CredentialContent.hash(.password(baselineAccounts[uIdx])), itemID: Data([1])
            )
            baselineAccounts[uIdx].importTrace = ImportTrace(
                logins: [memoryKey.login(origin: CredentialExchangeCoordinatorTests.origin, username: "unchanged")],
                password: memoryKey.password("same")
            )

            let eIdx = baselineAccounts.firstIndex { $0.id == edited.id }!
            var oldEdited = baselineAccounts[eIdx]
            oldEdited.password = "old-password"
            baselineAccounts[eIdx].passwordBase = ExchangeBase(contentHash: try CredentialContent.hash(.password(oldEdited)), itemID: Data([2]))
            baselineAccounts[eIdx].totpBase = ExchangeBase(
                contentHash: try CredentialContent.hash(.totp(baselineAccounts[eIdx])), itemID: Data([2])
            )
            baselineAccounts[eIdx].password = "new-password"
            _ = try await f.manager.commit(baselineAccounts, expectedRevision: try await f.stored().revision, authorizedEpoch: epoch)

            let model = CredentialSettingsModel(profile: f.profile, exchange: f.coordinator, manager: f.manager, verifyUser: { _ in })
            await model.load()
            #expect(model.hasExchangeBaseline)
            #expect(model.newExportCount == 1)
            #expect(model.updatedExportCount == 1)

            let selective = CredentialExportSelection.selectingNewOrUpdated(for: model.summaries, in: [:])
            #expect(Set(selective.keys) == [created.id, edited.id])
            #expect(selective[edited.id]?.password == true && selective[edited.id]?.totp == false)
            #expect(selective[created.id]?.notes == true && selective[created.id]?.secureItems == true)

            let exportedAccounts = Mutex<[ASImportableAccount]>([])
            f.coordinator.requestSystemExport = { _ in
                CredentialExchangeCoordinator.SystemExport(format: .v1, send: { data in
                    exportedAccounts.withLock { $0 += data.accounts }
                })
            }

            let outcome = await model.exportCredentials(selection: Array(selective.values), epoch: epoch, in: NSWindow())
            #expect(outcome == .transferred)
            #expect(exportedAccounts.withLock { $0.count } == 2)
            #expect(model.newExportCount == 0 && model.updatedExportCount == 0)
            #expect(model.hasExchangeBaseline)

            let stamped = try await f.stored().accounts.first { $0.id == created.id }!
            #expect(stamped.passwordEvents?.lastExportHandoffHash != nil)
            #expect(stamped.notesEvents?.lastExportHandoffHash != nil)
            #expect(stamped.secureItemsEvents?.lastExportHandoffHash != nil)
            #expect(stamped.metadataEvents?.lastExportHandoffHash != nil)

            // Editing only notes after export hand-off marks only notes as updated, not login or secure items.
            var noteOnly = stamped
            noteOnly.notes = [CredentialNote(text: "edited after export", field: nil)]
            _ = try await model.save(noteOnly, expectedRevision: model.revision)
            await model.load()
            let afterNoteEdit = CredentialExportSelection.selectingNewOrUpdated(for: model.summaries, in: [:])
            #expect(afterNoteEdit[created.id]?.password == false)
            #expect(afterNoteEdit[created.id]?.notes == true)
            #expect(afterNoteEdit[created.id]?.secureItems == false)

            // Adding a website after export hand-off marks the login updated again too.
            var modified = try await f.stored().accounts.first { $0.id == created.id }!
            modified.origins.append("https://added-after-export.example.test")
            _ = try await model.save(modified, expectedRevision: model.revision)
            await model.load()
            #expect(model.newExportCount == 0)
            #expect(model.updatedExportCount == 1)
            let afterOriginEdit = CredentialExportSelection.selectingNewOrUpdated(for: model.summaries, in: [:])
            #expect(Set(afterOriginEdit.keys) == [created.id])
            #expect(afterOriginEdit[created.id]?.password == true)
            #expect(afterOriginEdit[created.id]?.notes == true)
        }
    }
}
