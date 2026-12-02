// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import AppKit
import CefKit
import Darwin
import Foundation
import MCP
import Testing
import WebKit

@testable import WSurf

@MainActor
@Suite(.serialized, .boundedWebViews, .enabled(if: ChromiumServiceBundle.isPresent))
struct MCPChromiumOOPStandbyTests {
    private let runtime = ChromiumRuntime.shared
    private let remote = ChromiumRemote.shared

    private func enableService() throws {
        ChromiumOOP.testOverride = true
        try #require(ChromiumOOP.resolveMode() == .outOfProcess)
    }

    private func newContext() -> BrowserProfileContext {
        BrowserProfileContext(profile: Profile(id: UUID(), name: "OOP standby", symbol: "person", color: .gray))
    }

    private func withStandby(
        _ context: BrowserProfileContext, _ body: (MCPChromiumStandby, ChromiumPage) async throws -> Void
    ) async throws {
        try enableService()
        let clock = TestClock()
        weak var entry: MCPChromiumStandby.Entry?
        let pool = MCPChromiumStandby(
            clock: clock, observeInput: false, isBusy: { false }, startRuntime: { runtime.startEarly() }, contextReady: { _ in true },
            materialize: {
                entry = $0
                try $0.materialize()
            },
            prepareRenderer: { try await MCPChromiumStandbyTests.confirmRenderer($0) }
        )
        defer { pool.stop() }
        pool.listen { MCPChromiumStandby.Key(context: context, scope: .profile(context.profile), mode: .outOfProcess) }
        try #require(await waitUntil { clock.pendingCount == 1 })
        clock.advance(by: ChromiumPrewarm.idleInterval)
        try #require(await waitUntil { entry?.ready == true })
        let page = try #require(entry?.page)
        try #require(page.remote?.isCreated == true)
        do {
            try await body(pool, page)
        } catch {
            await page.close()
            throw error
        }
        await page.close()
    }

    @Test(arguments: [false, true])
    func newTabReusesARealServiceRenderer(inMicroWindow: Bool) async throws {
        try enableService()
        try await MCPChromiumStandbyTests().exerciseNewTab(inMicroWindow: inMicroWindow, mode: .outOfProcess)
    }

    @Test func clearBrowsingDataReachesAProfileWithOnlyAServiceStandby() async throws {
        let context = newContext()
        try await withStandby(context) { _, page in
            #expect(context.allTabs.isEmpty)
            #expect(SiteCookies.livePage(context) == nil)
            let folder = runtime.cacheDirectory(profileID: context.profile.id)
            #expect(FileManager.default.fileExists(atPath: folder.path))
            let cookie = try #require(HTTPCookie(properties: [
                .name: "webkit-fixture", .value: "kept", .domain: "example.test", .path: "/",
            ]))
            await context.dataStore.httpCookieStore.setCookie(cookie)
            #expect(await context.dataStore.httpCookieStore.allCookies().contains { $0.name == cookie.name })
            let seeded = try await page.command("Network.setCookie", params: [
                "name": "chromium-fixture", "value": "kept", "url": "https://example.test/",
            ])
            try #require(seeded["success"] as? Bool == true)

            try await BrowsingData.clear([.cookies, .cache], range: .everything, history: context.history, context: context)
            #expect(await context.dataStore.httpCookieStore.allCookies().isEmpty)
            let chromiumCookies = try await page.command("Storage.getCookies")
            let cookies = try #require(chromiumCookies["cookies"] as? [[String: Any]])
            #expect(!cookies.contains { $0["name"] as? String == "chromium-fixture" })
            #expect(!page.isClosed)
        }
        try await runtime.erase(profile: context.profile)
    }

    @Test func erasureReleasesOnlyTheMatchingDiskContextsWhileTheServiceLives() async throws {
        let first = newContext()
        let second = newContext()
        try await withStandby(first) { _, page in
            try await runtime.withHiddenPage(context: second) { other in
                let before = try #require(await stats())
                let directory = runtime.cacheDirectory(profileID: first.profile.id)
                #expect(!(await remote.releaseDiskContexts(at: directory)), "the service refuses release while a browser owns the context")
                #expect(FileManager.default.fileExists(atPath: directory.path))

                try await runtime.erase(profile: first.profile)
                let after = try #require(await stats())
                #expect(after.int(CefRemote.Key.contexts) == before.int(CefRemote.Key.contexts) - 1)
                #expect(after.int(CefRemote.Key.pid) == before.int(CefRemote.Key.pid))
                #expect(page.isClosed)
                #expect(!other.isClosed)
                _ = try await other.command("Browser.getVersion")
                #expect(!FileManager.default.fileExists(atPath: directory.path))
            }
        }
        try await runtime.erase(profile: second.profile)
    }

    @Test func aFailedPostClaimPreparationCanRecreateTheServiceBrowser() async throws {
        let context = newContext()
        let fixture = try await HTTPFixtureServer.start(routes: ["/": .html("<title>Cold retry</title>")])
        let url = try fixture.url("/")
        try await withStandby(context) { pool, page in
            let browser = BrowserModel(context: context, database: .temporary())
            let tab = browser.makeTab(for: url)
            let previous = try #require(page.remote)
            previous.outgoing = { _ in false }
            let claimed = try #require(pool.claim(in: browser, for: tab))
            #expect(claimed === page)
            tab.adopt(BrowserPage(chromium: claimed))
            let preparation = try #require(claimed.preparation)
            await #expect(throws: ChromiumError.self) { try await preparation.value }
            #expect(claimed.remote == nil)
            tab.engineOverride = .chromium
            tab.load(url)
            try #require(await waitUntil { tab.liveView?.title == "Cold retry" })
            #expect(claimed.remote?.id != previous.id)
        }
        try await runtime.erase(profile: context.profile)
    }

    @Test func aSpeculativeHelloTimeoutStillAllowsAColdMCPNewTab() async throws {
        try enableService()
        let previousPID = remote.servicePID
        remote.disconnect()
        if previousPID > 0 {
            try #require(await waitUntil { kill(previousPID, 0) != 0 })
        }
        remote.suppressNextHelloForTesting = true
        #expect(remote.connect(speculatively: true) == .starting)
        let hellos = remote.helloCount
        remote.helloEnded(.timedOut, sentAt: 0, generation: remote.generation)
        #expect(remote.state == .stopped)
        #expect(!remote.isGivenUp)
        let fixture = try await HTTPFixtureServer.start(routes: ["/": .html("<title>Cold newTab</title>")])
        let context = newContext()
        let browser = BrowserModel(context: context, database: .temporary())
        defer { browser.closeAllTabs(saving: false) }
        let session = MCPBrowserSession(browser: browser, available: { true }, openConsent: { _, _ in true })
        let result = await session.openNewTab(try fixture.url("/").absoluteString)
        #expect(result.isError != true)
        let tab = try #require(browser.tabs.first)
        try #require(await waitUntil { tab.liveView?.title == "Cold newTab" })
        #expect(remote.helloCount > hellos)
        #expect(tab.liveView?.chromium?.remote?.isCreated == true)
        browser.closeAllTabs(saving: false)
        await tab.waitForRetirement()
        try await runtime.erase(profile: context.profile)
    }

    private func stats() async -> CefRemoteMessage? {
        guard case let .value(answer) = await remote.request(CefRemoteMessage(CefRemote.Op.debugStats)) else { return nil }
        return answer
    }
}
