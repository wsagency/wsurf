// SPDX-FileCopyrightText: 2026 Kavoye
// SPDX-License-Identifier: Apache-2.0 AND BUSL-1.1
// Modified for WSurf by wsagency in 2026; based on Linen by Kavoye.
// Linen portions: Apache-2.0; WSurf modifications: BUSL-1.1. See NOTICE.

import Foundation
import Testing
import WebKit

@testable import WSurf

@MainActor
@Suite(.serialized, .boundedWebViews)
struct LinkWindowTests {
    enum NativeLinkSurface: CaseIterable, Sendable {
        case frequentSites, startHistory, history
    }

    @Test(arguments: NativeLinkSurface.allCases, [false, true])
    func nativeLinkWindowActionsUseTheirOwnPanesSpace(surface: NativeLinkSurface, inSplit: Bool) async throws {
        try await withIsolatedLinkProfile { app, profile, home in
            try verifyNativeLinkWindowAction(surface, inSplit: inSplit, app: app, profile: profile, home: home)
        }
    }

    @Test(arguments: [NativeLinkSurface.frequentSites, .startHistory])
    func startPageLinkWithoutAnActiveTabUsesTheDisplayedSpace(surface: NativeLinkSurface) async throws {
        try await withIsolatedLinkProfile { app, profile, _ in
            let source = app.newWindow(profile: profile, show: false)
            let browser = source.browser
            let store = try #require(source.context.spaces)
            let other = store.add(name: "Other")
            source.refreshSpaces()
            browser.switchSpace(to: other.id)
            let last = browser.newTab(url: try #require(URL(string: "about:blank#last")))
            for tab in browser.tabs where tab !== last {
                browser.close(tab)
            }
            try #require(browser.activeTab === last && last.isMaterialised)
            try #require(browser.unload(last))
            try #require(browser.activeTab == nil && browser.currentSpaceID == other.id)

            try openNativeLink(surface, in: source, from: nil)

            let opened = try #require(app.windows.last)
            #expect(opened !== source)
            #expect(opened.browser.currentSpaceID == other.id)
            #expect(opened.browser.activeTab?.spaceID == other.id)
        }
    }

    private func withIsolatedLinkProfile(_ verify: (BrowserApplication, Profile, Space) throws -> Void) async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let catalog = ProfileStore(file: directory.appending(path: "profiles.json"))
        let home = Space(id: UUID(), name: "Home", symbol: "house", color: .blue)
        let profile = try catalog.addProfile(forFirstSpace: home)
        let app = BrowserApplication(profileCatalog: catalog)
        let result = Result<Void, Error> {
            try verify(app, profile, home)
        }
        app.windows.forEach { $0.closeWindow() }
        await catalog.remove(profile)
        try result.get()
    }

    private func verifyNativeLinkWindowAction(
        _ surface: NativeLinkSurface, inSplit: Bool, app: BrowserApplication, profile: Profile, home: Space
    ) throws {
        let source = app.newWindow(profile: profile, show: false)
        let browser = source.browser
        let store = try #require(source.context.spaces)
        let other = store.add(name: "Other")
        source.refreshSpaces()
        let owner: BrowserTab
        if inSplit {
            let active = try #require(browser.activeTab)
            owner = browser.newTab(activate: false)
            browser.split(active, with: owner, axis: .sideBySide)
            browser.unplacedSpaceRows.insert(.tab(owner.id))
            owner.spaceID = nil
            browser.activate(active)
            try #require(browser.activeSplit?.contains(owner.id) == true)
        } else {
            browser.switchSpace(to: other.id)
            owner = try #require(browser.activeTab)
            browser.switchSpace(to: home.id)
            try #require(owner.spaceID == other.id)
        }
        try #require(browser.activeTab !== owner)
        try openNativeLink(surface, in: source, from: owner)
        let opened = try #require(app.windows.last)
        let child = try #require(opened.browser.activeTab)
        #expect(opened !== source && opened.browser.currentSpaceID == (inSplit ? home.id : other.id))
        #expect(child.spaceID == (inSplit ? nil : other.id))
        #expect(opened.browser.unplacedSpaceRows.contains(.tab(child.id)) == inSplit)
    }

