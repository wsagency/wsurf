// SPDX-FileCopyrightText: 2026 Kavoye
// SPDX-License-Identifier: Apache-2.0 AND MIT
// Modified for WSurf by wsagency in 2026; based on Linen by Kavoye.
// Linen portions: Apache-2.0; WSurf modifications: MIT. See NOTICE.

import Foundation
import Testing
import WebKit

@testable import WSurf

@MainActor
struct PasswordAutofillScriptTests {
    private final class Sink: NSObject, WKScriptMessageHandler {
        var body: [String: Any]?
        var selections: [[String: Any]] = []
        var skips: [[String: Any]] = []
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            body = message.body as? [String: Any]
            if let body, body["action"] as? String == "select" {
                selections.append(body)
            }
            if let body, body["action"] as? String == "skip" {
                skips.append(body)
            }
        }
    }

    private func load(_ html: String, url: String = "https://login.example/") async throws -> (BrowserPage, Sink) {
        let configuration = interactiveWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let sink = Sink()
        configuration.userContentController.add(sink, contentWorld: PasswordAutofill.world, name: "wsurfPasswords")
        BrowserPage.installBridge(in: configuration.userContentController, world: PasswordAutofill.world)
        configuration.userContentController.addUserScript(WKUserScript(
            source: PasswordAutofillScript.source, injectionTime: .atDocumentStart,
            forMainFrameOnly: false, in: PasswordAutofill.world
        ))
        let context = BrowserProfileContext(profile: .privateBrowsing())
        let view = BrowserPage(webKit: WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration), context: context)
        view.loadHTMLString("<!doctype html>" + html, baseURL: URL(string: url))
        #expect(await PageSettle.untilIdle(view, timeout: .seconds(20)))
        _ = try await view.callAsyncJavaScript("globalThis.__wsurfPasswords.setEnabled(true);", arguments: [:], in: nil, contentWorld: PasswordAutofill.world)
        sink.body = nil
        return (view, sink)
    }

    private func select(in view: BrowserPage, sink: Sink, field: String = "password") async throws -> String {
        _ = try await view.callAsyncJavaScript("document.getElementById(field).focus();", arguments: ["field": field], in: nil, contentWorld: PasswordAutofill.world)
        #expect(await waitUntil { sink.body?["token"] is String })
        return try #require(sink.body?["token"] as? String)
    }

    private func fill(_ token: String, in view: BrowserPage, url: String = "https://login.example/", username: String = "ada@example.test") async throws -> Int {
        let result = try await view.callAsyncJavaScript(
            "return globalThis.__wsurfPasswords.fill(token,url,login);",
            arguments: ["token": token, "url": url, "login": ["username": username, "password": "dummy-secret"]],
            in: nil, contentWorld: PasswordAutofill.world
        )
        return try #require(result as? Int)
    }

    @Test(.boundedWebViews) func pickingAnotherGoogleLoginOpensTheSitesAccountChooserBeforeAnyPasswordIsFilled() async throws {
        let url = "https://accounts.google.com/v3/signin/challenge/pwd"
        let (page, sink) = try await load(#"""
        <button type="button" onclick="document.body.dataset.chooser='open'"><span id="profileIdentifier">ada@example.test</span></button>
        <form><input type="password" id="password" autocomplete="current-password"></form>
        """#, url: url)
        let token = try await select(in: page, sink: sink)
        #expect(sink.body?["username"] as? String == "ada@example.test")
        #expect(try await fill(token, in: page, url: url, username: "other@example.test") == PasswordAutofillScript.openedAccountChooser)
        #expect(try await page.evaluateJavaScript("password.value === '' && document.body.dataset.chooser === 'open'") as? Bool == true)
        #expect(try await fill(token, in: page, url: url, username: "ada@example.test") == 0)

        _ = try await page.evaluateJavaScript("document.getElementById('profileIdentifier').textContent = 'other@example.test'; password.blur()")
        sink.body = nil
        let next = try await select(in: page, sink: sink)
        #expect(try await fill(next, in: page, url: url, username: "other@example.test") == 1)
        #expect(try await page.evaluateJavaScript("password.value === 'dummy-secret'") as? Bool == true)
    }

    @Test(.boundedWebViews) func theSelectedUsernameMustRemainEditableForTheRestOfItsFill() async throws {
        let (page, sink) = try await load(#"""
        <form><input id="account" autocomplete="username" onchange="this.disabled = true">
        <input id="password" type="password" autocomplete="current-password"></form>
        """#)
        let token = try await select(in: page, sink: sink, field: "account")
        let count = try await page.callAsyncJavaScript(
            "return globalThis.__wsurfPasswords.fill(token, location.href, {username:'fixture',password:''});",
            arguments: ["token": token], in: nil, contentWorld: PasswordAutofill.world
        )
        #expect(count as? Int == 1)
        #expect(try await page.evaluateJavaScript("account.disabled && account.value === 'fixture'") as? Bool == true)
    }

    @Test(.boundedWebViews) func theGoogleAccountChipAcceptsTheSameEmailDomainInAnotherCase() async throws {
        let url = "https://accounts.google.com/v3/signin/challenge/pwd"
        let (page, sink) = try await load(#"""
        <span id="profileIdentifier" data-email="ada@EXAMPLE.TEST">ada@example.test</span>
        <form><input type="password" id="password" autocomplete="current-password"></form>
        """#, url: url)
        let token = try await select(in: page, sink: sink)
        #expect(sink.body?["username"] as? String == "ada@example.test")
        #expect(try await fill(token, in: page, url: url, username: "ada@Example.Test") == 1)
    }

    @Test(.boundedWebViews) func anUnidentifiedGooglePasswordChallengeKeepsTheFieldAvailableForTyping() async throws {
        let url = "https://accounts.google.com/signin/v2/challenge/pwd"
        let (page, sink) = try await load(#"<form><input type="password" id="password" autocomplete="current-password"></form>"#, url: url)
        let token = try await select(in: page, sink: sink)
        #expect(try await fill(token, in: page, url: url) == PasswordAutofillScript.differentAccount)
        #expect(try await page.evaluateJavaScript("password.value === '' && !password.disabled && !password.readOnly") as? Bool == true)
    }

    @Test(.boundedWebViews) func aGoogleAccountLinkLeavingTheSiteIsNotUsedToSwitchThePassword() async throws {
        let url = "https://accounts.google.com/v3/signin/challenge/pwd"
        let (page, sink) = try await load(#"""
        <a href="https://other.example/" onclick="event.preventDefault(); document.body.dataset.clicked='yes'">
          <span id="profileIdentifier">ada@example.test</span>
        </a><form><input type="password" id="password" autocomplete="current-password"></form>
        """#, url: url)
        let token = try await select(in: page, sink: sink)
        #expect(try await fill(token, in: page, url: url, username: "other@example.test") == PasswordAutofillScript.differentAccount)
        #expect(try await page.evaluateJavaScript("password.value === '' && !document.body.dataset.clicked") as? Bool == true)
    }

    @Test(.boundedWebViews) func aGooglePasswordFormSubmitButtonIsNeverUsedToSwitchAccounts() async throws {
        let url = "https://accounts.google.com/v3/signin/challenge/pwd"
        let (page, sink) = try await load(#"""
        <form onsubmit="event.preventDefault(); this.dataset.submitted='yes'">
          <button><span id="profileIdentifier">ada@example.test</span></button>
          <input type="password" id="password" autocomplete="current-password">
        </form>
        """#, url: url)
        let token = try await select(in: page, sink: sink)
        #expect(try await fill(token, in: page, url: url, username: "other@example.test") == PasswordAutofillScript.differentAccount)
        #expect(try await page.evaluateJavaScript("password.value === '' && !password.form.dataset.submitted") as? Bool == true)
    }

    @Test(.boundedWebViews) func aConflictingOrChangingGoogleAccountLeavesItsPasswordEmpty() async throws {
        let url = "https://accounts.google.com/v3/signin/challenge/pwd"
        let (page, sink) = try await load(#"""
        <span id="profileIdentifier" data-email="ada@example.test">other@example.test</span>
        <form><input type="password" id="password" autocomplete="current-password"></form>
        """#, url: url)
        let first = try await select(in: page, sink: sink)
        #expect(try await fill(first, in: page, url: url) == PasswordAutofillScript.differentAccount)
        #expect(try await page.evaluateJavaScript("password.value === ''") as? Bool == true)

        _ = try await page.evaluateJavaScript(#"""
        const chip = document.getElementById('profileIdentifier');
        chip.removeAttribute('data-email'); chip.textContent = 'ada@example.test';
        password.addEventListener('beforeinput', () => { chip.textContent = 'other@example.test'; }, {once:true});
        password.blur();
        """#)
        sink.body = nil
        let next = try await select(in: page, sink: sink)
        #expect(try await fill(next, in: page, url: url) == PasswordAutofillScript.differentAccount)
        #expect(try await page.evaluateJavaScript("password.value === ''") as? Bool == true)
    }

    @Test(.boundedWebViews) func fillsOnlyLoginFieldsRedactsTheirValuesAndDoesNotSubmit() async throws {
        let (view, sink) = try await load(#"""
        <form onsubmit="window.submitted=true; return false">
        <input id="username" autocomplete="username"><input id="password" type="password" autocomplete="current-password">
        <input id="hidden" type="password" style="display:none"><input id="code" autocomplete="one-time-code">
        </form><form><input id="other" type="password"></form>
        """#)
        let token = try await select(in: view, sink: sink)
        #expect(try await fill(token, in: view) == 2)
        #expect(try await view.evaluateJavaScript("username.value") as? String == "ada@example.test")
        #expect(try await view.evaluateJavaScript("password.value") as? String == "dummy-secret")
        #expect(try await view.evaluateJavaScript("hidden.value+code.value+other.value") as? String == "")
        #expect(try await view.evaluateJavaScript("!!window.submitted") as? Bool == false)
        let observation = await PageDriver.readRenderedPage(view)
        #expect(!observation.contains("dummy-secret"))
        #expect(!observation.contains("ada@example.test"))
        #expect(try await fill(token, in: view) == 0)
    }

    @Test(.boundedWebViews) func neverOffersSavedLoginsForRegistration() async throws {
        let (view, sink) = try await load(#"""
        <form><input id="username" autocomplete="username" value="ada">
        <input id="password" type="password" autocomplete="new-password" value="new-secret">
        <input id="confirmation" type="password" autocomplete="new-password" value="different"></form>
        """#)
        _ = try await view.callAsyncJavaScript("password.focus();", arguments: [:], in: nil, contentWorld: PasswordAutofill.world)
        #expect(sink.body?["token"] as? String == nil)
        #expect(try await fill(UUID().uuidString, in: view) == 0)
    }

    @Test(.boundedWebViews) func refusesChangedURLAndPageCannotAccessBridgeOrForgeSave() async throws {
        let (view, sink) = try await load(#"""
        <form id="form"><input id="username" autocomplete="username"><input id="password" type="password"></form>
        """#)
        #expect(try await view.evaluateJavaScript("typeof globalThis.__wsurfPasswords") as? String == "undefined")
        _ = try await view.evaluateJavaScript("form.dispatchEvent(new SubmitEvent('submit', {bubbles:true}));")
        #expect(sink.body == nil)
        let token = try await select(in: view, sink: sink)
        _ = try await view.evaluateJavaScript("history.pushState({},'', '/changed');")
        #expect(try await fill(token, in: view) == 0)
    }

    @Test(.boundedWebViews) func disabledManagerCannotFillCredentials() async throws {
        let (view, sink) = try await load(#"<form><input id="username" autocomplete="username"><input id="password" type="password" value="dummy-secret"></form>"#)
        let token = try await select(in: view, sink: sink)
        _ = try await view.callAsyncJavaScript("globalThis.__wsurfPasswords.setEnabled(false);", arguments: [:], in: nil, contentWorld: PasswordAutofill.world)
        #expect(try await fill(token, in: view) == 0)

    }

    @Test(.boundedWebViews) func refusesFormsThatSendPasswordsToAnotherOrigin() async throws {
        let (view, sink) = try await load(#"""
        <form action="https://other.example/post"><input id="username" autocomplete="username"><input id="password" type="password"></form>
        """#)
        _ = try await view.callAsyncJavaScript("password.focus();", arguments: [:], in: nil, contentWorld: PasswordAutofill.world)
        #expect(try await fill(UUID().uuidString, in: view) == 0)
        #expect(sink.body?["token"] as? String == nil)
    }

    /// Focuses a field and returns the skips the script posts once its selection gives up (after about a second), after waiting a
    /// little longer for a second one that must not come.
    private func skips(
        afterFocusing id: String = "password", waiting: Duration = .seconds(5), in view: BrowserPage, sink: Sink
    ) async throws -> [[String: Any]] {
        _ = try await view.callAsyncJavaScript("document.getElementById(id).focus();", arguments: ["id": id], in: nil, contentWorld: PasswordAutofill.world)
        _ = await waitUntil(timeout: waiting) { !sink.skips.isEmpty }
        _ = try await view.callAsyncJavaScript("await new Promise(resolve => setTimeout(resolve, 600));", arguments: [:], in: nil, contentWorld: PasswordAutofill.world)
        return sink.skips
    }

    /// What a skip may carry: its action and one fixed reason, nothing of the page (no name, value, label or address).
    private func expectOnlyReason(_ reason: String, in skips: [[String: Any]]) {
        #expect(skips.count == 1)
        #expect(Set(skips.first?.keys.map { $0 } ?? []) == ["action", "reason"])
        #expect(skips.first?["action"] as? String == "skip")
        #expect(skips.first?["reason"] as? String == reason)
    }

    @Test(.boundedWebViews) func aRefusedUnsafeFormPostsOneSkipWithReasonFormUnsafe() async throws {
        let (view, sink) = try await load(#"""
        <form action="https://other.example/post" id="secret-form-name"><input id="username" name="ada@example.test" autocomplete="username" value="dummy-user">
        <input id="password" type="password" value="dummy-secret" placeholder="dummy-placeholder"></form>
        """#)
        let skips = try await skips(in: view, sink: sink)
        expectOnlyReason("formUnsafe", in: skips)
        #expect(sink.selections.isEmpty)
    }

    @Test(.boundedWebViews) func aNewPasswordFieldOnlyOffersTheGenerator() async throws {
        let (view, sink) = try await load(#"""
        <form><input id="username" autocomplete="username"><input id="password" type="password" autocomplete="new-password"></form>
        """#)
        let token = try await select(in: view, sink: sink)
        #expect(sink.body?["generatorOnly"] as? Bool == true)
        #expect(sink.skips.isEmpty)
        #expect(try await fill(token, in: view) == 0)
        #expect(try await view.evaluateJavaScript("document.getElementById('password').value") as? String == "")
    }

    @Test(.boundedWebViews) func aLoginFieldOfTheWrongShapePostsFormShape() async throws {
        let (view, sink) = try await load(#"""
        <form><input id="username" autocomplete="username"><input id="password" type="password" autocomplete="current-password">
        <input type="password" autocomplete="current-password"></form>
        """#)
        expectOnlyReason("formShape", in: try await skips(in: view, sink: sink))
        #expect(sink.selections.isEmpty)
    }

    @Test(.boundedWebViews) func aLoginFieldWhilePasswordFillingIsOffPostsDisabled() async throws {
        let (view, sink) = try await load(#"<form><input id="username" autocomplete="username"><input id="password" type="password"></form>"#)
        _ = try await view.callAsyncJavaScript("globalThis.__wsurfPasswords.setEnabled(false);", arguments: [:], in: nil, contentWorld: PasswordAutofill.world)
        expectOnlyReason("disabled", in: try await skips(in: view, sink: sink))
    }

    @Test(.boundedWebViews) func aFieldThatNeverBecomesReadyPostsNotVisible() async throws {
        let (view, sink) = try await load(#"<form><input id="username" autocomplete="username"><input id="password" type="password" style="opacity:0"></form>"#)
        expectOnlyReason("notVisible", in: try await skips(in: view, sink: sink))
    }

    @Test(.boundedWebViews) func anOrdinaryFieldAndAnOfferedLoginPostNoSkip() async throws {
        let (view, sink) = try await load(#"""
        <input id="search" type="text" name="q"><form><input id="username" autocomplete="username"><input id="password" type="password"></form>
        """#)
        #expect(try await skips(afterFocusing: "search", waiting: .seconds(1.5), in: view, sink: sink).isEmpty)
        _ = try await select(in: view, sink: sink)
        _ = try await view.callAsyncJavaScript("await new Promise(resolve => setTimeout(resolve, 1400));", arguments: [:], in: nil, contentWorld: PasswordAutofill.world)
        #expect(sink.skips.isEmpty, "a field that was offered a dropdown reports no refusal")
    }

    @Test(.boundedWebViews, arguments: [##"action="#x""##, ""])
    func refusesFormsWhoseBaseMovesTheirActionToAnotherOrigin(attribute: String) async throws {
        let (view, sink) = try await load(#"""
        <base href="https://other.example/">
        <form \#(attribute)><input id="username" autocomplete="username"><input id="password" type="password"></form>
        """#)
        _ = try await view.callAsyncJavaScript("password.focus();", arguments: [:], in: nil, contentWorld: PasswordAutofill.world)
        #expect(try await fill(UUID().uuidString, in: view) == 0)
        #expect(sink.body?["token"] as? String == nil)
        #expect(try await view.evaluateJavaScript("username.value + password.value") as? String == "")
    }

    @Test(.boundedWebViews, arguments: [
        #"<form><input id="username" autocomplete="username"><input id="password" type="password"><button formaction="https://other.example/post">Go</button></form>"#,
        #"<form id="login"><input id="username" autocomplete="username"><input id="password" type="password"></form><button form="login" formaction="https://other.example/post">Go</button>"#,
    ])
    func refusesFormsWhoseSubmitButtonLeavesTheOrigin(markup: String) async throws {
        let (view, sink) = try await load(markup)
        _ = try await view.callAsyncJavaScript("password.focus();", arguments: [:], in: nil, contentWorld: PasswordAutofill.world)
        #expect(try await fill(UUID().uuidString, in: view) == 0)
        #expect(sink.body?["token"] as? String == nil)
        #expect(try await view.evaluateJavaScript("username.value + password.value") as? String == "")
    }

    @Test(.boundedWebViews) func componentInputsUseTheirOuterFormAndHostMetadata() async throws {
        let (view, sink) = try await load(#"""
        <form id="login" autocomplete="off" onsubmit="window.submitted=true; return false">
          <login-input id="account" name="username" autocomplete="username">
            <template shadowrootmode="open"><input type="text"></template>
          </login-input>
          <login-input id="secret" name="password" autocomplete="current-password">
            <template shadowrootmode="open"><input type="password"></template>
          </login-input>
        </form>
        <form><input id="other" type="password"></form>
        """#)
        _ = try await view.callAsyncJavaScript(
            "document.getElementById('secret').shadowRoot.querySelector('input').focus();",
            arguments: [:], in: nil, contentWorld: PasswordAutofill.world
        )
        #expect(await waitUntil { sink.body?["token"] is String })
        let token = try #require(sink.body?["token"] as? String)
        #expect(try await fill(token, in: view) == 2)
        #expect(try await view.evaluateJavaScript("account.shadowRoot.querySelector('input').value") as? String == "ada@example.test")
        #expect(try await view.evaluateJavaScript("secret.shadowRoot.querySelector('input').value") as? String == "dummy-secret")
        #expect(try await view.evaluateJavaScript("other.value") as? String == "")
        #expect(try await view.evaluateJavaScript("!!window.submitted") as? Bool == false)
    }

    @Test(.boundedWebViews) func hiddenComponentHostNeverQualifiesForPasswordFilling() async throws {
        let (view, sink) = try await load(#"""
        <form><input id="password" type="password" autocomplete="current-password">
          <login-input id="hidden-account" autocomplete="username" style="visibility:hidden">
            <template shadowrootmode="open"><input type="text" style="visibility:visible"></template>
          </login-input>
        </form>
        """#)
        let token = try await select(in: view, sink: sink)
        #expect(try await fill(token, in: view) == 1)
        #expect(try await view.evaluateJavaScript("document.getElementById('hidden-account').shadowRoot.querySelector('input').value") as? String == "")
    }

    @Test(.boundedWebViews) func movingFocusInvalidatesTheSuggestedLogin() async throws {
        let (view, sink) = try await load(#"<form><input id="password" type="password"><input id="other" autocomplete="one-time-code"></form>"#)
        let token = try await select(in: view, sink: sink)
        _ = try await view.evaluateJavaScript("other.focus();")
        #expect(try await fill(token, in: view) == 0)
        #expect(try await view.evaluateJavaScript("password.value + other.value") as? String == "")
    }

    @Test(.boundedWebViews) func usernameFirstStepFillsOnlyTheAccountWithoutSubmitting() async throws {
        let (view, sink) = try await load(#"<form onsubmit="window.submitted=true; return false"><input id="password" autocomplete="username"><button>Continue</button></form>"#)
        let token = try await select(in: view, sink: sink)
        #expect(try await fill(token, in: view) == 1)
        #expect(try await view.evaluateJavaScript("password.value") as? String == "ada@example.test")
        #expect(try await view.evaluateJavaScript("!!window.submitted") as? Bool == false)
    }

    @Test(.boundedWebViews, arguments: [false, true])
    func offersPasswordOnFirstFocusAfterUsernameStep(moving: Bool) async throws {
        let (view, sink) = try await load(#"""
        <form id="login"><input id="password" autocomplete="username"><button id="next" type="button">Next</button></form>
        <script>
          next.onclick = () => {
            login.innerHTML = '<input id="password" type="password" autocomplete="current-password">';
            const field = document.getElementById('password');
            if (!window.moving) field.style.opacity = '0';
            field.focus();
            for (let tick = 1; tick <= 8; tick++) {
              setTimeout(() => {
                if (window.moving) field.style.transform = `translateY(${tick * 10}px)`;
                if (tick === 8) {
                  field.style.opacity = '1';
                  window.stepReady = true;
                }
              }, tick * 30);
            }
          };
        </script>
        """#)
        _ = try await select(in: view, sink: sink)
        sink.selections = []
        _ = try await view.callAsyncJavaScript(
            "window.moving = moving; document.getElementById('next').click();",
            arguments: ["moving": moving], in: nil, contentWorld: .page
        )
        #expect(try await waitUntil(timeout: .seconds(3)) {
            try await view.evaluateJavaScript("window.stepReady === true") as? Bool == true && !sink.selections.isEmpty
        })
        let selection = try #require(sink.selections.first)
        let rect = try #require(selection["rect"] as? [String: Double])
        let top = try #require(try await view.evaluateJavaScript("password.getBoundingClientRect().y") as? Double)
        #expect(abs((rect["y"] ?? -1) - top) < 1)
        #expect(sink.selections.count == 1)
        let token = try #require(selection["token"] as? String)
        #expect(try await fill(token, in: view) == 1)
        #expect(try await view.evaluateJavaScript("password.value") as? String == "dummy-secret")
    }

    @Test(.boundedWebViews) func leavingThePasswordFieldCancelsItsPendingSuggestions() async throws {
        let (view, sink) = try await load(#"""
        <form><input id="password" type="password" style="opacity:0"><input id="other" autocomplete="one-time-code"></form>
        """#)
        _ = try await view.evaluateJavaScript("password.focus(); other.focus(); password.style.opacity = '1';")
        _ = try await view.callAsyncJavaScript(
            "await new Promise(resolve => setTimeout(resolve, 1200));", arguments: [:], in: nil, contentWorld: .page
        )
        #expect(sink.selections.isEmpty)
        let token = try await select(in: view, sink: sink)
        #expect(try await fill(token, in: view) == 1)
    }

    @Test(.boundedWebViews, arguments: ["disabled", "expired", "dismissed", "typing"])
    func cancelledOrExpiredFocusDoesNotOpenSuggestionsWhenTheFieldAppears(reason: String) async throws {
        let (view, sink) = try await load(#"<input id="password" type="password" style="opacity:0">"#)
        let typed = try await view.callAsyncJavaScript(
            """
            const field = document.getElementById('password');
            field.focus();
            let typed = false;
            if (reason === 'disabled') globalThis.__wsurfPasswords.setEnabled(false);
            else if (reason === 'expired') await new Promise(resolve => setTimeout(resolve, 1200));
            else if (reason === 'dismissed') field.dispatchEvent(new Event('contextmenu', {bubbles:true}));
            else {
              field.addEventListener('input', event => { typed = event.isTrusted; }, {once:true});
              document.execCommand('insertText', false, 'a');
            }
            field.style.opacity = '1';
            await new Promise(resolve => setTimeout(resolve, 1200));
            return typed;
            """,
            arguments: ["reason": reason], in: nil, contentWorld: PasswordAutofill.world
        )
        if reason == "typing" { #expect(typed as? Bool == true) }
        #expect(sink.selections.isEmpty)
    }

    @Test(.boundedWebViews) func mutationsAloneDoNotStartSuggestions() async throws {
        let (view, sink) = try await load(#"<div id="fields"></div>"#)
        _ = try await view.callAsyncJavaScript(
            """
            document.getElementById('fields').innerHTML = '<input id="password" type="password">';
            await new Promise(resolve => setTimeout(resolve, 1200));
            """, arguments: [:], in: nil, contentWorld: .page
        )
        #expect(sink.selections.isEmpty)
        let token = try await select(in: view, sink: sink)
        #expect(try await fill(token, in: view) == 1)
    }

    @Test(.boundedWebViews) func recognizesAFormlessAccountStepWithWebAuthnMetadata() async throws {
        let (view, sink) = try await load(#"""
        <div id="sign_in_form"><div><div><div><div><input id="password" autocomplete="username webauthn"></div></div></div></div>
          <button type="submit">Continue</button><button>Sign in with Passkey</button>
        </div>
        <div><input id="unrelated" autocomplete="username"><button>Continue</button></div>
        """#)
        let token = try await select(in: view, sink: sink)
        #expect(try await fill(token, in: view) == 1)
        #expect(try await view.evaluateJavaScript("password.value") as? String == "ada@example.test")
        #expect(try await view.evaluateJavaScript("unrelated.value") as? String == "")
    }

    @Test(.boundedWebViews) func recognizesAFormlessPasswordStepWithoutMergingAnotherLogin() async throws {
        let (view, sink) = try await load(#"""
        <div><input id="password" type="password" autocomplete="current-password"><button>Sign In</button></div>
        <div><input id="unrelated" type="password"><button>Sign In</button></div>
        """#)
        let token = try await select(in: view, sink: sink)
        #expect(try await fill(token, in: view) == 1)
        #expect(try await view.evaluateJavaScript("password.value") as? String == "dummy-secret")
        #expect(try await view.evaluateJavaScript("unrelated.value") as? String == "")
    }

    @Test(.boundedWebViews) func standalonePasswordDoesNotRequireAFormOrSubmitButton() async throws {
        let (view, sink) = try await load(#"<input id="password" type="password">"#)
        let token = try await select(in: view, sink: sink)
        #expect(try await fill(token, in: view) == 1)
        #expect(try await view.evaluateJavaScript("password.value") as? String == "dummy-secret")
    }

    @Test(.boundedWebViews) func unlabelledComponentFieldsShareOwnershipWithoutEnglishActions() async throws {
        let (view, sink) = try await load(#"""
        <section>
          <div><input id="account"></div>
          <div><input id="password" type="password"><button type="button" aria-pressed="false">👁</button></div>
          <button type="button">Continuer</button>
        </section>
        <section><input id="unrelated" type="password"><button>Weiter</button></section>
        """#)
        let token = try await select(in: view, sink: sink)
        #expect(try await fill(token, in: view) == 2)
        #expect(try await view.evaluateJavaScript("account.value") as? String == "ada@example.test")
        #expect(try await view.evaluateJavaScript("unrelated.value") as? String == "")
    }

    @Test(.boundedWebViews) func disabledPasswordStillBlocksSubmissionCompletion() async throws {
        let (view, _) = try await load(#"<form><input id="password" type="password" disabled></form>"#)
        let result = try await view.callAsyncJavaScript(
            "return globalThis.__wsurfAutofillForms.summary().passwords;", arguments: [:],
            in: nil, contentWorld: PasswordAutofill.world
        )
        #expect(result as? Int == 1)
    }

    private func fillCode(_ token: String, in view: BrowserPage) async throws -> Int {
        let result = try await view.callAsyncJavaScript(
            "return globalThis.__wsurfPasswords.fill(token,url,login);",
            arguments: ["token": token, "url": "https://login.example/", "login": ["code": "123456"]],
            in: nil, contentWorld: PasswordAutofill.world
        )
        return try #require(result as? Int)
    }

    @Test(.boundedWebViews) func aLoneVerificationCodeIsFilledWithoutSubmitting() async throws {
        let (view, sink) = try await load(#"<form onsubmit="window.submitted=true; return false"><input id="password" autocomplete="one-time-code"><button>Verify</button></form>"#)
        let token = try await select(in: view, sink: sink)
        #expect(sink.body?["field"] as? String == "totp")
        #expect(try await fillCode(token, in: view) == 1)
        #expect(try await view.evaluateJavaScript("password.value") as? String == "123456")
        #expect(try await view.evaluateJavaScript("window.submitted === true") as? Bool == false)
        #expect(try await fillCode(token, in: view) == 0, "a token is used once")
    }

    @Test(.boundedWebViews) func aCodeNeverLandsInAGroupThatHasAPassword() async throws {
        let (view, sink) = try await load(#"<form><input id="code" autocomplete="one-time-code"><input id="password" type="password"></form>"#)
        let token = try await select(in: view, sink: sink)
        #expect(sink.body?["field"] as? String == "password")
        #expect(try await fillCode(token, in: view) == 0)
        #expect(try await view.evaluateJavaScript("code.value + password.value") as? String == "")
    }

    @Test(.boundedWebViews) func selectReportsTheFieldKind() async throws {
        let (view, sink) = try await load(#"""
        <form><input id="username" autocomplete="username"><input id="password" type="password" autocomplete="current-password"></form>
        <form><input id="code" autocomplete="one-time-code"></form>
        """#)
        for (id, kind) in [("username", "username"), ("password", "current-password"), ("code", "one-time-code")] {
            sink.selections = []
            _ = try await view.callAsyncJavaScript("document.getElementById(id).focus();", arguments: ["id": id], in: nil, contentWorld: PasswordAutofill.world)
            #expect(await waitUntil { !sink.selections.isEmpty }, "\(id) is offered suggestions")
            #expect(sink.selections.last?["kind"] as? String == kind, "\(id) reports its kind, which decides whether typing may start a search")
        }
    }
}
