// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import AppKit
import CefKit
import Darwin
import MCP
import Testing
import WebKit

@testable import WSurf

@MainActor
@Suite(.serialized, .boundedWebViews)
struct MCPChromiumStandbyTests {
    private struct Unavailable: Error {}

    @MainActor
    private final class Rig {
        let clock = TestClock()
        let browser = BrowserModel(database: .temporary())
        let mode = ChromiumOOP.latch.mode ?? .inProcess
        var starts = 0
        var creations = 0
        var fail = false
        weak var entry: MCPChromiumStandby.Entry?
        lazy var pool = MCPChromiumStandby(
            clock: clock, observeInput: false, isBusy: { false },
            startRuntime: { [unowned self] in
                starts += 1
                return true
            },
            contextReady: { _ in true },
            materialize: { [unowned self] entry in
                creations += 1
                self.entry = entry
            },
            prepareRenderer: { [unowned self] _ in
                if fail {
                    throw Unavailable()
                }
            }
        )

        func key(scope: BrowserVaultScope? = nil, mode: ChromiumOOP.Mode? = nil) -> MCPChromiumStandby.Key? {
            MCPChromiumStandby.Key(context: browser.context, scope: scope ?? browser.vaultScope(), mode: mode ?? self.mode)
        }

        func listen() {
            pool.listen { [weak self] in self?.key() }
        }

        func advance(by duration: Duration = ChromiumPrewarm.idleInterval) async throws {
            try #require(await waitUntil { clock.pendingCount == 1 })
            clock.advance(by: duration)
        }
    }

    @Test func aListenerStartsTheRuntimeOnlyAtIdleAndStopEvictsThePage() async throws {
        let rig = Rig()
        let directory = "/tmp/wsurf-prewarm-test-\(UUID().uuidString)"
        let server = BrowserMCPServer(
            endpoint: directory + "/browser.sock", target: { rig.browser }, available: { _ in true })
        server.onListeningChanged = { listening in
            if listening {
                rig.listen()
            } else {
                rig.pool.stop()
            }
        }
        defer {
            server.stop()
            try? FileManager.default.removeItem(atPath: directory)
        }
        #expect(rig.starts == 0)
        #expect(rig.clock.pendingCount == 0)
        server.setEnabled(true)
        try #require(await waitUntil { server.isListening })
        try await rig.advance()
        try #require(await waitUntil { rig.entry?.ready == true })
        #expect(rig.starts == 1)
        #expect(rig.browser.tabs.isEmpty)
        weak let page = rig.entry?.page

        server.setEnabled(false)
        #expect(page?.isClosed == true)
        await rig.pool.waitForClose()
        try #require(await waitUntil { page == nil })
        #expect(rig.clock.pendingCount == 0)

        server.setEnabled(true)
        try #require(await waitUntil { server.isListening && rig.clock.pendingCount == 1 })
        server.stop()
        rig.clock.advance(by: .seconds(60))
        #expect(rig.starts == 1)
        #expect(rig.clock.pendingCount == 0)
    }

    @Test func aStandbyIsClaimedOnlyOnceAndReplenishmentWaits() async throws {
        let rig = Rig()
        rig.listen()
        defer { rig.pool.stop() }
        try await rig.advance()
        try #require(await waitUntil { rig.entry?.ready == true })
        let original = try #require(rig.entry?.page)
        let tab = BrowserTab(opensBlank: false, context: rig.browser.context)

        rig.listen()
        rig.clock.advance(by: .seconds(60))
        #expect(rig.creations == 1)
        #expect(rig.pool.claim(in: rig.browser, for: tab) === original)
        #expect(rig.pool.claim(in: rig.browser, for: tab) == nil)
        await original.close()

        try await rig.advance(by: .seconds(9))
        #expect(rig.creations == 1)
        rig.clock.advance(by: .seconds(1))
        try #require(await waitUntil { rig.entry?.ready == true })
        #expect(rig.creations == 2)
    }