    private func openNativeLink(_ surface: NativeLinkSurface, in source: AppCoordinator, from owner: BrowserTab?) throws {
        let browser = source.browser
        let entry = HistoryStore.Entry(url: "https://native-link.example.test/", title: "Test", visitCount: 2, lastVisit: .now)
        switch surface {
        case .frequentSites:
            let site = StartPageSite(url: entry.url, host: "native-link.example.test", visits: 2)
            let section = StartPageFrequentSitesSection(sites: [site], browser: browser, coordinator: source, tab: owner, settings: source.settings)
            section.tile(site).onOpenInNewWindow(false)
        case .startHistory:
            let section = StartPageHistorySection(entries: [entry], browser: browser, coordinator: source, tab: owner)
            let row = section.row(entry)
            if let owner {
                let activeSection = StartPageHistorySection(entries: [entry], browser: browser, coordinator: source, tab: browser.activeTab)
                try #require(browser.activeTab !== owner)
                #expect(row != activeSection.row(entry))
            }
            let open = try #require(row.onOpenInNewWindow)
            open(false)
        case .history:
            let owner = try #require(owner)
            let active = try #require(browser.activeTab)
            let history = HistoryView(browser: browser, coordinator: source, tab: owner)
            let activeHistory = HistoryView(browser: browser, coordinator: source, tab: active)
            let line = HistoryView.Line(row: .init(id: entry.id, entry: entry, visitIDs: [], trail: nil), indent: 0)
            let row = history.row(line)
            #expect(row != activeHistory.row(line))
            let open = try #require(row.onOpenInNewWindow)
            open(false)
        }
    }

    private func withProfile(_ action: (BrowserApplication, Profile) throws -> Void) async throws {
        let app = BrowserApplication()
        let catalog = ProfileStore.shared
        let originalSelection = catalog.current
        let profile = catalog.add(name: "Window links")
        let result = Result { try action(app, profile) }
        app.windows.forEach { $0.closeWindow() }
        try await app.clearDataOnQuitIfNeeded()
        await catalog.remove(profile)
        catalog.markCurrent(originalSelection)
        try result.get()
    }

    @Test func aLinkUsesItsSourceProfileAndOpensWithoutAnExtraStartPage() async throws {
        let server = try await HTTPFixtureServer.start(routes: ["/new-window": .html("<title>New window</title>")])
        defer { withExtendedLifetime(server) {} }
        let url = try server.url("/new-window")
        try await withProfile { app, profile in
            let source = app.newWindow(profile: profile, show: false)
            let other = app.newWindow(profile: .original(), show: false)
            app.focus(other)
            #expect(source.profiles.current == profile)
            let tab = try #require(source.browser.activeTab)
            let view = try #require(tab.page.webKit as? TabWebView)

            view.onOpenLinkInNewWindow?(url, false)

            let opened = try #require(app.windows.last)
            #expect(opened !== source && opened !== other)
            #expect(opened.browser.context === source.browser.context)
            #expect(opened.browser.tabs.count == 1)
            #expect(opened.browser.activeTab?.urlString == url.absoluteString)
            #expect(source.browser.activeTab === tab)
            // The source window may show the new window's page as a shared Space tab, and nothing else of its own.
            #expect(source.browser.tabs.filter { $0.spaceTabID == nil }.count == 1)
        }
    }

    @Test func privateLinkWindowsAreIndependentAndRetainTheirSettingsOwner() async throws {
        let server = try await HTTPFixtureServer.start(routes: ["/private-link": .html("<title>Private link</title>")])
        defer { withExtendedLifetime(server) {} }
        let url = try server.url("/private-link")
        try await withProfile { app, profile in
            let source = app.newWindow(profile: profile, show: false)
            let first = try #require(source.openLinkInNewWindow(url, isPrivate: true))
            let second = try #require(first.openLinkInNewWindow(url))

            #expect(first.profiles.isPrivate && second.profiles.isPrivate)
            #expect(first.profiles.profileToReturnTo == profile)
            #expect(second.profiles.profileToReturnTo == profile)
            #expect(first.browser.context !== second.browser.context)
            #expect(first.browser.context.dataStore !== second.browser.context.dataStore)
            #expect(!first.browser.context.dataStore.isPersistent)
            #expect(first.browser.tabs.count == 1 && second.browser.tabs.count == 1)
            #expect(second.browser.activeTab?.urlString == url.absoluteString)
            first.closeWindow()
            #expect(first.openLinkInNewWindow(url) == nil)
            #expect(!second.isClosed)
        }
    }

    @Test func aMovedPagesWindowActionFollowsItsNewOwnerAndStopsAfterClose() throws {
        let database = AppDatabase.temporary()
        let context = BrowserProfileContext.shared(for: .original())
        let source = BrowserModel(context: context, windowID: UUID(), database: database)
        let destination = BrowserModel(context: context, windowID: UUID(), database: database)
        let tab = source.newTab()
        let view = try #require(tab.page.webKit as? TabWebView)
        var sourceRequests = 0
        var destinationRequests = 0
        source.onOpenInNewWindow = { _, _, _ in sourceRequests += 1 }
        destination.onOpenInNewWindow = { openedFrom, _, privately in
            #expect(openedFrom === tab)
            #expect(privately)
            destinationRequests += 1
        }
        let url = try #require(URL(string: "about:blank#transferred"))
        #expect(destination.adoptTab(tab, from: source))
        view.onOpenLinkInNewWindow?(url, true)
        #expect(sourceRequests == 0)
        #expect(destinationRequests == 1)

        let staleCallback = view.onOpenLinkInNewWindow
        destination.close(tab)
        staleCallback?(url, true)
        #expect(view.onOpenLinkInNewWindow == nil)
        #expect(destinationRequests == 1)
    }
}
