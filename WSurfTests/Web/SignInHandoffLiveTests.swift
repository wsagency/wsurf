// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import Foundation
import Testing
import WebKit

@testable import WSurf

/// The whole flow on loopback servers: an app and its SSO service in Chromium set their state cookies, a provider that only WebKit
/// may load sends the callback back, and each callback accepts it only if its cookie arrives. Cookies ignore ports, so the three
/// roles are three hosts of one server: the app `localhost`, the SSO service `127.0.0.1`, the provider `[::1]`.
/// In the OOP lane (`Tools/run-chromium-oop-tests.sh SignInHandoffLiveTests`) the Chromium half runs in the service, whose
/// cookies are read the same way.
@MainActor
@Suite(.serialized)
struct SignInHandoffLiveTests {
    private typealias Response = HTTPFixtureServer.Response

    init() {
        #if DEBUG
        // As `ChromiumOOPPageTests`: before any Chromium start of this host. Without the service the override changes nothing.
        ChromiumOOP.testOverride = true
        #endif
    }

    nonisolated final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [String] = []

        func record(_ request: HTTPFixtureServer.Request) {
            guard !request.method.isEmpty, request.path != "/favicon.ico" else { return }
            lock.withLock { seen.append(request.path) }
        }

        var paths: [String] {
            lock.withLock { seen }
        }
    }

    private nonisolated static func redirect(_ location: String, setting cookie: String? = nil) -> Response {
        var headers = ["Location": location, "Cache-Control": "no-store"]
        headers["Set-Cookie"] = cookie
        return Response(status: "302 Found", headers: headers, body: Data())
    }

    private nonisolated static func page(_ title: String) -> Response {
        .html("<!doctype html><title>\(title)</title><p>\(title)</p>", headers: ["Cache-Control": "no-store"])
    }

    private nonisolated static func encoded(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? text
    }

    private nonisolated static func respond(_ log: Log) -> @Sendable (HTTPFixtureServer.Request) -> Response? {
        { request in
            log.record(request)
            let port = request.headers["host"]?.split(separator: ":").last.map(String.init) ?? ""
            let app = "http://localhost:\(port)"
            let sso = "http://127.0.0.1:\(port)"
            let provider = "http://[::1]:\(port)"
            let cookies = request.headers["cookie"] ?? ""
            switch request.path {
            case "/app/home":
                return page("App")
            case "/app/session":
                return .html("<!doctype html><title>App</title>", headers: [
                    "Cache-Control": "no-store", "Set-Cookie": "oauth_csrf=csrf-1; Path=/; HttpOnly; SameSite=Lax",
                ])
            case "/app/start":
                return redirect("\(sso)/sso/authorize", setting: "oauth_csrf=csrf-1; Path=/; HttpOnly; SameSite=Lax")
            case "/app/oauth":
                let callback = encoded("\(app)/app/callback")
                return redirect("\(provider)/provider/to-app?client_id=fixture&response_type=code&redirect_uri=\(callback)",
                                setting: "oauth_csrf=csrf-1; Path=/; HttpOnly; SameSite=Lax")
            case "/app/direct":
                return redirect("\(provider)/provider/to-app?redirect_uri=\(encoded("\(app)/app/callback"))",
                                setting: "oauth_csrf=csrf-1; Path=/; HttpOnly; SameSite=Lax")
            case "/sso/authorize":
                return redirect("\(provider)/provider/to-sso?redirect_uri=\(encoded("\(sso)/sso/callback"))&state=s",
                                setting: "authentik_session=sso-1; Path=/; HttpOnly")
            case "/provider/to-sso":
                return redirect("\(sso)/sso/callback?state=s&code=p")
            case "/provider/to-app":
                return redirect("\(app)/app/callback?code=p", setting: "provider_session=g-1; Path=/; HttpOnly")
            case "/sso/callback":
                return cookies.contains("authentik_session=sso-1") ? redirect("\(app)/app/callback?code=s") : page("SSO rejected")
            case "/app/callback":
                guard cookies.contains("oauth_csrf=csrf-1") else { return page("CSRF rejected") }
                return .html("<!doctype html><title>Signed in</title><p>Signed in</p>", headers: [
                    "Cache-Control": "no-store", "Set-Cookie": "app_session=live-1; Path=/; HttpOnly; SameSite=Lax",
                ])
            case "/app/whoami":
                return page(cookies.contains("app_session=live-1") ? "Signed in" : "Signed out")
            default:
                return nil
            }
        }
    }

    @Test(.boundedWebViews, arguments: [BrowserEngine.chromium, .webKit])
    func oauthKeepsTheOriginalPageDespiteADifferentProviderPreference(engine: BrowserEngine) async throws {
        let log = Log()
        try await LiveWindowRig.with(engine: engine, respond: Self.respond(log)) { rig in
            let port = try #require(rig.server.port).rawValue
            let app = "http://localhost:\(port)"
            let provider = "http://[::1]:\(port)"
            let other: BrowserEngine = engine == .chromium ? .webKit : .chromium
            rig.browser.sitePermissions.setEngine(engine, for: app)
            rig.browser.sitePermissions.setEngine(other, for: provider)
            let home = try #require(URL(string: "\(app)/app/home"))
            let tab = rig.browser.newTab(url: home)
            let original = tab.page
            original.ignoresWindowOcclusion = true
            try #require(await waitUntil(timeout: .seconds(30)) { original.url == home && !original.isLoading })
            try #require(tab.loadedEngine == engine && tab.engineOverride == nil)
            tab.load(try #require(URL(string: "\(app)/app/oauth")))
            let done = try #require(URL(string: "\(app)/app/callback?code=p"))
            try #require(await waitUntil(timeout: .seconds(30)) {
                tab.page !== original || (tab.page.url == done && !tab.page.isLoading)
            }, "requests: \(log.paths)")
            try #require(tab.page === original, "the provider bounced the sign-in out of \(engine)")
            #expect(try await tab.page.evaluateJavaScript("document.title") as? String == "Signed in")
            #expect(log.paths.filter { $0 == "/provider/to-app" }.count == 1)
            #expect(tab.openSignInMirror == nil)
            let direct = try #require(URL(string: "\(provider)/app/home"))
            tab.load(direct, byPerson: true)
            _ = await tab.waitForPendingNavigation()
            #expect(tab.loadedEngine == other)
        }
    }

    @Test(.boundedWebViews, arguments: [true, false])
    func aChromiumSignInCompletesThroughTheWebKitProvider(throughSSO: Bool) async throws {
        let log = Log()
        try await LiveWindowRig.with(engine: .chromium, respond: Self.respond(log)) { rig in
            let port = try #require(rig.server.port).rawValue
            let app = "http://localhost:\(port)"
            let provider = "http://[::1]:\(port)"
            rig.browser.sitePermissions.setEngine(.chromium, for: app)
            try await SitePermissions.withWebKitOnlyOriginForTesting(provider) {
                let home = try #require(URL(string: "\(app)/app/home"))
                let tab = rig.browser.newTab(url: home, engine: .chromium)
                tab.page.ignoresWindowOcclusion = true
                try #require(await waitUntil(timeout: .seconds(60)) { tab.page.url == home && !tab.page.isLoading })
                let chromium = try #require(tab.page.chromium)
                if ChromiumOOP.latch.mode == .outOfProcess {
                    #expect(chromium.remote != nil, "the OOP lane reads the service's cookies")
                }
                // The attributes a plain HTTP fixture cannot set, and cookies that must stay in Chromium.
                let expires = (Date().timeIntervalSince1970 + 3600).rounded()
                for params: [String: Any] in [
                    ["name": "__Host-flow", "value": "h", "url": "https://localhost/", "secure": true],
                    ["name": "sso_none", "value": "n", "url": "https://127.0.0.1/", "secure": true, "httpOnly": true, "sameSite": "None", "expires": expires],
                    ["name": "sso_strict", "value": "s", "url": "https://127.0.0.1/", "sameSite": "Strict"],
                    ["name": "elsewhere", "value": "e", "url": "https://elsewhere.test/"],
                    ["name": "provider_own", "value": "p", "url": "https://[::1]/"],
                ] {
                    _ = try await chromium.command("Network.setCookie", params: params)
                }

                let start = try #require(URL(string: "\(app)/app/\(throughSSO ? "start" : "direct")"))
                let done = try #require(URL(string: "\(app)/app/callback?code=\(throughSSO ? "s" : "p")"))
                tab.load(start)
                let finished = await waitUntil(timeout: .seconds(60)) {
                    tab.loadedEngine == .webKit && tab.page.url == done && !tab.page.isLoading
                }
                try #require(finished, "requests: \(log.paths)")
                #expect(try await tab.page.evaluateJavaScript("document.title") as? String == "Signed in", "requests: \(log.paths)")
                #expect(tab.signInEngine == .webKit)
                #expect(log.paths.filter { $0.hasPrefix("/provider/") }.count == 1, "the provider is asked once, by WebKit")

                let stored = Dictionary(await tab.dataStore.httpCookieStore.allCookies().map { ($0.name, $0) }) { first, _ in first }
                let csrf = try #require(stored["oauth_csrf"])
                #expect(csrf.domain == "localhost" && csrf.isHTTPOnly && csrf.sameSitePolicy == .sameSiteLax)
                let host = try #require(stored["__Host-flow"])
                #expect(host.domain == "localhost" && host.path == "/" && host.isSecure)
                #expect(stored["elsewhere"] == nil && stored["provider_own"] == nil)
                #expect(tab.engineOverride == .chromium)
                let deadline = try #require(tab.signInChainDeadline)
                tab.signInClock = { deadline }
                #expect(tab.preferredEngine(for: done) == .chromium)
                if throughSSO {
                    #expect(try #require(stored["authentik_session"]).isHTTPOnly)
                    let none = try #require(stored["sso_none"])
                    #expect(none.isSecure && none.isHTTPOnly && SignInHandoffTests.isNone(none.sameSitePolicy))
                    #expect(none.expiresDate?.timeIntervalSince1970.rounded() == expires)
                    let strict = try #require(stored["sso_strict"])
                    #expect(strict.isSessionOnly && strict.sameSitePolicy == .sameSiteStrict)
                } else {
                    // The SSO host was not part of this flow: its Chromium cookies stay there.
                    #expect(stored["sso_none"] == nil && stored["sso_strict"] == nil)
                }
            }
        }
    }

    /// The way back. The person set the app to Chromium, the provider finishes the sign-in in WebKit, and the tab stays there.
    /// Once it shows the app's page, the app's own cookies are in Chromium too, with their attributes, and the app's next tab
    /// opens in Chromium signed in. No other website's WebKit cookies move: not the provider's, not one a page could name.
    /// Out of process only a tab reaches Chromium's cookies, so without one open there is nothing to check.
    @Test(.boundedWebViews, arguments: [true, false])
    func aWebKitSignInReachesTheWebsitesChromium(withAChromiumTabOpen: Bool) async throws {
        guard withAChromiumTabOpen || ChromiumOOP.latch.mode != .outOfProcess else { return }
        let log = Log()
        try await LiveWindowRig.with(engine: .chromium, respond: Self.respond(log)) { rig in
            let port = try #require(rig.server.port).rawValue
            let app = "http://localhost:\(port)"
            let provider = "http://[::1]:\(port)"
            rig.browser.sitePermissions.setEngine(.chromium, for: app)
            try await SitePermissions.withWebKitOnlyOriginForTesting(provider) {
                let home = try #require(URL(string: "\(app)/app/home"))
                if withAChromiumTabOpen {
                    let other = rig.browser.newTab(url: home)
                    other.page.ignoresWindowOcclusion = true
                    try #require(await waitUntil(timeout: .seconds(60)) { other.page.url == home && !other.page.isLoading })
                }
                let tab = rig.browser.newTab(url: home)
                tab.page.ignoresWindowOcclusion = true
                try #require(await waitUntil(timeout: .seconds(60)) { tab.page.url == home && !tab.page.isLoading })
                try #require(tab.loadedEngine == .chromium)
                // WebKit cookies of websites that are no part of this page: a Google session as WebKit holds it (a Secure domain
                // cookie, a host-only `__Host-` one, a sibling host's) and an unrelated website. And a Secure one of the app.
                let webKit = tab.dataStore.httpCookieStore
                let expires = (Date().timeIntervalSince1970 + 3600).rounded()
                for properties: [HTTPCookiePropertyKey: Any] in [
                    [.name: "SID", .domain: ".google.com", .secure: "TRUE", .expires: Date(timeIntervalSince1970: expires)],
                    [.name: "__Host-GAPS", .domain: "accounts.google.com", .secure: "TRUE", HTTPCookiePropertyKey("HttpOnly"): "TRUE"],
                    [.name: "OSID", .domain: "mail.google.com", .secure: "TRUE", .sameSitePolicy: HTTPCookieStringPolicy.sameSiteStrict],
                    [.name: "elsewhere", .domain: "elsewhere.test"],
                    [.name: "__Host-app", .domain: "localhost", .secure: "TRUE"],
                ] {
                    await webKit.setCookie(try #require(HTTPCookie(properties: [.value: "w", .path: "/"].merging(properties) { _, new in new })))
                }

                let done = try #require(URL(string: "\(app)/app/callback?code=p"))
                tab.load(try #require(URL(string: "\(app)/app/direct")))
                let finished = await waitUntil(timeout: .seconds(60)) {
                    tab.loadedEngine == .webKit && tab.page.url == done && !tab.page.isLoading
                }
                try #require(finished, "requests: \(log.paths)")
                #expect(try await tab.page.evaluateJavaScript("document.title") as? String == "Signed in", "requests: \(log.paths)")

                func chromium(_ name: String, host: String) async -> SiteCookie? {
                    await SiteCookies.list(host: host, context: tab.context).cookies.first { $0.engine == .chromium && $0.name == name }
                }
                try #require(await waitUntil(timeout: .seconds(30), tick: .milliseconds(200)) {
                    await chromium("__Host-app", host: "localhost") != nil
                }, "the app's cookies never reached Chromium")
                let session = try #require(await chromium("app_session", host: "localhost"))
                #expect(session.value == "live-1" && session.domain == "localhost" && session.isHTTPOnly && session.sameSite == "Lax")
                #expect(session.expiresDate == nil, "a session cookie stays one")
                let own = try #require(await chromium("__Host-app", host: "localhost"))
                #expect(own.domain == "localhost" && own.isSecure && own.path == "/" && own.sameSite == nil, "never looser than set")
                #expect(await chromium("provider_session", host: "::1") == nil, "the provider's session stays in WebKit")
                #expect(await chromium("SID", host: "accounts.google.com") == nil, "no other website's cookies move")
                #expect(await chromium("elsewhere", host: "elsewhere.test") == nil)
                #expect(tab.signInEngine == .webKit && tab.loadedEngine == .webKit, "the tab itself stays in WebKit")
                #expect(tab.signInMirrorOrigin == nil, "once per sign-in")

                let whoami = try #require(URL(string: "\(app)/app/whoami"))
                let next = rig.browser.newTab(url: whoami)
                next.page.ignoresWindowOcclusion = true
                try #require(await waitUntil(timeout: .seconds(60)) { next.page.url == whoami && !next.page.isLoading })
                #expect(next.loadedEngine == .chromium)
                #expect(try await next.page.evaluateJavaScript("document.title") as? String == "Signed in", "requests: \(log.paths)")

                // A website with sibling hosts, as a Google service's page would name it: the whole website moves, each cookie
                // as it was.
                #expect(await SignInCookieHandoff.mirror(origin: "https://mail.google.com", context: tab.context, from: webKit) == 3)
                let sid = try #require(await chromium("SID", host: "mail.google.com"))
                #expect(sid.domain == ".google.com" && sid.isSecure && sid.sameSite == nil)
                #expect(sid.expiresDate?.timeIntervalSince1970.rounded() == expires)
                let gaps = try #require(await chromium("__Host-GAPS", host: "accounts.google.com"))
                #expect(gaps.domain == "accounts.google.com" && gaps.isSecure && gaps.isHTTPOnly && gaps.path == "/")
                #expect(await chromium("__Host-GAPS", host: "mail.google.com") == nil, "a host-only cookie stays host-only")
                #expect(await chromium("OSID", host: "mail.google.com")?.sameSite == "Strict")
                #expect(await chromium("elsewhere", host: "elsewhere.test") == nil)

                // Another sign-in in the same tab is copied again.
                tab.noteNavigation(to: try #require(URL(string: "\(provider)/provider/to-app")), startedByUser: false)
                #expect(tab.signInMirrorOrigin == SitePermissions.origin(for: done))
            }
        }
    }

    /// A same-profile child continues the Chromium app's sign-in, even through SSO or a previously used Peek.
    @Test(.boundedWebViews, arguments: ["popup", "peek", "reusedPeek", "window", "ssoWindow", "private"])
    func aChromiumPopupToTheProviderCarriesTheAppsCookie(openIn: String) async throws {
        let log = Log()
        try await LiveWindowRig.with(engine: .chromium, respond: Self.respond(log)) { rig in
            let port = try #require(rig.server.port).rawValue
            let app = "http://localhost:\(port)"
            let provider = "http://[::1]:\(port)"
            rig.browser.sitePermissions.setEngine(.chromium, for: app)
            try await SitePermissions.withWebKitOnlyOriginForTesting(provider) {
                let session = try #require(URL(string: "\(app)/app/session"))
                let opener = rig.browser.newTab(url: session)
                opener.page.ignoresWindowOcclusion = true
                try #require(await waitUntil(timeout: .seconds(60)) { opener.page.url == session && !opener.page.isLoading })
                try #require(opener.loadedEngine == .chromium)
                let before = rig.browser.tabs.map(ObjectIdentifier.init)

                let signIn = try #require(URL(string: "\(provider)/provider/to-app?redirect_uri=\(Self.encoded("\(app)/app/callback"))"))
                let popup: BrowserTab
                var window: AppCoordinator?
                switch openIn {
                case "peek":
                    popup = rig.browser.makePeekTab(signIn, from: opener)
                case "reusedPeek":
                    let home = try #require(URL(string: "http://127.0.0.1:\(port)/app/home"))
                    rig.browser.sitePermissions.setEngine(.webKit, for: SitePermissions.origin(for: home))
                    popup = rig.browser.makePeekTab(home, from: opener)
                    try #require(await waitUntil { popup.loadedEngine == .webKit && popup.page.url == home && !popup.page.isLoading })
                    rig.browser.loadPeekTab(popup, url: signIn, from: opener)
                case "ssoWindow":
                    let sso = "http://127.0.0.1:\(port)"
                    rig.browser.sitePermissions.setEngine(.webKit, for: sso)
                    let callback = Self.encoded("\(app)/app/callback")
                    let login = try #require(URL(string: "\(sso)/sso/authorize?client_id=test&redirect_uri=\(callback)"))
                    window = rig.coordinator.openLinkInNewWindow(login, from: opener)
                    popup = try #require(window?.browser.activeTab)
                case "window", "private":
                    window = rig.coordinator.openLinkInNewWindow(signIn, isPrivate: openIn == "private", from: opener)
                    popup = try #require(window?.browser.activeTab)
                default:
                    #expect(opener.openChromiumPopup(signIn, userGesture: true, sourceURL: session, sourceFrame: nil, click: .other) == nil)
                    popup = try #require(rig.browser.tabs.first { !before.contains(ObjectIdentifier($0)) })
                }
                defer {
                    if openIn == "peek" || openIn == "reusedPeek" {
                        popup.detach()
                    }
                    window?.closeWindow()
                }
                let code = openIn == "ssoWindow" ? "s" : "p"
                let done = try #require(URL(string: "\(app)/app/callback?code=\(code)"))
                let finished = await waitUntil(timeout: .seconds(60)) {
                    popup.loadedEngine == .webKit && popup.page.url == done && !popup.page.isLoading
                }
                try #require(finished, "requests: \(log.paths)")
                let title = try await popup.page.evaluateJavaScript("document.title") as? String
                if openIn == "private" {
                    #expect(title == "CSRF rejected")
                    #expect(await popup.dataStore.httpCookieStore.allCookies().allSatisfy { $0.name != "oauth_csrf" })
                    return
                }
                #expect(title == "Signed in", "requests: \(log.paths)")
                let csrf = await popup.dataStore.httpCookieStore.allCookies().first { $0.name == "oauth_csrf" }
                #expect(csrf?.domain == "localhost" && csrf?.isHTTPOnly == true)
                #expect(opener.loadedEngine == .chromium, "the opener stays where it was")
            }
        }
    }
}