    @Test(arguments: ["profile", "context", "private", "vault", "engine"])
    func mismatchedTabsLeaveTheStandbyUnclaimed(mismatch: String) async throws {
        let rig = Rig()
        let profile = Profile(id: UUID(), name: "Other", symbol: "person", color: .gray)
        let context: BrowserProfileContext
        switch mismatch {
        case "profile":
            context = BrowserProfileContext(profile: profile)
        case "context":
            context = BrowserProfileContext(profile: rig.browser.context.profile)
        case "private":
            context = BrowserProfileContext(profile: .privateBrowsing())
        default:
            context = rig.browser.context
        }
        let browser = BrowserModel(context: context, database: .temporary())
        let selected = BrowserVaultScope.selected(owner: rig.browser.context.profile, vaultID: UUID())
        let otherMode: ChromiumOOP.Mode = rig.mode == .inProcess ? .outOfProcess : .inProcess
        rig.pool.listen { [weak rig] in
            rig?.key(scope: mismatch == "vault" ? selected : nil, mode: mismatch == "engine" ? otherMode : nil)
        }
        defer { rig.pool.stop() }
        try await rig.advance()
        try #require(await waitUntil { rig.entry?.ready == true })

        let tab = BrowserTab(opensBlank: false, context: context)
        #expect(rig.pool.claim(in: browser, for: tab) == nil)
        #expect(rig.entry?.ready == true)
        #expect(tab.liveView == nil)
    }

    @Test(arguments: ["pressure", "profile", "crash", "termination"])
    func evictionClosesAndReleasesThePage(reason: String) async throws {
        let rig = Rig()
        rig.listen()
        defer { rig.pool.stop() }
        try await rig.advance()
        try #require(await waitUntil { rig.entry?.ready == true })
        weak let page = rig.entry?.page
        let tab = BrowserTab(opensBlank: false, context: rig.browser.context)
        switch reason {
        case "pressure":
            rig.pool.memoryPressureChanged(true)
        case "profile":
            rig.pool.discard(profileID: rig.browser.context.profile.id)
        case "crash":
            page?.didTerminate()
        default:
            rig.pool.stop()
        }
        #expect(rig.pool.claim(in: rig.browser, for: tab) == nil)
        await rig.pool.waitForClose()
        try #require(await waitUntil { page == nil })

        if reason == "pressure" {
            #expect(rig.clock.pendingCount == 0)
            rig.pool.memoryPressureChanged(false)
            try await rig.advance(by: .seconds(10))
            try #require(await waitUntil { rig.entry?.ready == true })
        } else if reason == "profile" {
            try await rig.advance(by: .seconds(60))
            try #require(await waitUntil { rig.starts == 2 })
            #expect(rig.creations == 1)
        } else if reason == "crash" {
            try await rig.advance(by: .seconds(29))
            #expect(rig.creations == 1)
            rig.clock.advance(by: .seconds(1))
            try #require(await waitUntil { rig.entry?.ready == true })
        } else {
            #expect(rig.clock.pendingCount == 0)
        }
    }

    @Test func preparationFailureLeavesNewTabWorkingAndBacksOff() async throws {
        let rig = Rig()
        let fixture = try await HTTPFixtureServer.start(routes: ["/": .html("<title>Cold fallback</title>")])
        rig.fail = true
        rig.listen()
        defer {
            rig.pool.stop()
            rig.browser.closeAllTabs(saving: false)
        }
        try await rig.advance()
        try #require(await waitUntil { rig.creations == 1 && rig.entry == nil })
        let session = MCPBrowserSession(browser: rig.browser, available: { true }, openConsent: { _, _ in true })
        session.chromiumStandby = rig.pool
        let result = await session.openNewTab(try fixture.url("/").absoluteString)
        #expect(result.isError != true)
        let tab = try #require(rig.browser.tabs.first)
        #expect(tab.liveView?.engine == .chromium)
        #expect(tab.liveView?.window == nil)

        rig.fail = false
        try await rig.advance(by: .seconds(29))
        #expect(rig.creations == 1)
        rig.clock.advance(by: .seconds(1))
        try #require(await waitUntil { rig.entry?.ready == true })
    }

    @Test func switchingTheTargetDiscardsAnIncompatibleStandby() async throws {
        let rig = Rig()
        rig.listen()
        defer { rig.pool.stop() }
        try await rig.advance()
        try #require(await waitUntil { rig.entry?.ready == true })
        weak let oldPage = rig.entry?.page

        let profile = Profile(id: UUID(), name: "Next", symbol: "person", color: .gray)
        let context = BrowserProfileContext(profile: profile)
        rig.browser.context = context
        let tab = BrowserTab(opensBlank: false, context: context)
        #expect(rig.pool.claim(in: rig.browser, for: tab) == nil)
        try #require(await waitUntil { oldPage == nil })
        try await rig.advance(by: .seconds(10))
        try #require(await waitUntil { rig.entry?.ready == true })
        #expect(rig.entry?.page.context === context)
    }

