// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import AppKit
import Foundation
import Testing
import WebKit

@testable import WSurf
@testable import WSurfVault

/// D5(a): no secret reaches autofill before the person picks a row. The dropdown's focus reads candidates or rows, never the whole vault
/// (the read audit, keyed by this test's own profile, counts every vault read); its pick reads that one credential's secret at the
/// revision the list was read at; a write or a lock in between delivers nothing. Real manager and store, synthetic data only. A failed
/// check never prints a secret: it compares to a Bool first. The lookup needs a key window and an active app to show its panel, as every
/// dropdown test notes, so it is read here from what it records on its request before that (`MessagesCodeRowTests`).
@MainActor
@Suite(.serialized, .boundedWebViews)
struct AutofillSecretsTests {
    static let shop = "https://shop.example"
    private static let password = "pw-SENTINEL-7f3c9a1e"
    private static let note = "note-SENTINEL-91d0c4"
    private static let street = "street-SENTINEL-3a9f61"
    private static let cardNumber = "4000056655665556"
    private static let cardCode = "8317"
    /// RFC 6238 appendix B's seed with an hour's period, so a code made before and after a fill is almost always the same one.
    private static let generator = TOTPGenerator(
        secret: Data("12345678901234567890".utf8), algorithm: .sha1, period: 3600, digits: 6, issuer: nil, userName: nil
    )

    @MainActor
    final class Rig {
        let tab: BrowserTab
        let page: BrowserPage
        let window: NSWindow
        let main: BrowserFrame

