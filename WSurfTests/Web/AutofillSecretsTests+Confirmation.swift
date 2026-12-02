// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import AppKit
import Foundation
import SwiftUI
import Testing
import WebKit

@testable import WSurf
@testable import WSurfVault

extension AutofillSecretsTests {
    @Test func aSiblingFromCheckOtherLoginsNeedsConsentBeforeReadingItsPassword() async throws {
        try await withVault { rig, vault, _, audit in
            var sibling = VaultFixtures.account(username: String(repeating: "long-username", count: 10), origin: "https://www.shop.example")
            sibling.origins.append("https://accounts.shop.example")
            try await VaultManagerFixture.save([sibling], in: vault)
            let request = rig.request(.password)
            let suggestions = AutofillSuggestions.shared
            let candidates = try await vault.manager.autofillCandidates()
            let epoch = try #require(vault.manager.authorizationEpoch)
            request.grants[vault.vaultID] = .init(epoch: epoch, revision: candidates.revision, generation: vault.manager.stableGeneration)
            let rows = suggestions.siblingSuggestions(candidates.candidates, vaultID: vault.vaultID, label: nil, origin: Self.shop, request: request)
            let row = try #require(rows.first)
            let notice = try #require(request.crossOriginNotices[row.id])
            #expect(notice.savedHosts == ["www.shop.example", "accounts.shop.example"])
            #expect(AutofillSuggestions.CrossOriginNotice(account: "Offline", detail: "", savedOrigins: []).savedHosts.isEmpty)
            await #expect(throws: ContactAutofillError.changedPage) {
                try await suggestions.managerFill(row.id, request: request, in: rig.page)
            }
            #expect(!audit.reads.contains(.login(.password)))

            let accepted = try await suggestions.confirmCrossOrigin(
                notice, rowID: row.id, request: request, in: rig.page,
                present: { shown, recipient, _ in
                    #expect(recipient == "shop.example" && shown.savedHosts == notice.savedHosts)
                    #expect(!audit.reads.contains(.login(.password)))
                    return true
                }, validateTarget: {}
            )
            #expect(accepted)
            let filled = try await suggestions.managerFill(row.id, request: request, in: rig.page)
            #expect((try filled.prepare()["fields"] as? [String: String])?["username"] == sibling.username)
            #expect(audit.reads.filter { $0 == .login(.password) }.count == 1)
            let session = rig.tab.autofillSave
            session.liveness = { _, _, _ in true }
            suggestions.offerWebsiteAfterFill(row.id, request: request, in: rig.page)
            #expect(await waitUntil { session.websiteOffer?.accountID == sibling.id })
            #expect(session.websiteOffer?.origin == Self.shop && session.websiteOffer?.isManual == false)
            #expect(try await vault.manager.snapshot().accounts.first?.origins == sibling.origins)
        }
    }

    private enum ConfirmationChange: CaseIterable {
        case conceal, delete, lock
    }

    @Test(arguments: ConfirmationChange.allCases)
    private func vaultChangesCloseAnOpenConfirmation(change: ConfirmationChange) async throws {
        try await withVault { rig, vault, accounts, audit in
            let outside = VaultFixtures.account(username: "outside@example.org", origin: "https://example.org")
            try await VaultManagerFixture.save(accounts + [outside], in: vault)
            try await withHostedRequest(rig) { request in
                let suggestions = AutofillSuggestions.shared
                let rowID = try await list(outside, for: request, in: vault)
                request.crossOriginRows.insert(rowID)
                request.crossOriginNotices[rowID] = .init(account: "Outside", detail: outside.username, savedOrigins: outside.origins)
                suggestions.fill(rowID, request: request, in: rig.page)
                defer { CredentialPickerSheet.dismiss(page: rig.page) }
                try #require(await waitUntil { rig.window.attachedSheet != nil })
                let sheet = try #require(rig.window.attachedSheet)
                #expect(suggestions.isFilling(in: rig.page))

                let other = Rig(context: rig.page.context)
                #expect(!suggestions.isFilling(in: other.page), "another window can start its own autofill")
                let otherRequest = other.request(.password)
                otherRequest.rect = NSRect(x: 20, y: 200, width: 120, height: 24)
                other.window.orderBack(nil)
                let otherRow = AutofillSuggestion(id: UUID(), title: "Ada", detail: "", origin: Self.shop)
                #expect(suggestions.show([otherRow], request: otherRequest, in: other.page))
                #expect(other.window.childWindows?.contains { $0 is AutofillSuggestionPanel } == true && rig.window.attachedSheet === sheet)
                suggestions.dismiss(in: other.page)
                await other.close()

                switch change {
                case .conceal:
                    var changed = outside
                    changed.basicAuthenticationMetadata = .init(
                        username: .init(fieldType: .concealedString), password: .init(fieldType: .concealedString)
                    )
                    try await VaultManagerFixture.save(accounts + [changed], in: vault)
                case .delete:
                    try await VaultManagerFixture.save(accounts, in: vault)
                case .lock:
                    vault.manager.lock(reason: .manual)
                }
                #expect(sheet.contentViewController == nil, "the native sheet releases its account detail on revocation")
                #expect(await waitUntil { rig.window.attachedSheet == nil && !suggestions.isFilling(in: rig.page) })
                #expect(!audit.reads.contains(.login(.password)))
            }
        }
    }

    @Test func switchingTabsInAnotherWindowKeepsTheOriginalConfirmationFillable() async throws {
        try await withVault { rig, vault, accounts, audit in
            let outside = VaultFixtures.account(username: "outside@example.org", origin: "https://example.org")
            try await VaultManagerFixture.save(accounts + [outside], in: vault)
            let other = Rig(context: rig.page.context)
            let browser = BrowserModel(context: other.page.context, windowID: UUID(), database: .temporary())
            let coordinator = AppCoordinator(browser: browser)
            defer { coordinator.closeWindow() }
            other.tab.adopt(other.page)
            let second = BrowserTab(opensBlank: false, context: browser.context)
            browser.tabs = [other.tab, second]
            browser.sidebarDidChange()
            browser.activeTabID = other.tab.id
            try #require(browser.activeTab === other.tab)
            let host = NSHostingView(rootView: ContentArea(
                browser: browser, coordinator: coordinator, settingsWorkspace: SettingsWorkspace(coordinator: coordinator), canvasTrailingInset: 0
            ))
            other.window.contentView = host
            other.window.orderBack(nil)
            defer { other.window.close() }
            host.layoutSubtreeIfNeeded()

            try await withHostedRequest(rig) { request in
                let suggestions = AutofillSuggestions.shared
                let rowID = try await list(outside, for: request, in: vault)
                request.crossOriginRows.insert(rowID)
                request.crossOriginNotices[rowID] = .init(account: "Outside", detail: outside.username, savedOrigins: outside.origins)
                suggestions.fill(rowID, request: request, in: rig.page)
                defer { CredentialPickerSheet.dismiss(page: rig.page) }
                try #require(await waitUntil { rig.window.attachedSheet != nil })
                let sheet = try #require(rig.window.attachedSheet)

                let otherRequest = other.request(.password)
                browser.activeTabID = second.id
                try #require(browser.activeTab === second)
                try #require(await waitUntil(timeout: .seconds(5)) { suggestions.requests[ObjectIdentifier(other.page)] !== otherRequest })
                #expect(rig.window.attachedSheet === sheet)
                try #require(suggestions.requests[ObjectIdentifier(rig.page)] === request)
                #expect(!audit.reads.contains(.login(.password)))

                try approveCrossOrigin(in: sheet)
                let filled = await waitUntil(timeout: .seconds(5)) {
                    (try? await rig.page.evaluateJavaScript("""
                        document.querySelector('#top').value === '' &&
                        document.querySelector('iframe').contentDocument.querySelector('input').value.length > 0
                        """)) as? Bool == true
                }
                #expect(filled && audit.reads.contains(.login(.password)))
            }
        }
    }

    private func approveCrossOrigin(in sheet: NSWindow) throws {
        let view = try #require(sheet.contentView)
        view.layoutSubtreeIfNeeded()
        let location = NSPoint(x: view.bounds.width - 45, y: 25)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(
                with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: sheet.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0
            ))
            sheet.sendEvent(event)
        }
    }

    @Test func approvalCannotFillAReplacedReceivingDocument() async throws {
        try await withVault { rig, vault, accounts, audit in
            let outside = VaultFixtures.account(username: "outside@example.org", origin: "https://example.org")
            try await VaultManagerFixture.save(accounts + [outside], in: vault)
            try await withHostedRequest(rig) { request in
                let suggestions = AutofillSuggestions.shared
                let rowID = try await list(outside, for: request, in: vault)
                request.crossOriginRows.insert(rowID)
                let notice = AutofillSuggestions.CrossOriginNotice(account: "Outside", detail: outside.username, savedOrigins: outside.origins)
                let generation = rig.page.credentialGeneration
                try await suggestions.validate(request, in: rig.page)
                var replied = false
                do {
                    _ = try await suggestions.confirmCrossOrigin(notice, rowID: rowID, request: request, in: rig.page, present: { _, _, _ in
                        #expect(!audit.reads.contains(.login(.password)))
                        do {
                            _ = try await rig.page.evaluateJavaScript("document.querySelector('iframe').contentWindow.location.replace('/next'); true")
                            try #require(await waitUntil {
                                try await rig.page.evaluateJavaScript("document.querySelector('iframe').contentDocument.body.id === 'next'") as? Bool == true
                            })
                            _ = try await rig.page.evaluateJavaScript("document.querySelector('iframe').contentDocument.querySelector('input').focus(); true")
                        } catch {
                            Issue.record("The fixture could not navigate the receiving iframe: \(error)")
                        }
                        #expect(rig.page.url == request.topURL && rig.page.credentialGeneration == generation)
                        #expect(throws: Never.self) { try suggestions.requireAuthority(request, in: rig.page) }
                        replied = true
                        return true
                    })
                    Issue.record("The old receiving document was accepted")
                } catch {
                    #expect(request.matchesPage, "the top page still has its original credential context")
                }
                #expect(replied && request.confirmedCrossOriginRow == nil)
                await #expect(throws: ContactAutofillError.changedPage) {
                    try await suggestions.managerFill(rowID, request: request, in: rig.page)
                }
                #expect(!audit.reads.contains(.login(.password)))
                #expect(try await rig.page.evaluateJavaScript("""
                    document.querySelector('#top').value === '' &&
                    document.querySelector('iframe').contentDocument.querySelector('input').value === ''
                    """) as? Bool == true)
            }
        }
    }

    /// The loopback fixture supplies the native selection token. The live frame, document and field IDs and geometry come from
    /// WebKit and the app's isolated-world scripts, and production validation checks them before and after the iframe navigation.
    private func withHostedRequest(
        _ rig: Rig, run: (AutofillSuggestions.Request) async throws -> Void
    ) async throws {
        let field = "<form><input type=password autocomplete=current-password></form>"
        let server = try await HTTPFixtureServer.start(routes: [
            "/": .html("<input id='top'><iframe src='/frame' width='420' height='140'></iframe>"),
            "/frame": .html(field), "/next": .html("<body id='next'>" + field),
        ])
        defer { withExtendedLifetime(server) {} }
        let page = rig.page, world = PasswordAutofill.world
        let actualTop = try server.url()
        var logicalURL = try #require(URLComponents(url: actualTop, resolvingAgainstBaseURL: false))
        logicalURL.scheme = "https"
        let top = try #require(logicalURL.url)
        rig.window.orderBack(nil)
        var receivingFrame: BrowserFrame?
        page.addScriptMessageHandler(name: "confirmationFixture", in: world) { message in
            if !message.frameInfo.isMainFrame {
                receivingFrame = message.frameInfo
            }
        }
        page.installScript(AutofillFormScript.source + AutofillSuggestionScript.source + """
            globalThis.__fixturePasswords = {
                bounds: token => token === 'fixture' ? __wsurfAutofillSuggestions.geometry(document.activeElement) : null,
                fill(token, url, fields) {
                    if (token !== 'fixture' || !fields.password || document.activeElement?.type !== 'password') return 0;
                    document.activeElement.value = fields.password;
                    return 1;
                }
            };
            const fixtureFrameBounds = __wsurfAutofillSuggestions.frameBounds;
            __wsurfAutofillSuggestions.frameBounds = origin => fixtureFrameBounds(origin.replace(/^https:/, 'http:'));
            __wsurfSend('confirmationFixture', 'ready');
            """, in: world, injectionTime: .atDocumentEnd, forMainFrameOnly: false)
        page.load(URLRequest(url: actualTop))
        try #require(await waitUntil(timeout: .seconds(8)) { receivingFrame != nil && page.url == actualTop && !page.isLoading })
        let frame = try #require(receivingFrame)
        _ = rig.window.makeFirstResponder(page)
        let facts = try await page.callAsyncJavaScript(
            """
            const field = document.querySelector('input');
            field.focus({preventScroll:true});
            const forms = __wsurfAutofillForms;
            return {documentID: forms.documentID, formID: forms.group(field)?.id, fieldID: forms.id(field),
                rect: __wsurfAutofillSuggestions.geometry(field)};
            """, arguments: [:], in: frame, contentWorld: world
        )
        let body = try #require(facts as? [String: Any])
        page.url = top
        page.hasOnlySecureContent = true
        let request = AutofillSuggestions.Request(
            page: page, context: page.context, frame: frame, token: "fixture", kind: .password,
            frameURL: top.appending(path: "frame"), topURL: top, world: world, bridge: "__fixturePasswords",
            documentID: try #require(body["documentID"] as? String), formID: try #require(body["formID"] as? String),
            fieldID: try #require(body["fieldID"] as? String), field: .password, enteredUsername: nil, typeToSearch: false, isWebAuthnField: false
        )
        let suggestions = AutofillSuggestions.shared, key = ObjectIdentifier(page)
        request.rect = try await suggestions.awaitRect(body["rect"], requestPage: page, frame: request.frame, frameURL: request.frameURL, world: world)
        suggestions.requests[key] = request
        defer { suggestions.requests[key] = nil }
        try await run(request)
    }
}