    @Test func terminationStopsAnArmedStandbyBeforeTheRuntimeStarts() async throws {
        let rig = Rig()
        var terminating = false
        rig.pool.listen(isTerminating: { terminating }) { [weak rig] in rig?.key() }
        defer { rig.pool.stop() }
        try #require(await waitUntil { rig.clock.pendingCount == 1 })
        terminating = true
        rig.clock.advance(by: .seconds(10))
        #expect(rig.pool.claim(in: rig.browser, for: BrowserTab(opensBlank: false, context: rig.browser.context)) == nil)
        await Task.yield()
        #expect(rig.starts == 0)
    }

    @Test func erasureRevokesAccessBeforeWaitingForStandbyAndReadoptionCanWarmAgain() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let catalog = ProfileStore(file: directory.appending(path: "profiles.json"))
        let profile = catalog.add(name: "Readopt")
        var context = BrowserProfileContext(profile: profile)
        let browser = BrowserModel(context: context, database: .temporary())
        let server = BrowserMCPServer(target: { browser }, available: { _ in true })
        let clock = TestClock()
        let gate = ResponseGate()
        weak var ready: MCPChromiumStandby.Entry?
        let pool = MCPChromiumStandby(
            clock: clock, observeInput: false, isBusy: { false }, startRuntime: { true }, contextReady: { _ in true },
            materialize: { ready = $0 },
            prepareRenderer: { _ in
                await withCheckedContinuation { continuation in
                    gate.submit { continuation.resume() }
                }
            }
        )
        catalog.chromiumStandbyOverride = pool
        defer {
            gate.open()
            pool.stop()
        }
        pool.listen { MCPChromiumStandby.Key(context: context, scope: .profile(context.profile), mode: .inProcess) }
        try #require(await waitUntil { clock.pendingCount == 1 })
        clock.advance(by: ChromiumPrewarm.idleInterval)
        try #require(await waitUntil { gate.requestCount == 1 })
        #expect(server.makeSessionForConnection() != nil)
        var released = false
        var erased = false
        let removal = Task {
            await catalog.remove(profile, confirmedVaults: [], releaseWindows: {
                #expect(ProfileStore.isRetired(profile.id))
                #expect(server.makeSessionForConnection() == nil)
                released = true
            }, settingsSync: nil, sharedSpaces: nil, eraseData: { _ in erased = true })
        }
        try #require(await waitUntil(timeout: .seconds(3)) { released })
        #expect(ready?.page.isClosed == true)
        #expect(!erased)
        gate.open()
        _ = try await removal.value.get()
        #expect(erased)
        let adopted = try #require(catalog.adopt(id: profile.id, name: profile.name, symbol: profile.symbol, color: profile.color))
        context = BrowserProfileContext(profile: adopted)
        browser.context = context
        #expect(server.makeSessionForConnection() != nil)
        try #require(await waitUntil { clock.pendingCount == 1 })
        clock.advance(by: .seconds(30))
        try #require(await waitUntil { ready?.ready == true })
        #expect(ready?.key.context === context)
    }

    @Test(arguments: [false, true])
    func newTabReusesARealBlankRenderer(inMicroWindow: Bool) async throws {
        try await exerciseNewTab(inMicroWindow: inMicroWindow, mode: .inProcess)
    }

    @Test func firstSelectedTabLoadsAfterItsClaimedPageAttaches() async throws {
        try await exerciseNewTab(inMicroWindow: false, mode: .inProcess, firstTab: true)
    }

    @Test func failedInProcessAdoptionCanPrepareAgainOnTheNextLoad() async throws {
        try await exerciseNewTab(inMicroWindow: false, mode: .inProcess, firstTab: true, failPreparation: true)
    }

    @Test func readoptionRequiresMarkerClearanceAndReplayProtectsLiveProfiles() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: CefProfileErasure.catalogName)
        let catalog = ProfileStore(file: file)
        let live = catalog.add(name: "Live")
        let root = try ChromiumRemote.prepareRoot(directory.appending(path: "Chromium"))
        let markers = CefProfileErasure.markerDirectory(root: root)
        let disk = root.appending(path: live.id.uuidString)
        try FileManager.default.createDirectory(at: disk, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: markers, withIntermediateDirectories: true)
        let marker = markers.appending(path: live.id.uuidString)
        try Data().write(to: marker)
        CefProfileErasure.replay(root: root)
        #expect(FileManager.default.fileExists(atPath: disk.path))
        #expect(!FileManager.default.fileExists(atPath: marker.path))

        let id = UUID()
        let ownMarkers = CefProfileErasure.markerDirectory(root: ChromiumRuntime.shared.rootDirectory)
        let obstructed = ownMarkers.appending(path: id.uuidString)
        try FileManager.default.createDirectory(at: obstructed, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: obstructed) }
        #expect(catalog.adopt(id: id, name: "Adopted", symbol: "person", color: .gray) == nil)
        #expect(ProfileStore(file: file).profiles.allSatisfy { $0.id != id })
        try FileManager.default.removeItem(at: obstructed)
        try Data().write(to: obstructed)
        #expect(catalog.adopt(id: id, name: "Adopted", symbol: "person", color: .gray) != nil)
        #expect(!FileManager.default.fileExists(atPath: obstructed.path))
    }

    @Test func aFailedCatalogWriteKeepsTheErasureMarkerRecoverable() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = try ChromiumRemote.prepareRoot(directory.appending(path: "Chromium"))
        let catalog = ProfileStore(file: directory.appending(path: CefProfileErasure.catalogName))
        let live = catalog.add(name: "Survivor")
        let retired = UUID()
        let markers = CefProfileErasure.markerDirectory(root: root)
        let marker = markers.appending(path: retired.uuidString)
        let retiredDisk = root.appending(path: retired.uuidString)
        let liveDisk = root.appending(path: live.id.uuidString)
        for folder in [markers, retiredDisk, liveDisk] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try Data().write(to: marker)
        #expect(throws: Unavailable.self) {
            try CefProfileErasure.commitAdoption(profileID: retired, root: root) {
                #expect(!FileManager.default.fileExists(atPath: marker.path))
                throw Unavailable()
            }
        }
        try #require(FileManager.default.fileExists(atPath: retiredDisk.path))
        // A crash after a successful catalog write leaves a pending-adoption marker for a live profile too.
        let livePending = markers.appending(path: live.id.uuidString).appendingPathExtension("adopting")
        try Data().write(to: livePending)
        #expect(CefProfileErasure.replay(root: root) == .completed)
        #expect(!FileManager.default.fileExists(atPath: retiredDisk.path))
        #expect(FileManager.default.fileExists(atPath: liveDisk.path))
        #expect(!FileManager.default.fileExists(atPath: livePending.path))
    }

    @Test func erasureReplayWaitsForAContendedLock() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = try ChromiumRemote.prepareRoot(directory.appending(path: "Chromium"))
        _ = ProfileStore(file: directory.appending(path: CefProfileErasure.catalogName)).add(name: "Survivor")
        let markers = CefProfileErasure.markerDirectory(root: root)
        try FileManager.default.createDirectory(at: markers, withIntermediateDirectories: true)
        let retired = UUID().uuidString
        let disk = root.appending(path: retired)
        try FileManager.default.createDirectory(at: disk, withIntermediateDirectories: true)
        try Data().write(to: markers.appending(path: retired))
        let descriptor = open(markers.appending(path: ".lock").path, O_CREAT | O_RDWR, 0o600)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        try #require(flock(descriptor, LOCK_EX | LOCK_NB) == 0)
        #expect(CefProfileErasure.replay(root: root) == .lockContended)
        let retry = Task.detached { CefProfileErasure.replay(root: root, waitForLock: .seconds(2)) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(FileManager.default.fileExists(atPath: disk.path))
        try #require(flock(descriptor, LOCK_UN) == 0)
        #expect(await retry.value == .completed)
        #expect(!FileManager.default.fileExists(atPath: disk.path))
    }

    static func confirmRenderer(_ page: ChromiumPage) async throws {
        do {
            try await page.confirmStandbyRenderer()
        } catch {
            Issue.record("The standby renderer did not prepare: \(error)")
            throw error
        }
    }

    func exerciseNewTab(inMicroWindow: Bool, mode: ChromiumOOP.Mode, firstTab: Bool = false, failPreparation: Bool = false) async throws {
        let fixture = try await HTTPFixtureServer.start(routes: [
            "/": .html("<script>document.title = window.standbyProbe || 'script missing'</script>"),
        ])
        let url = try fixture.url("/")
        let profile = Profile(id: UUID(), name: "Standby", symbol: "person", color: .gray)
        let context = BrowserProfileContext(profile: profile)
        let browser = BrowserModel(context: context, database: .temporary())
        if inMicroWindow {
            browser.windowKind = .micro
            browser.isEphemeralAgentWindow = true
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(WebViewParkingShelf(frame: .zero))
        browser.context.extensions.register(browser: browser, window: window)
        context.webViewPool.configurePage = { page in
            page.installScript("window.standbyProbe = 'adopted';", in: .page, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        }
        let owner = firstTab ? nil : browser.newTab()
        let clock = TestClock()
        let runtime = ChromiumRuntime.shared
        try #require(ChromiumOOP.resolveMode() == mode)
        if mode == .inProcess {
            try await runtime.prepareContext(for: context)
        }
        weak var entry: MCPChromiumStandby.Entry?
        let pool = MCPChromiumStandby(
            clock: clock, observeInput: false, isBusy: { false }, startRuntime: { runtime.startEarly() },
            contextReady: { key in try key.mode == .outOfProcess || runtime.startContext(for: key.context) },
            materialize: {
                entry = $0
                try $0.materialize()
            },
            prepareRenderer: { try await Self.confirmRenderer($0) }
        )
        defer {
            pool.stop()
            browser.closeAllTabs(saving: false)
            browser.context.extensions.unregister(browser: browser)
            window.close()
        }
        let focusedWindow = NSApp.keyWindow
        pool.listen { MCPChromiumStandby.Key(context: context, scope: browser.vaultScope(), mode: mode) }
        try #require(await waitUntil { clock.pendingCount == 1 })
        clock.advance(by: ChromiumPrewarm.idleInterval)
        try #require(await waitUntil { entry?.ready == true })
        weak let native = entry?.page
        let browserID = try #require(native?.browserID)
        #expect(browserID >= 0)
        #expect((native?.remote != nil) == (mode == .outOfProcess))
        #expect(native?.owner == nil)
        #expect(native?.window !== window)
        #expect(native?.window?.isVisible != true)
        #expect(SiteCookies.livePage(context) == nil)
        #expect(NSApp.keyWindow === focusedWindow)
        #expect(fixture.lastRequestHead(for: "/") == nil)
        #expect(browser.tabs.map(\.id) == [owner?.id].compactMap { $0 })
        #expect(browser.history.visits.isEmpty)

        var injected = false
        if failPreparation {
            native?.devTools.commandObserver = { method, _ in
                guard method == "Security.enable", !injected else { return }
                injected = true
                throw ChromiumError.protocolFailure("One-time setup failure")
            }
        }

        let session = MCPBrowserSession(browser: browser, available: { true }, openConsent: { _, _ in true })
        session.chromiumStandby = pool
        if inMicroWindow {
            session.agentWindowScope = MCPAgentWindowScope(
                windowId: browser.windowID, threadId: "standby-test", access: .control,
                isActive: { true }, isAgentOwned: { true }, generation: { 0 }, takeOver: { _ in },
                secrets: MCPSecretScrubber(), onBeginWorking: { UUID() }, onEndWorking: { _ in })
        }
        let result = await session.openNewTab(url.absoluteString)
        #expect(result.isError != true)
        let opened = try #require(browser.tabs.first { $0 !== owner })
        #expect(opened.liveView?.chromium === native)
        if failPreparation {
            let preparation = try #require(native?.preparation)
            await #expect(throws: ChromiumError.self) { try await preparation.value }
            #expect(injected)
            #expect(native?.preparation == nil)
        }
        if firstTab {
            try #require(await waitUntil { native?.attachmentWaiters.count == 1 })
            #expect(fixture.lastRequestHead(for: "/") == nil)
            window.contentView?.addSubview(opened.page)
        }
        if failPreparation {
            #expect(fixture.lastRequestHead(for: "/") == nil)
            opened.load(url)
        }
        #expect(opened.liveView?.window === window)
        #expect(native?.browserID == browserID)
        #expect(browser.activeTab === (owner ?? opened))
        try #require(await waitUntil(timeout: .seconds(15)) { opened.liveView?.title == "adopted" })
        #expect(opened.liveView?.url == url)
        #expect(opened.liveView?.canGoBack == false)
        #expect(fixture.lastRequestHead(for: "/") != nil)
        browser.closeAllTabs(saving: false)
        await opened.waitForRetirement()
        await owner?.waitForRetirement()
        try #require(await waitUntil { native == nil })
    }
}