        init(context: BrowserProfileContext) {
            tab = BrowserTab(opensBlank: false, context: context)
            let configuration = interactiveWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            page = BrowserPage(webKit: WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400), configuration: configuration), context: context)
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = page
            AutofillSaveCoordinator.shared.install(in: page, session: tab.autofillSave)
            page.url = URL(string: AutofillSecretsTests.shop + "/login")
            page.hasOnlySecureContent = true
            main = BrowserFrame(
                id: "MAIN", documentID: "loader-main", url: URL(string: AutofillSecretsTests.shop + "/login")!, isMainFrame: true,
                securityOrigin: BrowserSecurityOrigin(protocol: "https", host: "shop.example", port: 0)
            )
        }

        /// A request for `kind`'s field, the page's current one, as a `select` from the page makes it.
        func request(_ kind: AutofillSaveKind, field: CredentialAutofillField = .password, receivingFrame: BrowserFrame? = nil) -> AutofillSuggestions.Request {
            let request = AutofillSuggestions.Request(
                page: page, context: page.context, frame: receivingFrame ?? main, token: UUID().uuidString, kind: kind,
                frameURL: receivingFrame?.request.url ?? URL(string: AutofillSecretsTests.shop + "/login")!, topURL: URL(string: AutofillSecretsTests.shop + "/login")!,
                world: PasswordAutofill.world, bridge: "__wsurfPasswords", documentID: UUID().uuidString, formID: "1", fieldID: "2",
                field: field, enteredUsername: nil, typeToSearch: false, isWebAuthnField: false
            )
            AutofillSuggestions.shared.requests[ObjectIdentifier(page)] = request
            return request
        }

        func close() async {
            AutofillSuggestions.shared.requests[ObjectIdentifier(page)] = nil
            window.contentView = nil
            window.close()
            await page.close()
        }
    }

    /// A login that holds every kind of secret, an entry with a contact, and an entry with a card.
    private func entries() throws -> [CredentialAccount] {
        var login = VaultFixtures.account(
            username: "ada", password: Self.password, origin: Self.shop, passkeys: [try VaultFixtures.passkey(rpID: "shop.example")]
        )
        login.totp = Self.generator
        login.notes = [CredentialNote(text: Self.note)]
        login.secureItems = [SecureItemFixtures.wifi()]
        let contact = SecureItemFixtures.account(
            [SecureItemFixtures.name(), SecureItemFixtures.address(street: Self.street), SecureItemFixtures.custom()], name: "Home"
        )
        // The manager's store dates a card's expiry by the real clock, so this card ends far ahead of any day the suite runs.
        var wallet = SecureItemFixtures.card(number: Self.cardNumber, code: Self.cardCode, name: "Grace Hopper")
        wallet.fields[3].value = "2099-12"
        let card = SecureItemFixtures.account([wallet], name: "Wallet")
        return [login, contact, card]
    }

    /// The fixture's one unlocked vault holding `entries()`, a page rig, and an audit of every vault read made from here on. The rig's
    /// page has no document to ask, so the page check after a card's Touch ID prompt keeps its native part (`requireAuthority`).
    func withVault(
        _ body: (Rig, FixtureVault, [CredentialAccount], VaultReadAudit) async throws -> Void
    ) async throws {
        try await VaultManagerFixture.with(vaults: [.unlocked]) { profile, _, vaults in
            let accounts = try entries()
            try await VaultManagerFixture.save(accounts, in: vaults[0])
            let audit = VaultReadAudit()
            CredentialManager.readAuditsForTesting[profile.id] = audit
            let rig = Rig(context: BrowserProfileContext(profile: profile))
            let suggestions = AutofillSuggestions.shared, validate = suggestions.validateAfterPrompt
            suggestions.validateAfterPrompt = { request, page in try suggestions.requireAuthority(request, in: page) }
            defer {
                CredentialManager.readAuditsForTesting[profile.id] = nil
                suggestions.validateAfterPrompt = validate
            }
            do {
                try await body(rig, vaults[0], accounts, audit)
            } catch {
                await rig.close()
                throw error
            }
            await rig.close()
        }
    }

    /// Every secret the fixture holds, and the contact values a row does not show, found in what a lookup left on the main actor.
    private static func leaks(in values: [Any], showing shown: [String] = []) -> [String] {
        let secrets = [password, note, cardNumber, SecureItemFixtures.wifiPassphrase, "Lovelace", "Testville", "+385", street]
            .filter { !shown.contains($0) }
        var found: [String] = []
        for (index, value) in values.enumerated() {
            var dumped = ""
            dump(value, to: &dumped)
            if secrets.contains(where: dumped.contains) || dumped.contains("TOTPCodeSource") || dumped.contains("AutofillLogin") {
                found.append("value \(index)")
            }
            if Self.holdsCode(value) {
                found.append("value \(index) holds the security code")
            }
        }
        return found
    }

    /// Whether a text under `value` is the card's security code, compared whole: a UUID's hex could spell it.
    private static func holdsCode(_ value: Any) -> Bool {
        if let text = value as? String {
            return text == cardCode
        }
        guard !(value is URL), !(value is UUID) else { return false }
        return Mirror(reflecting: value).children.contains { holdsCode($0.value) }
    }

    /// What a request kept: the rows, grants and actions a lookup or a pick left on it.
    private static func kept(by request: AutofillSuggestions.Request) -> [Any] {
        [request.grants, request.rows, request.itemRows, request.siblingRows, request.siblings, request.actions, request.allLogins]
    }

    // MARK: A1 Focus reads no secret

    @Test func theDropdownReadsOnlyTheSpaceVaultAndRevokesAPreparedAddress() async throws {
        try await withVault { rig, _, _, browserReads in
            try await VaultManagerFixture.with(vaults: [.unlocked, .unlocked]) { owner, _, vaults in
                let selected = vaults[1]
                let address = SecureItemFixtures.account([SecureItemFixtures.address(street: "2 Selected Lane")], name: "Selected address")
                try await VaultManagerFixture.save([address], in: selected)
                try await VaultManagerFixture.save([SecureItemFixtures.account([SecureItemFixtures.address()])], in: vaults[0])
                rig.page.vaultScopeProvider = { .selected(owner: owner, vaultID: selected.vaultID) }
                let suggestions = AutofillSuggestions.shared
                let login = rig.request(.password)
                _ = await suggestions.lookUp(login, origin: Self.shop, presentation: suggestions.presentationID, in: rig.page)
                #expect(Set(login.grants.keys) == [selected.vaultID])
                #expect(login.allLogins.isEmpty, "a restricted Space never opens the all-passwords search")

                let contact = rig.request(.contact)
                let rows = await suggestions.vaultItemSuggestions(for: contact, origin: Self.shop, presentation: suggestions.presentationID)
                #expect(rows.map(\.title) == ["Selected address"])
                let id = try #require(rows.first?.id)
                let prepare = try await suggestions.vaultItemFill(id, request: contact, in: rig.page)
                let addressFields = try #require(try prepare()["fields"] as? [String: String])
                #expect(addressFields["street-address"] == "2 Selected Lane")
                rig.page.vaultScopeProvider = { .unavailable }
                #expect(throws: ContactAutofillError.changedPage) { try prepare() }
                #expect(browserReads.reads.isEmpty)
            }
        }
    }

    @Test(arguments: [CredentialAutofillField.password, .totp])
    func aLoginOrCodeFieldsFocusReadsCandidatesOnly(field: CredentialAutofillField) async throws {
        try await withVault { rig, vault, _, audit in
            let request = rig.request(.password, field: field)
            _ = await AutofillSuggestions.shared.lookUp(
                request, origin: Self.shop, presentation: AutofillSuggestions.shared.presentationID, in: rig.page
            )
            #expect(audit.reads == [.candidates], "the focus read something else: \(audit.reads)")
            #expect(request.grants.keys.contains(vault.vaultID), "the lookup did not read the vault")
            let leaks = Self.leaks(in: Self.kept(by: request))
            #expect(leaks.isEmpty, "the request holds a secret: \(leaks)")
        }
    }

    @Test func allPasswordsOnlySearchesUnlockedLoginMetadata() async throws {
        try await VaultManagerFixture.with(vaults: [.unlocked, .unlocked]) { profile, _, vaults in
            var outside = VaultFixtures.account(username: "searchable@example.org", origin: "https://example.org")
            outside.displayName = "Work account"
            outside.origins.append("https://billing.example.org")
            var concealed = VaultFixtures.account(username: "concealed@example.org", origin: "https://example.org")
            concealed.basicAuthenticationMetadata = .init(username: .init(fieldType: .concealedString), password: .init(fieldType: .concealedString))
            let locked = VaultFixtures.account(username: "locked@example.org")
            try await VaultManagerFixture.save([outside, concealed], in: vaults[0])
            try await VaultManagerFixture.save([locked], in: vaults[1])
            vaults[1].manager.lock(reason: .manual)
            let rig = Rig(context: BrowserProfileContext(profile: profile))
            let audit = VaultReadAudit()
            CredentialManager.readAuditsForTesting[profile.id] = audit
            let suggestions = AutofillSuggestions.shared
            let request = rig.request(.password)
            _ = await suggestions.lookUp(request, origin: Self.shop, presentation: suggestions.presentationID, in: rig.page)
            let rows = request.allLogins
            #expect(rows.map(\.row.title) == ["Work account"])
            #expect(rows.first?.key.contains("searchable@example.org") == true)
            #expect(rows.first?.key.contains("billing.example.org") == true)
            #expect(rows.first?.crossOrigin == true && rows.first?.vaultID == vaults[0].vaultID)
            #expect(request.crossOriginRows.isEmpty, "no search row was chosen")
            #expect(audit.reads == [.candidates])
            #expect(Set(request.grants.keys) == [vaults[0].vaultID])
            vaults[0].manager.lock(reason: .manual)
            #expect(request.allLogins.isEmpty)
            CredentialManager.readAuditsForTesting[profile.id] = nil
            await rig.close()
        }
    }

    @Test(arguments: [false, true])
    func aCrossOriginChoiceReadsNothingBeforeConfirmationAndRefusesRetiredAuthority(retireAuthority: Bool) async throws {
        try await withVault { rig, vault, accounts, audit in
            let outside = VaultFixtures.account(username: "outside@example.org", origin: "https://example.org")
            try await VaultManagerFixture.save(accounts + [outside], in: vault)
            let frame = BrowserFrame(
                id: "embedded", documentID: "embedded-loader", url: URL(string: "https://embedded.test/login")!, isMainFrame: false,
                securityOrigin: BrowserSecurityOrigin(protocol: "https", host: "embedded.test", port: 0)
            )
            let request = rig.request(.password, receivingFrame: frame)
            let id = try await list(outside, for: request, in: vault)
            request.crossOriginRows.insert(id)
            let suggestions = AutofillSuggestions.shared
            let notice = AutofillSuggestions.CrossOriginNotice(account: "Outside account", detail: "outside@example.org", savedOrigins: outside.origins)
            await #expect(throws: ContactAutofillError.changedPage) {
                try await suggestions.managerFill(id, request: request, in: rig.page)
            }
            do {
                let approved = try await suggestions.confirmCrossOrigin(
                    notice, rowID: id, request: request, in: rig.page,
                    present: { shown, recipient, _ in
                        #expect(shown.account == "Outside account" && shown.savedOrigins == outside.origins)
                        #expect(recipient == "embedded.test", "the receiving frame is distinct from the top-level shop.example")
                        #expect(!audit.reads.contains(.login(.password)))
                        if retireAuthority {
                            rig.page.invalidateCredentialContexts()
                        }
                        return retireAuthority
                    }, validateTarget: {}
                )
                #expect(!retireAuthority && !approved, "cancellation cannot authorize this row")
            } catch {
                #expect(retireAuthority && error as? ContactAutofillError == .changedPage)
            }
            #expect(request.confirmedCrossOriginRow == nil)
            #expect(!audit.reads.contains(.login(.password)))
        }
    }

    @Test func exactThenSiblingLoginsLeadTheCombinedVaultSearch() async throws {
        try await VaultManagerFixture.with(vaults: [.unlocked, .unlocked]) { profile, _, vaults in
            let different = VaultFixtures.account(username: "same", origin: "https://elsewhere.org")
            let sibling = VaultFixtures.account(username: "same", origin: "https://www.shop.example")
            let exact = VaultFixtures.account(username: "same", origin: Self.shop)
            try await VaultManagerFixture.save([different, sibling], in: vaults[0])
            try await VaultManagerFixture.save([exact], in: vaults[1])
            let rig = Rig(context: BrowserProfileContext(profile: profile))
            let request = rig.request(.password)
            let suggestions = AutofillSuggestions.shared
            _ = await suggestions.lookUp(request, origin: Self.shop, presentation: suggestions.presentationID, in: rig.page)
            let order = request.allLogins.map(\.accountID)
            #expect(order == [exact.id, sibling.id, different.id])
            await rig.close()
        }
    }

    @Test(arguments: [false, true])
    func anOpenSearchDropsAConcealedOrDeletedUsername(delete: Bool) async throws {
        try await withVault { rig, vault, accounts, _ in
            let outside = VaultFixtures.account(username: "outside@example.org")
            let initial = accounts + [outside]
            try await VaultManagerFixture.save(initial, in: vault)
            let request = rig.request(.password)
            let suggestions = AutofillSuggestions.shared
            _ = await suggestions.lookUp(request, origin: Self.shop, presentation: suggestions.presentationID, in: rig.page)
            request.rect = NSRect(x: 40, y: 200, width: 120, height: 24)
            rig.window.orderBack(nil)
            try #require(suggestions.show([], request: request, in: rig.page))
            defer { suggestions.dismiss(in: rig.page) }
            #expect(request.allLogins.contains { $0.accountID == outside.id })
            var concealed = outside
            concealed.basicAuthenticationMetadata = .init(username: .init(fieldType: .concealedString), password: .init(fieldType: .concealedString))
            try await VaultManagerFixture.save(delete ? accounts : accounts + [concealed], in: vault)
            #expect(request.isSettled && request.allLogins.isEmpty)
            #expect(throws: ContactAutofillError.changedPage) { try suggestions.requireAuthority(request, in: rig.page) }
        }
    }

    @Test func aCrossOriginSearchPickNeedsItsLivePageAndGrantAtDelivery() async throws {
        try await withVault { rig, vault, accounts, _ in
            let outside = VaultFixtures.account(username: "search@example.org", origin: "https://example.org")
            try await VaultManagerFixture.save(accounts + [outside], in: vault)
            let request = rig.request(.password)
            let rowID = try await list(outside, for: request, in: vault)
            request.crossOriginRows.insert(rowID)
            let notice = AutofillSuggestions.CrossOriginNotice(account: "Search", detail: "", savedOrigins: outside.origins)
            let approved = try await AutofillSuggestions.shared.confirmCrossOrigin(
                notice, rowID: rowID, request: request, in: rig.page, present: { _, _, _ in true }, validateTarget: {}
            )
            #expect(approved)
            let filled = try await AutofillSuggestions.shared.managerFill(rowID, request: request, in: rig.page)
            #expect(try filled.prepare()["fields"] is [String: Any])
            rig.page.hasOnlySecureContent = false
            #expect(throws: ContactAutofillError.changedPage) { try filled.prepare() }
            rig.page.hasOnlySecureContent = true
            rig.tab.autofillSave.isAgentControlled = { true }
            #expect(throws: ContactAutofillError.changedPage) { try filled.prepare() }
            rig.tab.autofillSave.isAgentControlled = { false }
            vault.manager.lock(reason: .manual)
            #expect(throws: ContactAutofillError.changedPage) { try filled.prepare() }
        }
    }

    @Test(arguments: [AutofillSaveKind.card, .contact])
    func aCardOrAddressFieldsFocusReadsRowsOfItsKindOnly(kind: AutofillSaveKind) async throws {
        try await withVault { rig, vault, _, audit in
            let request = rig.request(kind)
            let rows = await AutofillSuggestions.shared.vaultItemSuggestions(
                for: request, origin: Self.shop, presentation: AutofillSuggestions.shared.presentationID
            )
            let itemKind: AutofillItemKind = kind == .card ? .cards : .contacts
            #expect(audit.reads == [.items(itemKind, pick: false)], "the focus read something else: \(audit.reads)")
            #expect(request.grants.keys.contains(vault.vaultID) && rows.count == 1 && request.itemRows.count == 1)
            let shownAsBefore = switch kind {
            case .card:
                rows.first?.title == "Visa •••• 5556" && rows.first?.detail == "Grace Hopper"
            default:
                rows.first?.title == "Home" && rows.first?.detail == Self.street
            }
            #expect(shownAsBefore, "the row is not titled and detailed as before")
            let shown = kind == .contact ? [Self.street] : []
            let leaks = Self.leaks(in: [rows] + Self.kept(by: request), showing: shown)
            #expect(leaks.isEmpty, "the rows or the request hold a secret: \(leaks)")
        }
    }

    // MARK: A3 The pick still fills (the dropdown; Pick Credential… in `CredentialPickerTests`)

    /// The picked row's credential is read for its one secret at the list's revision: the password and its username, or a fresh code.
    @Test(arguments: [CredentialAutofillField.password, .totp])
    func aPickedRowFillsItsSecretReadAtTheListsRevision(field: CredentialAutofillField) async throws {
        try await withVault { rig, vault, accounts, audit in
            let request = rig.request(.password, field: field)
            let rowID = try await list(accounts[0], for: request, in: vault)
            let earlier = try TOTP.code(Self.generator, at: Date.now.timeIntervalSince1970).value

            let filled = try await AutofillSuggestions.shared.managerFill(rowID, request: request, in: rig.page)
            let delivered = try #require(try filled.prepare()["fields"] as? [String: Any])

            let later = try TOTP.code(Self.generator, at: Date.now.timeIntervalSince1970).value
            switch field {
            case .password:
                let isTheLogin = delivered["username"] as? String == "ada" && delivered["password"] as? String == Self.password
                #expect(isTheLogin && delivered.count == 2, "the pick did not deliver the login")
                #expect(filled.username == "ada")
            case .totp:
                let code = delivered["code"] as? String
                let isTheCode = (code == earlier || code == later) && delivered.count == 1
                #expect(isTheCode, "the pick did not deliver the code")
                #expect(filled.username == nil)
            }
            #expect(audit.reads == [.candidates, .login(field == .totp ? .totp : .password)], "\(audit.reads)")
            let leaks = Self.leaks(in: Self.kept(by: request))
            #expect(leaks.isEmpty, "the request keeps the picked secret: \(leaks)")
        }
    }

    /// A row listed as a sibling website's ("Check other logins") fills its login or code; the same credential not listed as one
    /// fills nothing, since it is not saved for this website.
    @Test(arguments: [CredentialAutofillField.password, .totp])
    func aSiblingRowFillsOnlyAsASibling(field: CredentialAutofillField) async throws {
        try await withVault { rig, vault, accounts, _ in
            var sibling = VaultFixtures.account(username: "grace", password: "pw-sibling", origin: "https://www.shop.example")
            sibling.totp = Self.generator
            try await VaultManagerFixture.save(accounts + [sibling], in: vault)
            let request = rig.request(.password, field: field)
            let rowID = try await list(sibling, for: request, in: vault)

            var refused: (any Error)?
            do {
                _ = try await AutofillSuggestions.shared.managerFill(rowID, request: request, in: rig.page)
            } catch {
                refused = error
            }
            #expect(refused as? ContactAutofillError == .changedPage, "a credential of another website filled as this website's")

            request.siblingRows.insert(rowID)
            if field == .password {
                let notice = AutofillSuggestions.CrossOriginNotice(account: "grace", detail: "", savedOrigins: sibling.origins)
                let approved = try await AutofillSuggestions.shared.confirmCrossOrigin(
                    notice, rowID: rowID, request: request, in: rig.page, present: { _, _, _ in true }, validateTarget: {}
                )
                try #require(approved)
            }
            let earlier = try TOTP.code(Self.generator, at: Date.now.timeIntervalSince1970).value
            let filled = try await AutofillSuggestions.shared.managerFill(rowID, request: request, in: rig.page)
            let delivered = try #require(try filled.prepare()["fields"] as? [String: Any])
            let later = try TOTP.code(Self.generator, at: Date.now.timeIntervalSince1970).value
            switch field {
            case .password:
                let isTheLogin = delivered["username"] as? String == "grace" && delivered["password"] as? String == "pw-sibling"
                #expect(isTheLogin && delivered.count == 2, "the sibling pick did not deliver its login")
            case .totp:
                let code = delivered["code"] as? String
                let isTheCode = (code == earlier || code == later) && delivered.count == 1
                #expect(isTheCode, "the sibling pick did not deliver its code")
            }
        }
    }

    @Test func aCrossOriginSearchPickOffersTheCurrentSiteWithoutSavingACopy() async throws {
        try await withVault { rig, vault, accounts, _ in
            let outside = VaultFixtures.account(username: "search@example.org", origin: "https://example.org")
            try await VaultManagerFixture.save(accounts + [outside], in: vault)
            let session = rig.tab.autofillSave
            session.liveness = { _, _, _ in true }
            let request = rig.request(.password)
            let rowID = try await list(outside, for: request, in: vault)
            let suggestions = AutofillSuggestions.shared
            request.crossOriginRows.insert(rowID)
            let notice = AutofillSuggestions.CrossOriginNotice(account: "Search", detail: "", savedOrigins: outside.origins)
            let approved = try await AutofillSuggestions.shared.confirmCrossOrigin(
                notice, rowID: rowID, request: request, in: rig.page, present: { _, _, _ in true }, validateTarget: {}
            )
            #expect(approved)
            let filled = try await suggestions.managerFill(rowID, request: request, in: rig.page)
            _ = try filled.prepare()
            suggestions.offerWebsiteAfterFill(rowID, request: request, in: rig.page)
            #expect(await waitUntil { session.websiteOffer?.accountID == outside.id })
            #expect(session.websiteOffer?.origin == Self.shop && session.websiteOffer?.isManual == true)
            #expect(session.manualPick?.accountID == outside.id)
            #expect(try await vault.manager.snapshot().accounts.count == accounts.count + 1)
        }
    }

    /// A card or address row fills that row's values, read only at the pick, and a card only after Touch ID (stubbed).
    @Test(arguments: [AutofillSaveKind.card, .contact])
    func aPickedCardOrAddressFillsThatRowsValues(kind: AutofillSaveKind) async throws {
        try await withVault { rig, _, _, audit in
            let suggestions = AutofillSuggestions.shared
            let verify = suggestions.verifyUser
            var asked = 0
            suggestions.verifyUser = { _ in asked += 1 }
            defer { suggestions.verifyUser = verify }
            let request = rig.request(kind)
            _ = await suggestions.vaultItemSuggestions(for: request, origin: Self.shop, presentation: suggestions.presentationID)
            let rowID = try #require(request.itemRows.keys.first)

            let prepare = try await suggestions.vaultItemFill(rowID, request: request, in: rig.page)
            let delivered = try #require(try prepare()["fields"] as? [String: Any])

            switch kind {
            case .card:
                let isTheCard = delivered["number"] as? String == Self.cardNumber && delivered["securityCode"] as? String == Self.cardCode
                    && delivered["cardholder"] as? String == "Grace Hopper" && delivered["month"] as? Int == 12
                    && delivered["year"] as? Int == 2099
                #expect(isTheCard, "the pick did not deliver the card")
                #expect(asked == 1, "a card fills only after Touch ID")
            default:
                let isTheContact = delivered["street-address"] as? String == Self.street && delivered["family-name"] as? String == "Lovelace"
                    && delivered["address-level2"] as? String == "Testville" && delivered["country"] as? String == "HR"
                #expect(isTheContact, "the pick did not deliver the contact")
                #expect(asked == 0)
            }
            let itemKind: AutofillItemKind = kind == .card ? .cards : .contacts
            #expect(audit.reads == [.items(itemKind, pick: false), .items(itemKind, pick: true)], "\(audit.reads)")
            let leaks = Self.leaks(in: Self.kept(by: request), showing: kind == .contact ? [Self.street] : [])
            #expect(leaks.isEmpty, "the request keeps the picked values: \(leaks)")
        }
    }

    // MARK: A4 A stale pick delivers nothing

    @Test func aWriteBetweenTheListAndThePickDeliversNothing() async throws {
        try await withVault { rig, vault, accounts, audit in
            let request = rig.request(.password)
            let rowID = try await list(accounts[0], for: request, in: vault)
            let listed = try #require(request.grants[vault.vaultID]?.revision)
            try await VaultManagerFixture.save(accounts + [VaultFixtures.account(username: "grace", origin: Self.shop)], in: vault)

            let stale = await failure { _ = try await vault.manager.autofillLogin(accountID: accounts[0].id, field: .password, expectedRevision: listed) }
            #expect(stale as? CredentialVaultError == .staleRevision)
            let before = audit.reads.count
            let refused = await failure { _ = try await AutofillSuggestions.shared.managerFill(rowID, request: request, in: rig.page) }
            #expect(refused as? ContactAutofillError == .changedPage, "the dropdown's pick of a changed vault is not refused as before")
            #expect(Array(audit.reads.dropFirst(before)) == [.login(.password)], "the pick read something else")
        }
    }

    @Test(arguments: [AutofillSaveKind.card, .contact])
    func aWriteBetweenTheRowsAndThePickOfACardOrAddressFillsNothing(kind: AutofillSaveKind) async throws {
        try await withVault { rig, vault, accounts, _ in
            let suggestions = AutofillSuggestions.shared
            let verify = suggestions.verifyUser
            var asked = 0
            suggestions.verifyUser = { _ in asked += 1 }
            defer { suggestions.verifyUser = verify }
            let request = rig.request(kind)
            _ = await suggestions.vaultItemSuggestions(for: request, origin: Self.shop, presentation: suggestions.presentationID)
            let rowID = try #require(request.itemRows.keys.first)
            try await VaultManagerFixture.save(accounts + [VaultFixtures.account(username: "grace", origin: Self.shop)], in: vault)

            var refused: (any Error)?
            do {
                _ = try await suggestions.vaultItemFill(rowID, request: request, in: rig.page)
            } catch {
                refused = error
            }
            #expect(refused as? ContactAutofillError == .changedPage, "the pick of a changed vault is not refused as before")
            // A card asks for Touch ID before its read, so before its row is found stale (owner decision Q4); an address never asks.
            #expect(asked == (kind == .card ? 1 : 0), "Touch ID was asked otherwise than once for a card and never for an address")
        }
    }

    /// A card that ends between its row and the pick (review F3). The vault refuses that pick as stale, by its own calendar clock
    /// (`VaultAutofillReadTests.aCardThatEndsAfterItsListIsStale` moves it across a month end); the panel then fails it as it did before
    /// D5(a), with `PaymentCardError.noField`, from the expiry its row showed. Anything else stale, and any contact, is `changedPage`.
    /// Both show the same "Couldn't Fill Saved Details" alert. Touch ID is asked first, as for every card pick (owner decision Q4).
    @Test func aCardThatEndsBeforeItsPickFailsAsBefore() async throws {
        let july = Date(timeIntervalSince1970: 1_941_883_200), august = Date(timeIntervalSince1970: 1_944_561_600)
        #expect(Self.isNoField(VaultItemAutofill.stalePickError(month: 7, year: 2031, now: august)))
        #expect(VaultItemAutofill.stalePickError(month: 7, year: 2031, now: july) as? ContactAutofillError == .changedPage)
        #expect(VaultItemAutofill.stalePickError(month: nil, year: nil, now: august) as? ContactAutofillError == .changedPage)
        try await withVault { rig, vault, accounts, _ in
            let suggestions = AutofillSuggestions.shared
            let verify = suggestions.verifyUser
            var asked = 0
            suggestions.verifyUser = { _ in asked += 1 }
            defer { suggestions.verifyUser = verify }
            let request = rig.request(.card)
            _ = await suggestions.vaultItemSuggestions(for: request, origin: Self.shop, presentation: suggestions.presentationID)
            let rowID = try #require(request.itemRows.keys.first)
            let keptExpiry = request.itemRows[rowID]?.month == 12 && request.itemRows[rowID]?.year == 2099
            #expect(keptExpiry, "a card row does not keep the expiry it showed")
            // The row's card has ended by now, and the vault refuses the pick as stale: here a write stands in for the month end,
            // which only the store's calendar clock decides.
            request.itemRows[rowID]?.month = 12
            request.itemRows[rowID]?.year = 2020
            try await VaultManagerFixture.save(accounts + [VaultFixtures.account(username: "grace", origin: Self.shop)], in: vault)

            var refused: (any Error)?
            do {
                _ = try await suggestions.vaultItemFill(rowID, request: request, in: rig.page)
            } catch {
                refused = error
            }
            #expect(Self.isNoField(refused), "a card that ended since its row fails otherwise than before D5(a)")
            #expect(asked == 1, "Touch ID was not asked before the card's read")
        }
    }

    // MARK: Touch ID before a card is read (owner decision Q4)

    /// A card pick asks for Touch ID before it reads the card: at the prompt the vault has given the list and nothing else. After the
    /// prompt passes, the page is asked again, once, still before the read, and only then is the one card read.
    @Test func aCardPickAsksForTouchIDBeforeItReadsTheCard() async throws {
        try await withVault { rig, _, _, audit in
            let suggestions = AutofillSuggestions.shared
            let verify = suggestions.verifyUser
            var readsAtPrompt: [VaultReadAudit.Read]?
            var readsAtPageCheck: [VaultReadAudit.Read]?
            var steps: [String] = []
            suggestions.verifyUser = { _ in
                readsAtPrompt = audit.reads
                steps.append("prompt")
            }
            // `withVault` puts the app's own page check back.
            suggestions.validateAfterPrompt = { asked, page in
                readsAtPageCheck = audit.reads
                steps.append("page")
                try suggestions.requireAuthority(asked, in: page)
            }
            defer { suggestions.verifyUser = verify }
            let request = rig.request(.card)
            _ = await suggestions.vaultItemSuggestions(for: request, origin: Self.shop, presentation: suggestions.presentationID)
            let rowID = try #require(request.itemRows.keys.first)

            let prepare = try await suggestions.vaultItemFill(rowID, request: request, in: rig.page)
            let delivered = try #require(try prepare()["fields"] as? [String: Any])

            #expect(readsAtPrompt == [.items(.cards, pick: false)], "the card was read before Touch ID, or Touch ID was not asked")
            #expect(steps == ["prompt", "page"], "the page was not asked again once, after Touch ID")
            #expect(readsAtPageCheck == [.items(.cards, pick: false)], "the card was read before the page was asked again")
            #expect(audit.reads == [.items(.cards, pick: false), .items(.cards, pick: true)], "\(audit.reads)")
            let isTheCard = delivered["number"] as? String == Self.cardNumber && delivered["securityCode"] as? String == Self.cardCode
            #expect(isTheCard, "the pick did not deliver the card after Touch ID")
        }
    }

    /// A Touch ID prompt the person cancels, or that fails, reads nothing: the pick throws the prompt's own error, which shows no
    /// alert, the audit shows the list read only, and the request keeps no value.
    @Test func aCancelledTouchIDReadsNoCard() async throws {
        try await withVault { rig, _, _, audit in
            let suggestions = AutofillSuggestions.shared
            let verify = suggestions.verifyUser
            suggestions.verifyUser = { _ in throw WebsiteAuthenticatorError.notAllowed }
            defer { suggestions.verifyUser = verify }
            let request = rig.request(.card)
            _ = await suggestions.vaultItemSuggestions(for: request, origin: Self.shop, presentation: suggestions.presentationID)
            let rowID = try #require(request.itemRows.keys.first)

            var refused: (any Error)?
            do {
                _ = try await suggestions.vaultItemFill(rowID, request: request, in: rig.page)
            } catch {
                refused = error
            }
            #expect(Self.isNotAllowed(refused), "a cancelled prompt failed with another error")
            #expect(refused.map(AutofillSuggestions.isUserCancellation) == true, "a cancelled prompt would show the alert")
            #expect(audit.reads == [.items(.cards, pick: false)], "a cancelled prompt read the card: \(audit.reads)")
            let leaks = Self.leaks(in: Self.kept(by: request))
            #expect(leaks.isEmpty, "the request keeps a value after a cancelled prompt: \(leaks)")
        }
    }

    /// A card row that is stale at the pick asks for Touch ID first and only then fails (owner decision Q4's accepted consequence),
    /// with `changedPage`. That is not a cancellation, so the panel shows "Couldn't Fill Saved Details", as it did for a stale row.
    @Test func aStaleCardPickAsksFirstThenFailsWithTheAlert() async throws {
        try await withVault { rig, vault, accounts, audit in
            let suggestions = AutofillSuggestions.shared
            let verify = suggestions.verifyUser
            defer { suggestions.verifyUser = verify }
            let request = rig.request(.card)
            _ = await suggestions.vaultItemSuggestions(for: request, origin: Self.shop, presentation: suggestions.presentationID)
            let rowID = try #require(request.itemRows.keys.first)
            try await VaultManagerFixture.save(accounts + [VaultFixtures.account(username: "grace", origin: Self.shop)], in: vault)
            let before = audit.reads.count
            var readsAtPrompt: Int?
            suggestions.verifyUser = { _ in readsAtPrompt = audit.reads.count }

            var refused: (any Error)?
            do {
                _ = try await suggestions.vaultItemFill(rowID, request: request, in: rig.page)
            } catch {
                refused = error
            }
            #expect(readsAtPrompt == before, "Touch ID was not asked, or not before the pick's read")
            #expect(refused as? ContactAutofillError == .changedPage, "a stale card pick fails otherwise than before")
            #expect(refused.map(AutofillSuggestions.isUserCancellation) == false, "a stale card pick would show no alert")
            #expect(Array(audit.reads.dropFirst(before)) == [.items(.cards, pick: true)], "the pick read something else")
        }
    }

    /// What can change while the Touch ID prompt is open:
    /// - another field of the page asks, and its request replaces this one;
    /// - the page's document or field changes, which the page's answer to `validate` reports (stubbed here: the rig has no document);
    /// - the vault locks (a lease that ends takes the same path: no unlock has the grant's epoch any more);
    /// - the vault locks and unlocks again (a new unlock of the same manager);
    /// - a write lands.
    enum PromptChange: CaseIterable, Sendable {
        case anotherField, anotherDocument, lock, relock, write
    }

    /// The prompt can stay open for any time, so what it waited through is checked again before the card is read (review L1): the
    /// pick fails with `changedPage`, and no vault read follows the prompt, so no card number or security code reaches the main actor.
    /// `changedPage` is not a cancellation, so the panel says "Couldn't Fill Saved Details". After a lock that is as before D5(a),
    /// when the card was read before the prompt and the lock failed the fill at delivery; only a prompt the person cancels is silent.
    @Test(arguments: PromptChange.allCases)
    func aChangeDuringTouchIDReadsNoCard(_ change: PromptChange) async throws {
        try await withVault { rig, vault, accounts, audit in
            let suggestions = AutofillSuggestions.shared
            let verify = suggestions.verifyUser
            defer { suggestions.verifyUser = verify }
            let request = rig.request(.card)
            _ = await suggestions.vaultItemSuggestions(for: request, origin: Self.shop, presentation: suggestions.presentationID)
            let rowID = try #require(request.itemRows.keys.first)
            var readsAfterPrompt: Int?
            var documentChanged = false
            // `withVault` puts the app's own page check back.
            suggestions.validateAfterPrompt = { asked, page in
                guard !documentChanged else { throw ContactAutofillError.changedPage }
                try suggestions.requireAuthority(asked, in: page)
            }
            suggestions.verifyUser = { _ in
                switch change {
                case .anotherField:
                    _ = rig.request(.card)
                case .anotherDocument:
                    documentChanged = true
                case .lock:
                    vault.manager.lock(reason: .manual)
                case .relock:
                    vault.manager.lock(reason: .manual)
                    try await VaultManagerFixture.unlock(vault)
                case .write:
                    try await VaultManagerFixture.save(accounts + [VaultFixtures.account(username: "grace", origin: Self.shop)], in: vault)
                }
                readsAfterPrompt = audit.reads.count
            }

            var refused: (any Error)?
            do {
                _ = try await suggestions.vaultItemFill(rowID, request: request, in: rig.page)
            } catch {
                refused = error
            }
            #expect(refused as? ContactAutofillError == .changedPage, "a pick the prompt outlived fails otherwise")
            #expect(refused.map(AutofillSuggestions.isUserCancellation) == false, "a pick the prompt outlived would show no alert")
            let atPrompt = try #require(readsAfterPrompt, "Touch ID was not asked")
            #expect(audit.reads.count == atPrompt, "the vault was read after the prompt: \(audit.reads.dropFirst(atPrompt))")
            let leaks = Self.leaks(in: Self.kept(by: request))
            #expect(leaks.isEmpty, "the request keeps a value after the prompt: \(leaks)")
        }
    }

    /// In the app the page check after Touch ID is the page's own `validate`, not only the request's native authority (#86 review
    /// nit): every other card pick here replaces it (`withVault`), so this pins what they replace. The rig's frame has no document to
    /// ask, so `validate` fails at once (`ChromiumError.staleFrame`) where `requireAuthority` passes. A card pick with the app's own
    /// check therefore fails after the prompt, reads nothing after it, and shows the alert.
    @Test(.timeLimit(.minutes(1))) func thePageCheckAfterTouchIDIsThePagesOwnValidate() async throws {
        let appCheck = AutofillSuggestions.shared.validateAfterPrompt
        try await withVault { rig, _, _, audit in
            let suggestions = AutofillSuggestions.shared
            let verify = suggestions.verifyUser
            defer { suggestions.verifyUser = verify }
            let request = rig.request(.card)
            _ = await suggestions.vaultItemSuggestions(for: request, origin: Self.shop, presentation: suggestions.presentationID)
            let rowID = try #require(request.itemRows.keys.first)
            try suggestions.requireAuthority(request, in: rig.page)
            var checked: (any Error)?
            do {
                try await appCheck(request, rig.page)
            } catch {
                checked = error
            }
            #expect(Self.isStaleFrame(checked), "the app's page check did not ask the page")

            // `withVault` puts the app's own check back too.
            suggestions.validateAfterPrompt = appCheck
            var readsAtPrompt: Int?
            suggestions.verifyUser = { _ in readsAtPrompt = audit.reads.count }
            var refused: (any Error)?
            do {
                _ = try await suggestions.vaultItemFill(rowID, request: request, in: rig.page)
            } catch {
                refused = error
            }
            let atPrompt = try #require(readsAtPrompt, "Touch ID was not asked")
            #expect(audit.reads.count == atPrompt, "the card was read after the page check failed: \(audit.reads.dropFirst(atPrompt))")
            #expect(Self.isStaleFrame(refused), "the pick failed otherwise than at the page check")
            #expect(refused.map(AutofillSuggestions.isUserCancellation) == false, "a failed page check would show no alert")
        }
    }

    // MARK: A5 A lock still drops everything

    /// List, lock every vault as a screen lock does, then pick: the request's authority, the vault read and the store's grant are all
    /// gone, and the request keeps nothing a secret could be reached from (references dropped, not memory zeroed).
    @Test func aLockBetweenTheListAndThePickLeavesNothingToFill() async throws {
        try await VaultManagerFixture.exclusive {
            try await withVault { rig, vault, accounts, _ in
                let request = rig.request(.password)
                let rowID = try await list(accounts[0], for: request, in: vault)
                let listed = try #require(request.grants[vault.vaultID]?.revision)
                let access = try vault.manager.currentAccess()
                try AutofillSuggestions.shared.requireAuthority(request, in: rig.page)

                CredentialManager.lockAll(reason: .screenLock)

                #expect(throws: ContactAutofillError.changedPage) { try AutofillSuggestions.shared.requireAuthority(request, in: rig.page) }
                var login: (any Error)?
                do {
                    _ = try await vault.manager.autofillLogin(accountID: accounts[0].id, field: .password, expectedRevision: listed)
                } catch {
                    login = error
                }
                #expect(login as? CredentialVaultError == .unauthorized)
                var oldAccess: (any Error)?
                do {
                    _ = try await vault.manager.store.snapshot(vaultID: vault.vaultID, using: access)
                } catch {
                    oldAccess = error
                }
                #expect(oldAccess as? CredentialVaultError == .unauthorized, "the old access still reads the vault")
                // The lock revokes the access at once and the store drops its grant in a task of its own after it
                // (`CredentialManager.lock`), so the grant's end is waited for, for at most 5 s.
                var grantDropped = false
                for _ in 0..<250 {
                    if await vault.manager.store.grants[vault.vaultID] == nil {
                        grantDropped = true
                        break
                    }
                    try await Task.sleep(for: .milliseconds(20))
                }
                #expect(grantDropped, "the store still holds the vault's grant after the lock")
                var pick: (any Error)?
                do {
                    _ = try await AutofillSuggestions.shared.managerFill(rowID, request: request, in: rig.page)
                } catch {
                    pick = error
                }
                #expect(pick as? ContactAutofillError == .changedPage)
                let leaks = Self.leaks(in: Self.kept(by: request))
                #expect(leaks.isEmpty, "the request keeps a secret after the lock: \(leaks)")
            }
        }
    }

    // MARK: Helpers

    /// `account` listed on `request` as the dropdown lists it (`managerSuggestions` after its focus checks): the vault's grant at the
    /// revision of its candidates, and one row.
    func list(_ account: CredentialAccount, for request: AutofillSuggestions.Request, in vault: FixtureVault) async throws -> UUID {
        let epoch = try #require(vault.manager.authorizationEpoch)
        let candidates = try await vault.manager.autofillCandidates()
        #expect(candidates.candidates.contains { $0.id == account.id })
        request.grants[vault.vaultID] = .init(epoch: epoch, revision: candidates.revision, generation: vault.manager.stableGeneration)
        let rowID = UUID()
        request.rows[rowID] = (vault.vaultID, account.id)
        return rowID
    }

    /// Whether `error` is `WebsiteAuthenticatorError.notAllowed`, what a cancelled or failed Touch ID prompt throws.
    private static func isNotAllowed(_ error: (any Error)?) -> Bool {
        guard let error = error as? WebsiteAuthenticatorError, case .notAllowed = error else { return false }
        return true
    }

    /// Whether `error` is `ChromiumError.staleFrame`, what the page's own `validate` throws for a frame with no document to ask.
    private static func isStaleFrame(_ error: (any Error)?) -> Bool {
        guard let error = error as? ChromiumError, case .staleFrame = error else { return false }
        return true
    }

    /// Whether `error` is `PaymentCardError.noField`, the panel's error for a card that cannot fill.
    private static func isNoField(_ error: (any Error)?) -> Bool {
        guard let error = error as? PaymentCardError, case .noField = error else { return false }
        return true
    }

    private func failure(_ body: () async throws -> Void) async -> (any Error)? {
        do {
            try await body()
            return nil
        } catch {
            return error
        }
    }
}
