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
        let file = runtime.rootDirectory.deletingLastPathComponent().appending(path: CefProfileErasure.catalogName)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let second = BrowserProfileContext(profile: ProfileStore(file: file).add(name: "Surviving profile"))
        defer { try? FileManager.default.removeItem(at: file) }
        let directory = runtime.cacheDirectory(profileID: first.profile.id)
        let marker = CefProfileErasure.markerDirectory(root: runtime.rootDirectory).appending(path: first.profile.id.uuidString)
        try await withStandby(first) { _, page in
            try await runtime.withHiddenPage(context: second) { other in
                let before = try #require(await stats())
                #expect(!(await remote.releaseDiskContexts(at: directory)), "the service refuses release while a browser owns the context")
                #expect(FileManager.default.fileExists(atPath: directory.path))
                let canary = directory.appending(path: "before-erase")
                try Data("prior-data".utf8).write(to: canary)

                try await runtime.erase(profile: first.profile)
                let after = try #require(await stats())
                #expect(after.int(CefRemote.Key.contexts) == before.int(CefRemote.Key.contexts) - 1)
                #expect(after.int(CefRemote.Key.pid) == before.int(CefRemote.Key.pid))
                #expect(page.isClosed)
                #expect(!other.isClosed)
                _ = try await other.command("Browser.getVersion")
                // CEF can write TransportSecurity/Network Persistent State back while the service stays alive for `second`;
                // the pre-erase data must be gone immediately, and clean shutdown below clears any late-written files via `marker`.
                #expect(!FileManager.default.fileExists(atPath: canary.path))
            }
        }
        let servicePID = remote.servicePID
        try #require(servicePID > 0)
        try #require(FileManager.default.fileExists(atPath: marker.path))
        remote.disconnect()
        try #require(await waitUntil { kill(servicePID, 0) != 0 })
        #expect(!FileManager.default.fileExists(atPath: directory.path), "the clean shutdown clears any late-written files")
        #expect(!FileManager.default.fileExists(atPath: marker.path), "the clean shutdown replays the marker")
        // Simulate a shutdown that stopped after Chromium wrote a file back and before cleanup could run.
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data().write(to: directory.appending(path: "late-write"))
        try Data().write(to: marker)
        let secondDirectory = runtime.cacheDirectory(profileID: second.profile.id)
        let survivingFile = secondDirectory.appending(path: "surviving-data")
        try Data("preserved".utf8).write(to: survivingFile)
        let liveMarker = marker.deletingLastPathComponent().appending(path: second.profile.id.uuidString)
        try Data().write(to: liveMarker)
        try await runtime.withHiddenPage(context: second) { browser in
            #expect(remote.servicePID != servicePID)
            #expect(!FileManager.default.fileExists(atPath: directory.path))
            #expect(!FileManager.default.fileExists(atPath: marker.path))
            #expect(try String(contentsOf: survivingFile, encoding: .utf8) == "preserved")
            #expect(!FileManager.default.fileExists(atPath: liveMarker.path))
            _ = try await browser.command("Browser.getVersion")
        }
        try await runtime.erase(profile: second.profile)
    }

    @Test func closingTheLastRealServiceTabFlushesCookiesWhileTheStandbyStaysOpen() async throws {
        let context = newContext()
        let fixture = try await HTTPFixtureServer.start(routes: ["/": .html("<title>Last real tab</title>")])
        try await withStandby(context) { _, standby in
            let before = try #require(await stats()).int(CefRemote.Key.flushes)
            let browser = BrowserModel(context: context, database: .temporary())
            defer { browser.closeAllTabs(saving: false) }
            let session = MCPBrowserSession(browser: browser, available: { true }, openConsent: { _, _ in true })
            let url = try fixture.url("/")
            let opened = await session.openNewTab(url.absoluteString)
            try #require(opened.isError != true)
            let tab = try #require(browser.tabs.first)
            try #require(await waitUntil { tab.liveView?.title == "Last real tab" })
            let page = try #require(tab.liveView?.chromium)
            let seeded = try await page.command("Network.setCookie", params: [
                "name": "standbyFlush", "value": "kept", "url": url.absoluteString, "expires": Date().timeIntervalSince1970 + 3600,
            ])
            try #require(seeded["success"] as? Bool == true)
            browser.closeAllTabs(saving: false)
            await tab.waitForRetirement()
            try #require(await waitUntil(timeout: .seconds(3)) { await stats()?.int(CefRemote.Key.flushes) == before + 1 })
            #expect(await waitUntil { (try? ChromiumProfileDataTests().storedCookieNames(context.profile).contains("standbyFlush")) == true })
            #expect(!standby.isClosed)
        }
        try await runtime.erase(profile: context.profile)
    }

    @Test func aTimedOutCookieFlushLeavesTheContextAvailableForAnotherRelease() async throws {
        let first = newContext()
        let second = newContext()
        try await withStandby(first) { _, _ in }
        try await runtime.withHiddenPage(context: second) { other in
            let before = try #require(await stats())
            try await holdNextCookieFlush()
            let directory = runtime.cacheDirectory(profileID: first.profile.id)
            #expect(!(await remote.releaseDiskContexts(at: directory)))
            #expect(await stats()?.int(CefRemote.Key.contexts) == before.int(CefRemote.Key.contexts))
            #expect(await remote.releaseDiskContexts(at: directory))
            #expect(await stats()?.int(CefRemote.Key.contexts) == before.int(CefRemote.Key.contexts) - 1)
            #expect(await stats()?.int(CefRemote.Key.pid) == before.int(CefRemote.Key.pid))
            _ = try await other.command("Browser.getVersion")
        }
        try await runtime.erase(profile: first.profile)
        try await runtime.erase(profile: second.profile)
    }

    @Test func aFailedChromiumFlushStillRemovesWebKitCookiesHistoryAndPermissions() async throws {
        let context = newContext()
        try await withStandby(context) { _, _ in
            let cookie = try #require(HTTPCookie(properties: [
                .name: "webkit-fixture", .value: "kept", .domain: "example.test", .path: "/",
            ]))
            await context.dataStore.httpCookieStore.setCookie(cookie)
            try #require(await context.dataStore.httpCookieStore.allCookies().contains { $0.name == cookie.name })
            try #require(context.history.record(url: "https://example.test/", title: "Retired visit") != nil)
            context.sitePermissions.setEngine(.chromium, for: "https://example.test")
            try #require(!context.sitePermissions.engineOrigins.isEmpty)
            try await holdNextCookieFlush()
            let failure = await #expect(throws: ChromiumError.self) {
                try await BrowsingData.clear([.cookies, .cache, .history], range: .everything, history: context.history, context: context)
            }
            #expect(failure?.errorDescription == String(localized: "Chromium cookies could not be saved."))
            #expect(await context.dataStore.httpCookieStore.allCookies().isEmpty)
            #expect(context.history.visits.isEmpty)
            #expect(context.sitePermissions.engineOrigins.isEmpty)
        }
        try await runtime.erase(profile: context.profile)
    }

    @Test func endingAPrivateSessionReleasesItsContextWithoutStoppingTheService() async throws {
        let context = newContext()
        try await withStandby(context) { _, standby in
            let before = try #require(await stats())
            let privateContext = BrowserProfileContext(profile: .privateBrowsing())
            let page = ChromiumPage(context: privateContext)
            try await page.ensureReady()
            let seeded = try await page.command("Network.setCookie", params: [
                "name": "private-context", "value": "session", "url": "https://example.test/",
            ])
            try #require(seeded["success"] as? Bool == true)
            #expect(await stats()?.int(CefRemote.Key.contexts) == before.int(CefRemote.Key.contexts) + 1)
            await privateContext.endPrivateSession()
            #expect(page.isClosed)
            #expect(await stats()?.int(CefRemote.Key.contexts) == before.int(CefRemote.Key.contexts))
            #expect(await stats()?.int(CefRemote.Key.pid) == before.int(CefRemote.Key.pid))
            #expect(!standby.isClosed)
        }
        #expect(await remote.releaseMemoryContext(id: context.contextID) == false, "the service refuses a disk-backed context ID")
        try await runtime.erase(profile: context.profile)
    }

    @Test func theServiceReleasesAPrivateContextAfterThePageCloseTimedOut() async throws {
        let context = newContext()
        try await withStandby(context) { _, standby in
            let before = try #require(await stats())
            let privateContext = BrowserProfileContext(profile: .privateBrowsing())
            let page = ChromiumPage(context: privateContext)
            try await page.ensureReady()
            let browserID = try #require(page.remote?.id)
            let clock = TestClock()
            page.closeClock = clock
            let hold = CefRemoteMessage(CefRemote.Op.debugHoldBrowserClose, browser: browserID)
            hold.set(CefRemote.Key.flag, true)
            guard case let .value(answer) = await remote.request(hold), answer.bool(CefRemote.Key.success) else {
                Issue.record("The service could not hold the private browser close")
                return
            }

            let cleanup = Task { await privateContext.endPrivateSession() }
            try #require(await waitUntil { clock.pendingCount == 1 })
            clock.advance(by: ChromiumPage.closeTimeout)
            await cleanup.value
            #expect(page.isClosed)
            #expect(!remote.hasContext(id: privateContext.contextID), "the service acknowledged the deferred release")
            #expect(await stats()?.int(CefRemote.Key.contexts) == before.int(CefRemote.Key.contexts) + 1)
            let create = CefRemoteMessage(CefRemote.Op.createBrowser, browser: browserID + 10_000)
            create.set(CefRemote.Key.context, privateContext.contextID.uuidString)
            guard case let .value(refusal) = await remote.request(create) else {
                Issue.record("The service did not answer the create request")
                return
            }
            #expect(refusal.string(CefRemote.Key.error) == "the context is being released")

            let resume = CefRemoteMessage(CefRemote.Op.debugHoldBrowserClose, browser: browserID)
            _ = await remote.request(resume)
            try #require(await waitUntil { await stats()?.int(CefRemote.Key.contexts) == before.int(CefRemote.Key.contexts) })
            #expect(await stats()?.int(CefRemote.Key.pid) == before.int(CefRemote.Key.pid))
            #expect(!standby.isClosed)
        }
        try await runtime.erase(profile: context.profile)
    }

    @Test(arguments: ["Network.clearBrowserCookies", "Network.clearBrowserCache"])
    func chromiumClearContinuesAfterAnIndependentFailure(failingMethod: String) async throws {
        try enableService()
        let context = newContext()
        let site = try #require(URL(string: "https://example.test/"))
        runtime.recordOrigin(site, under: nil, context: context)
        // Keep a regular browser in this context so only an explicit flush can change the counter during the clear.
        try await runtime.withHiddenPage(context: context) { live in
            let seeded = try await live.command("Network.setCookie", params: [
                "name": "independent-clear", "value": "remove", "url": site.absoluteString,
            ])
            try #require(seeded["success"] as? Bool == true)
            let before = try #require(await stats()).int(CefRemote.Key.flushes)
            var commands: [String] = []
            let failure = await #expect(throws: ChromiumError.self) {
                try await runtime.clearData(context: context, plan: .allTime([.cookies, .cache])) { page, method, params in
                    commands.append(method)
                    guard method != failingMethod else { throw ChromiumError.protocolFailure("Injected clear failure") }
                    _ = try await page.command(method, params: params)
                }
            }
            if case let .protocolFailure(detail)? = failure {
                #expect(detail == "Injected clear failure")
            } else {
                Issue.record("Expected the original protocol failure, got \(String(describing: failure))")
            }
            #expect(commands == ["Network.clearBrowserCookies", "Network.clearBrowserCache", "Storage.clearDataForOrigin"])
            let reply = try await live.command("Storage.getCookies")
            let cookies = try #require(reply["cookies"] as? [[String: Any]])
            #expect(!cookies.contains { $0["name"] as? String == "independent-clear" })
            #expect(await stats()?.int(CefRemote.Key.flushes) == before + 1)
        }
        try await runtime.erase(profile: context.profile)
    }

    @Test func aCancelledClearFlushesCookiesWhileTheOtherBrowserStaysOpen() async throws {
        try enableService()
        let context = newContext()
        try await runtime.withHiddenPage(context: context) { live in
            let seeded = try await live.command("Network.setCookie", params: [
                "name": "cancelled-clear", "value": "remove", "url": "https://example.test/",
            ])
            try #require(seeded["success"] as? Bool == true)
            let before = try #require(await stats()).int(CefRemote.Key.flushes)
            let clear = Task {
                try await runtime.clearData(context: context, plan: .allTime([.cookies, .cache])) { page, method, params in
                    if method == "Network.clearBrowserCache" {
                        withUnsafeCurrentTask { $0?.cancel() }
                        try Task.checkCancellation()
                    }
                    _ = try await page.command(method, params: params)
                }
            }
            await #expect(throws: CancellationError.self) { try await clear.value }
            #expect(!live.isClosed)
            let reply = try await live.command("Storage.getCookies")
            let cookies = try #require(reply["cookies"] as? [[String: Any]])
            #expect(!cookies.contains { $0["name"] as? String == "cancelled-clear" })
            #expect(await stats()?.int(CefRemote.Key.flushes) == before + 1)
        }
        try await runtime.erase(profile: context.profile)
    }

    @Test func serviceStartupCanRetryAfterErasureLockContention() async throws {
        try enableService()
        let previousPID = remote.servicePID
        remote.disconnect()
        if previousPID > 0 {
            try #require(await waitUntil { kill(previousPID, 0) != 0 })
        }
        let root = try ChromiumRemote.prepareRoot(runtime.rootDirectory)
        let file = root.deletingLastPathComponent().appending(path: CefProfileErasure.catalogName)
        _ = ProfileStore(file: file).add(name: "Survivor")
        defer { try? FileManager.default.removeItem(at: file) }
        let markers = CefProfileErasure.markerDirectory(root: root)
        try FileManager.default.createDirectory(at: markers, withIntermediateDirectories: true)
        let id = UUID().uuidString
        let disk = root.appending(path: id)
        try FileManager.default.createDirectory(at: disk, withIntermediateDirectories: true)
        try Data().write(to: markers.appending(path: id))
        let descriptor = open(markers.appending(path: ".lock").path, O_CREAT | O_RDWR, 0o600)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        try #require(flock(descriptor, LOCK_EX | LOCK_NB) == 0)
        #expect(remote.connect() == .starting)
        try #require(await waitUntil { remote.lastRefusalText == CefRemote.erasureBusyError })
        #expect(remote.state == .stopped)
        #expect(FileManager.default.fileExists(atPath: disk.path))
        try #require(flock(descriptor, LOCK_UN) == 0)
        remote.connect()
        try #require(await waitUntil { remote.isRunning })
        #expect(!FileManager.default.fileExists(atPath: disk.path))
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

    private func holdNextCookieFlush() async throws {
        guard case let .value(answer) = await remote.request(CefRemoteMessage(CefRemote.Op.debugHoldCookieFlush)) else {
            Issue.record("The service did not answer the cookie-flush test control")
            return
        }
        try #require(answer.bool(CefRemote.Key.success))
    }
}
