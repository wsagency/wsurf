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

        var summary = CredentialSummary(fresh)
        summary.exchangeDelta = delta
        let selected = CredentialExportSelection(newOrUpdatedOf: summary)
        #expect(selected.password && selected.totp && selected.notes && selected.secureItems)
        #expect(selected.passkeyIDs == [fresh.passkeys[0].id])
    }

    @Test func applePasswordsImportWithNotesStaysUnchangedUntilLocallyEdited() async throws {
        try await base.withFixture { f in
            let passkey1 = try base.passkey(2)
            var cxfImported = base.account(username: "cxf@example.test", password: "initial-pw", passkeys: [passkey1], totp: base.generator())
            cxfImported.displayName = "Apple Item"
            cxfImported.exchangeAccountID = Data([9])
            cxfImported.exchangeItemID = Data([1])
            cxfImported.notes = [CredentialNote(text: "apple note", field: nil)]
            cxfImported.secureItems = [SecureItemFixtures.card()]
            cxfImported.passwordBase = ExchangeBase(contentHash: try CredentialContent.hash(.password(cxfImported)), itemID: Data([1]))
            cxfImported.totpBase = ExchangeBase(contentHash: try CredentialContent.hash(.totp(cxfImported)), itemID: Data([1]))
            cxfImported.notesBase = ExchangeBase(contentHash: try CredentialContent.hash(.note(cxfImported)), itemID: Data([1]))
            cxfImported.passkeys[0].base = ExchangeBase(contentHash: try CredentialContent.hash(.passkey(passkey1)), itemID: Data([2]))
            cxfImported.secureItemsBase = ExchangeBase(contentHash: try CredentialContent.hash(.secureItems(cxfImported)), itemID: Data([1]))

            var noteAddedSource = base.account(username: "addnote@example.test", password: "pw2")
            noteAddedSource.origins = ["https://addnote.example.test"]
            noteAddedSource.exchangeAccountID = Data([9])
            noteAddedSource.exchangeItemID = Data([3])
            noteAddedSource.passwordBase = ExchangeBase(contentHash: try CredentialContent.hash(.password(noteAddedSource)), itemID: Data([3]))

            var passkeyOnly = base.account(username: "", password: nil, passkeys: [try base.passkey(4)])
            passkeyOnly.displayName = "Passkey Site"
            passkeyOnly.origins = ["https://passkey.example.test"]
            passkeyOnly.exchangeAccountID = Data([9])
            passkeyOnly.exchangeItemID = Data([4])
            passkeyOnly.passkeys[0].base = ExchangeBase(contentHash: try CredentialContent.hash(.passkey(passkeyOnly.passkeys[0])), itemID: Data([4]))

            try await f.seed([cxfImported, noteAddedSource, passkeyOnly])
            let epoch = try #require(f.manager.authorizationEpoch)
            let model = CredentialSettingsModel(profile: f.profile, exchange: f.coordinator, manager: f.manager, verifyUser: { _ in })
            await model.load()

            // Untouched CXF-imported credentials (no ImportTrace) report all parts unchanged, including notes.
            #expect(model.hasExchangeBaseline)
            #expect(model.newExportCount == 0 && model.updatedExportCount == 0)
            let cxfSummary = try #require(model.summaries.first { $0.id == cxfImported.id })
            #expect(cxfSummary.exchangeDelta.login == .unchanged)
            #expect(cxfSummary.exchangeDelta.totp == .unchanged)
            #expect(cxfSummary.exchangeDelta.passkeys[passkey1.id] == .unchanged)
            #expect(cxfSummary.exchangeDelta.notes == .unchanged)
            #expect(cxfSummary.exchangeDelta.secureItems == .unchanged)
            #expect(cxfSummary.exchangeDelta.overallState == .unchanged)

            // Edit only password -> only login is updated; notes stay unchanged.
            var pwEdited = cxfImported
            pwEdited.password = "changed-pw"
            _ = try await model.save(pwEdited, expectedRevision: model.revision)
            await model.refreshExchangeDelta()
            let pwReport = try await f.manager.exchangeDeltaReport(expectedRevision: model.revision)
            let pwDelta = try #require(pwReport.deltas[cxfImported.id])
            #expect(pwDelta.login == .updated && pwDelta.notes == .unchanged && pwDelta.totp == .unchanged)

            // Export the new password ("changed-pw"), then revert to the imported password ("initial-pw"): handoff supersedes base!
            f.coordinator.requestSystemExport = { _ in
                CredentialExchangeCoordinator.SystemExport(format: .v1, send: { _ in })
            }
            let exported = await model.exportCredentials(
                selection: [CredentialExportSelection(accountID: cxfImported.id, password: true, passkeyIDs: [], totp: false)],
                epoch: epoch, in: NSWindow()
            )
            #expect(exported == .transferred)
            #expect(model.updatedExportCount == 0)

            var reverted = try await f.stored().accounts.first { $0.id == cxfImported.id }!
            reverted.password = "initial-pw"
            _ = try await model.save(reverted, expectedRevision: model.revision)
            await model.refreshExchangeDelta()
            let revertSummary = try #require(model.summaries.first { $0.id == cxfImported.id })
            #expect(revertSummary.exchangeDelta.login == .updated, "exported B supersedes stale import base A after reverting to A")

            // Adding a first note to a CXF item without notes marks only notes .new and overall .updated.
            var noteAdded = try await f.stored().accounts.first { $0.id == noteAddedSource.id }!
            noteAdded.notes = [CredentialNote(text: "brand new note", field: nil)]
            _ = try await model.save(noteAdded, expectedRevision: model.revision)
            await model.refreshExchangeDelta()
            let noteAddedSummary = try #require(model.summaries.first { $0.id == noteAddedSource.id })
            #expect(noteAddedSummary.exchangeDelta.login == .unchanged)
            #expect(noteAddedSummary.exchangeDelta.notes == .new)
            #expect(noteAddedSummary.exchangeDelta.overallState == .updated)
            let noteSelection = CredentialExportSelection(newOrUpdatedOf: noteAddedSummary)
            #expect(!noteSelection.password && noteSelection.notes)

            // Editing displayName on a passkey-only CXF item sets metadataUpdated and selects its passkey.
            var renamedPasskey = try await f.stored().accounts.first { $0.id == passkeyOnly.id }!
            renamedPasskey.displayName = "Renamed Passkey Site"
            _ = try await model.save(renamedPasskey, expectedRevision: model.revision)
            await model.refreshExchangeDelta()
            let passkeySummary = try #require(model.summaries.first { $0.id == passkeyOnly.id })
            #expect(passkeySummary.exchangeDelta.metadataUpdated)
            #expect(passkeySummary.exchangeDelta.overallState == .updated)
            #expect(CredentialExportSelection(newOrUpdatedOf: passkeySummary).passkeyIDs == [passkeyOnly.passkeys[0].id])
        }
    }

    @Test func realCXFImportRecordsNotesBaseAndHandlesSimultaneousAndSyncEdits() async throws {
        try await base.withFixture { f in
            var withNote = base.account(username: "with-note@example.test", password: "pw1")
            withNote.exchangeAccountID = Data([8])
            withNote.exchangeItemID = Data([11])
            withNote.notes = [CredentialNote(text: "apple memo", field: nil)]

            var withoutNote = base.account(username: "no-note@example.test", password: "pw2")
            withoutNote.origins = ["https://nonote.example.test"]
            withoutNote.exchangeAccountID = Data([8])
            withoutNote.exchangeItemID = Data([12])

            let payload = try CredentialExchangeCodec.export(
                StoreSnapshot(vaultID: UUID(), revision: 0, accounts: [withNote, withoutNote], blockedPasswordOrigins: [], stamps: [:]),
                selection: [
                    CredentialExportSelection(allOf: CredentialSummary(withNote)),
                    CredentialExportSelection(allOf: CredentialSummary(withoutNote)),
                ],
                format: .v1
            )
            try await f.seed([])
            try await f.stage(payload)
            _ = try await f.coordinator.commitImport(into: f.manager, owner: f.owner)

            let accounts = try await f.stored().accounts
            let storedWithNote = try #require(accounts.first { $0.username == "with-note@example.test" })
            let storedWithoutNote = try #require(accounts.first { $0.username == "no-note@example.test" })
            #expect(storedWithNote.notesBase?.contentHash == (try CredentialContent.hash(.note(storedWithNote))))
            #expect(storedWithNote.modifiedAt == nil)
            #expect(storedWithoutNote.notesBase == nil && storedWithoutNote.passwordBase != nil)

            let model = CredentialSettingsModel(profile: f.profile, exchange: f.coordinator, manager: f.manager, verifyUser: { _ in })
            await model.load()
            #expect(model.newExportCount == 0 && model.updatedExportCount == 0)

            // Add a note and edit the password in the same save on a CXF item without notes -> both login and notes are flagged.
            var combined = try await f.stored().accounts.first { $0.id == storedWithoutNote.id }!
            combined.password = "pw2-edited"
            combined.notes = [CredentialNote(text: "added together", field: nil)]
            _ = try await model.save(combined, expectedRevision: model.revision)
            await model.refreshExchangeDelta()
            let combinedSummary = try #require(model.summaries.first { $0.id == storedWithoutNote.id })
            #expect(combinedSummary.exchangeDelta.login == .updated)
            #expect(combinedSummary.exchangeDelta.notes == .new)
            let combinedSelection = CredentialExportSelection(newOrUpdatedOf: combinedSummary)
            #expect(combinedSelection.password && combinedSelection.notes)

            // Adding a first TOTP and card to a CXF item that already has notesBase leaves notes unchanged.
            var withExtras = try await f.stored().accounts.first { $0.id == storedWithNote.id }!
            withExtras.totp = base.generator()
            withExtras.secureItems = [SecureItemFixtures.card()]
            _ = try await model.save(withExtras, expectedRevision: model.revision)
            await model.refreshExchangeDelta()
            let extrasSummary = try #require(model.summaries.first { $0.id == storedWithNote.id })
            #expect(extrasSummary.exchangeDelta.totp == .new && extrasSummary.exchangeDelta.secureItems == .new)
            #expect(extrasSummary.exchangeDelta.notes == .unchanged)

            // A CXF re-import changing password leaves notesBase intact and keeps notes unchanged.
            var reimported = try await f.stored().accounts
            let wIdx = reimported.firstIndex { $0.id == storedWithNote.id }!
            reimported[wIdx].password = "pw1-from-apple"
            reimported[wIdx].passwordBase = ExchangeBase(
                contentHash: try CredentialContent.hash(.password(reimported[wIdx])),
                itemID: reimported[wIdx].exchangeItemID
            )
            let importReceipt = try await f.manager.commit(
                reimported,
                expectedRevision: model.revision,
                authorizedEpoch: try #require(f.manager.authorizationEpoch),
                cause: CredentialChangeCause.import
            )
            let importReport = try await f.manager.exchangeDeltaReport(expectedRevision: importReceipt.revision)
            #expect(importReport.deltas[storedWithNote.id]?.login == .unchanged)
            #expect(importReport.deltas[storedWithNote.id]?.notes == .unchanged)

            // Synced metadata changes from another Mac do not falsely flag local edits.
            var synced = try await f.stored().accounts
            let sIdx = synced.firstIndex { $0.id == storedWithNote.id }!
            synced[sIdx].displayName = "Synced Name"
            let syncReceipt = try await f.manager.commit(
                synced,
                expectedRevision: importReceipt.revision,
                authorizedEpoch: try #require(f.manager.authorizationEpoch),
                cause: CredentialChangeCause.sync
            )
            let syncReport = try await f.manager.exchangeDeltaReport(expectedRevision: syncReceipt.revision)
            #expect(syncReport.deltas[storedWithNote.id]?.login == .unchanged)
            #expect(syncReport.deltas[storedWithNote.id]?.metadataUpdated == false)
            #expect(syncReport.deltas[storedWithNote.id]?.notes == .unchanged)
        }
    }

    @Test func csvOnlyBaselineTracksLoginsNotesMergedTracesAndRemovedWebsites() async throws {
        try await base.withFixture { f in
            let secondOrigin = "https://alias.example.test"
            var csvAccount = base.account(username: "csv-user", password: "csv-password")
            csvAccount.origins.append(secondOrigin)
            csvAccount.notes = [CredentialNote(text: "csv note", field: nil)]

            var removableSiteAccount = base.account(username: "csv-multi", password: "csv-password-2")
            removableSiteAccount.origins.append(secondOrigin)

            try await f.seed([csvAccount, removableSiteAccount])

            let memoryKey = try await f.manager.importMemoryKey()
            let epoch = try #require(f.manager.authorizationEpoch)
            var stored = try await f.stored().accounts
            let cIdx = stored.firstIndex { $0.id == csvAccount.id }!
            stored[cIdx].importTrace = ImportTrace(
                logins: [memoryKey.login(origin: CredentialExchangeCoordinatorTests.origin, username: "csv-user")],
                password: memoryKey.password("csv-password"),
                note: memoryKey.note("csv note")
            )
            stored[cIdx].mergedFrom = [
                MergedItemLink(
                    accountID: UUID(),
                    exchangeAccountID: Data([1]),
                    exchangeItemID: Data([2]),
                    passwordBase: nil,
                    totpBase: nil
                ),
            ]
            stored[cIdx].mergedFrom?[0].trace = ImportTrace(
                logins: [memoryKey.login(origin: secondOrigin, username: "csv-user")]
            )

            let rIdx = stored.firstIndex { $0.id == removableSiteAccount.id }!
            stored[rIdx].importTrace = ImportTrace(
                logins: [
                    memoryKey.login(origin: CredentialExchangeCoordinatorTests.origin, username: "csv-multi"),
                    memoryKey.login(origin: secondOrigin, username: "csv-multi"),
                ],
                password: memoryKey.password("csv-password-2")
            )
            _ = try await f.manager.commit(stored, expectedRevision: try await f.stored().revision, authorizedEpoch: epoch)

            let model = CredentialSettingsModel(profile: f.profile, exchange: f.coordinator, manager: f.manager, verifyUser: { _ in })
            await model.load()
            #expect(model.hasExchangeBaseline)
            #expect(model.newExportCount == 0 && model.updatedExportCount == 0)

            let initial = try #require(model.summaries.first { $0.id == csvAccount.id })
            #expect(initial.exchangeDelta.login == .unchanged)
            #expect(initial.exchangeDelta.notes == .unchanged)

            // Editing only the note flags only notes updated while merged CSV login stays unchanged.
            var noteEdited = try await f.stored().accounts.first { $0.id == csvAccount.id }!
            noteEdited.notes = [CredentialNote(text: "edited csv note", field: nil)]
            _ = try await model.save(noteEdited, expectedRevision: model.revision)
            await model.refreshExchangeDelta()
            let afterNote = try #require(model.summaries.first { $0.id == csvAccount.id })
            #expect(afterNote.exchangeDelta.login == .unchanged)
            #expect(afterNote.exchangeDelta.notes == .updated)

            // Removing one website flags the CSV login updated.
            var removedSite = try await f.stored().accounts.first { $0.id == removableSiteAccount.id }!
            removedSite.origins = [CredentialExchangeCoordinatorTests.origin]
            _ = try await model.save(removedSite, expectedRevision: model.revision)
            await model.refreshExchangeDelta()
            let afterRemove = try #require(model.summaries.first { $0.id == removableSiteAccount.id })
            #expect(afterRemove.exchangeDelta.login == .updated)
        }
    }

    @Test func prePRHandOffFallbackDetectsOriginEditWithoutFlaggingUnrelatedNoteEdit() async throws {
        try await base.withFixture { f in
            var legacy = base.account(username: "legacy@example.test", password: "same")
            legacy.exchangeAccountID = Data([9])
            legacy.exchangeItemID = Data([10])
            legacy.notes = [CredentialNote(text: "initial note", field: nil)]
            let pwHash = try CredentialContent.hash(.password(legacy))
            legacy.passwordBase = ExchangeBase(contentHash: pwHash, itemID: Data([10]))
            legacy.passwordEvents = CredentialEvents(
                lastExportHandoffAt: Date().addingTimeInterval(-60),
                lastExportHandoffHash: pwHash
            )
            try await f.seed([legacy])

            let model = CredentialSettingsModel(profile: f.profile, exchange: f.coordinator, manager: f.manager, verifyUser: { _ in })
            await model.load()
            #expect(model.updatedExportCount == 0)

            // Editing only notes keeps login unchanged via pre-PR fallback (revision recordedAt >= modifiedAt).
            var noteOnly = try await f.stored().accounts[0]
            noteOnly.notes = [CredentialNote(text: "edited note", field: nil)]
            _ = try await model.save(noteOnly, expectedRevision: model.revision)
            await model.refreshExchangeDelta()
            let afterNote = try #require(model.summaries.first { $0.id == legacy.id })
            #expect(afterNote.exchangeDelta.login == .unchanged)
            #expect(afterNote.exchangeDelta.notes == .updated)

            // Editing origins adds a .metadata revision newer than handoffAt and marks login updated.
            var originEdited = try await f.stored().accounts[0]
            originEdited.origins.append("https://after-handoff.example.test")
            _ = try await model.save(originEdited, expectedRevision: model.revision)
            await model.refreshExchangeDelta()
            let afterOrigin = try #require(model.summaries.first { $0.id == legacy.id })
            #expect(afterOrigin.exchangeDelta.login == .updated)
        }
    }

    @Test func exportingNewAndUpdatedRecordsHandoffClearsDeltaCountsAndPreservesSession() async throws {
        try await base.withFixture { f in
            let unchanged = base.account(username: "unchanged", password: "same")
            var created = base.account(username: "created", password: "new-password")
            created.notes = [CredentialNote(text: "fresh note", field: nil)]
            created.secureItems = [SecureItemFixtures.card()]
            let edited = base.account(username: "edited", password: "old-password", totp: base.generator("totp-seed"))
            var doomed = base.account(username: "doomed", password: "pw")
            doomed.origins = ["https://doomed.example.test"]

            try await f.seed([unchanged, created, edited, doomed])
            let epoch = try #require(f.manager.authorizationEpoch)

            var baselineAccounts = try await f.stored().accounts
            let uIdx = baselineAccounts.firstIndex { $0.id == unchanged.id }!
            baselineAccounts[uIdx].passwordBase = ExchangeBase(
                contentHash: try CredentialContent.hash(.password(baselineAccounts[uIdx])), itemID: Data([1])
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
            try await model.moveToTrash(ids: [doomed.id])
            try await model.loadTrash()
            model.markForDeletion(entryIDs: [try #require(model.trashItems.first).id])
            #expect(model.markedCount == 1 && model.trashTotal == 0 && model.canUndo)

            await model.refreshExchangeDelta()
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
            // Session state (Trash, marked deletions, Undo stack) survives export hand-off without full reload and can still undo.
            #expect(model.markedCount == 1 && model.trashTotal == 0 && model.canUndo)
            await model.undo()
            #expect(model.markedCount == 0 && model.trashTotal == 1 && model.trashItems.count == 1 && model.canRedo)

            let stamped = try await f.stored().accounts.first { $0.id == created.id }!
            #expect(stamped.passwordEvents?.lastExportHandoffHash != nil)
            #expect(stamped.notesEvents?.lastExportHandoffHash != nil)
            #expect(stamped.secureItemsEvents?.lastExportHandoffHash != nil)
            #expect(stamped.metadataEvents?.lastExportHandoffHash != nil)

            // Editing only notes after export hand-off marks only notes as updated, not login or secure items.
            var noteOnly = stamped
            noteOnly.notes = [CredentialNote(text: "edited after export", field: nil)]
            _ = try await model.save(noteOnly, expectedRevision: model.revision)
            await model.refreshExchangeDelta()
            let afterNoteEdit = CredentialExportSelection.selectingNewOrUpdated(for: model.summaries, in: [:])
            #expect(afterNoteEdit[created.id]?.password == false)
            #expect(afterNoteEdit[created.id]?.notes == true)
            #expect(afterNoteEdit[created.id]?.secureItems == false)

            // Adding a website after export hand-off marks the login updated again too.
            var modified = try await f.stored().accounts.first { $0.id == created.id }!
            modified.origins.append("https://added-after-export.example.test")
            _ = try await model.save(modified, expectedRevision: model.revision)
            await model.refreshExchangeDelta()
            #expect(model.newExportCount == 0)
            #expect(model.updatedExportCount == 1)
            let afterOriginEdit = CredentialExportSelection.selectingNewOrUpdated(for: model.summaries, in: [:])
            #expect(Set(afterOriginEdit.keys) == [created.id])
            #expect(afterOriginEdit[created.id]?.password == true)
            #expect(afterOriginEdit[created.id]?.notes == true)
        }
    }
}
