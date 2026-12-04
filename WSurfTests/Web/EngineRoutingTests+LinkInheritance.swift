// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import AppKit
import Foundation
import Testing
import WebKit

@testable import WSurf

extension EngineRoutingTests {
    @Test(.boundedWebViews, arguments: ["savedChromium", "pinnedChromium"])
    func sameTabLinksInheritChromiumAcrossUnconfiguredSitesAndSwitchForWebKitOnly(mode: String) async throws {
        let permissions = temporaryPermissions()
        let first = try #require(URL(string: "https://first.example/start"))
        let second = try #require(URL(string: "https://second.example/next"))
        let third = try #require(URL(string: "https://third.example/deep"))
        let explicitWK = try #require(URL(string: "https://explicit-wk.example/page"))
        let google = try #require(URL(string: "https://accounts.google.com/ServiceLogin"))
        if mode == "savedChromium" {
            permissions.setEngine(.chromium, for: SitePermissions.origin(for: first))
        }
        permissions.setEngine(.webKit, for: SitePermissions.origin(for: explicitWK))
        let browser = BrowserModel(database: .temporary(), sitePermissions: permissions)
        defer { browser.closeAllTabs(saving: false) }

        let tab = browser.makeTab(for: mode == "savedChromium" ? first : nil)
        browser.tabs.append(tab)
        tab.urlString = first.absoluteString
        if mode == "pinnedChromium" {
            #expect(await browser.setEngine(.chromium, for: tab))
        } else {
            try #require(tab.page.engine == .chromium)
        }
        tab.committedURL = first

        // Link from first (CR) -> second (unconfigured) inherits CR instead of bouncing to WK.
        #expect(tab.permitsEngineNavigation(URLRequest(url: second), isMainFrame: true))
        #expect(tab.inheritedEngine == .chromium)
        #expect(tab.loadedEngine == .chromium)
        tab.committedURL = second
        tab.urlString = second.absoluteString

        // Transitive link from second (CR via inheritance) -> third (unconfigured) stays CR.
        #expect(tab.permitsEngineNavigation(URLRequest(url: third), isMainFrame: true))
        #expect(tab.inheritedEngine == .chromium)
        #expect(tab.loadedEngine == .chromium)
        tab.committedURL = third
        tab.urlString = third.absoluteString

        // Explicit WebKit site default beats inherited Chromium and clears incompatible inheritedEngine.
        #expect(!tab.permitsEngineNavigation(URLRequest(url: explicitWK), isMainFrame: true))
        _ = await tab.waitForPendingNavigation()
        #expect(tab.loadedEngine == .webKit)
        #expect(tab.inheritedEngine == nil)

        // Resetting explicit WebKit returns the site to unconfigured so links from Chromium inherit again.
        #expect(await browser.resetEngine(for: SitePermissions.origin(for: explicitWK)))
        try #require(permissions.storedEngine(for: SitePermissions.origin(for: explicitWK)) == nil)
        #expect(!tab.permitsEngineNavigation(URLRequest(url: first), isMainFrame: true))
        _ = await tab.waitForPendingNavigation()
        tab.committedURL = first
        #expect(tab.permitsEngineNavigation(URLRequest(url: explicitWK), isMainFrame: true))
        #expect(tab.inheritedEngine == .chromium)
        #expect(tab.loadedEngine == .chromium)
        tab.committedURL = explicitWK
        tab.urlString = explicitWK.absoluteString

        // Navigating from CR to a WebKit-only origin still switches to WebKit and clears incompatible inheritedEngine.
        #expect(!tab.permitsEngineNavigation(URLRequest(url: google), isMainFrame: true))
        _ = await tab.waitForPendingNavigation()
        #expect(tab.loadedEngine == .webKit)
        #expect(tab.inheritedEngine == nil)
    }

    @Test(.boundedWebViews) func newTabScriptTabPeekAndNewWindowsInheritSourceEngineAndHonorExplicitOverrides() async throws {
        try await withIsolatedProfile("Engine inherit window test") { app, profile in
            let sourceCR = try #require(URL(string: "https://source-cr.example/home"))
            let sourceWK = try #require(URL(string: "https://source-wk.example/home"))
            let unconfigured = try #require(URL(string: "https://unconfigured.example/article"))
            let explicitCR = try #require(URL(string: "https://explicit-cr.example/app"))
            let explicitWK = try #require(URL(string: "https://explicit-wk.example/app"))
            let google = try #require(URL(string: "https://accounts.google.com/ServiceLogin"))

            let coordinator = app.newWindow(profile: profile, settingsOwner: profile, show: false)
            coordinator.browser.sitePermissions.setEngine(.chromium, for: SitePermissions.origin(for: sourceCR))
            coordinator.browser.sitePermissions.setEngine(.chromium, for: SitePermissions.origin(for: explicitCR))
            coordinator.browser.sitePermissions.setEngine(.webKit, for: SitePermissions.origin(for: explicitWK))

            let crTab = coordinator.browser.makeTab(for: sourceCR)
            coordinator.browser.tabs.append(crTab)
            crTab.urlString = sourceCR.absoluteString
            try #require(crTab.page.engine == .chromium)
            crTab.committedURL = sourceCR

            // New tab (Ctrl/Cmd-click / context menu) from CR inherits CR.
            crTab.onOpenInNewTab?(unconfigured, true)
            let crChildTab = try #require(coordinator.browser.tabs.first { $0 !== crTab && $0.urlString == unconfigured.absoluteString })
            _ = await crChildTab.waitForPendingNavigation()
            #expect(crChildTab.inheritedEngine == .chromium)
            #expect(crChildTab.loadedEngine == .chromium)

            // Script-opened tab from CR inherits CR.
            crTab.onOpenScriptTab?(unconfigured)
            let crScriptTab = try #require(coordinator.browser.tabs.last {
                $0 !== crTab && $0 !== crChildTab && $0.urlString == unconfigured.absoluteString
            })
            _ = await crScriptTab.waitForPendingNavigation()
            #expect(crScriptTab.inheritedEngine == .chromium)
            #expect(crScriptTab.loadedEngine == .chromium)

            // Peek from CR inherits CR, while Peek to an explicit WebKit site opens in WebKit without stale inheritance.
            let peekTab = coordinator.browser.makePeekTab(unconfigured, from: crTab)
            _ = await peekTab.waitForPendingNavigation()
            #expect(peekTab.inheritedEngine == .chromium)
            #expect(peekTab.loadedEngine == .chromium)
            peekTab.detach()

            let explicitWKPeek = coordinator.browser.makePeekTab(explicitWK, from: crTab)
            _ = await explicitWKPeek.waitForPendingNavigation()
            #expect(explicitWKPeek.inheritedEngine == nil)
            #expect(explicitWKPeek.loadedEngine == .webKit)
            explicitWKPeek.detach()

            // New tab and New Window to an explicit WebKit site honor WebKit and clear stale inheritedEngine.
            crTab.onOpenInNewTab?(explicitWK, true)
            let explicitWKTab = try #require(coordinator.browser.tabs.first { $0.urlString == explicitWK.absoluteString })
            _ = await explicitWKTab.waitForPendingNavigation()
            #expect(explicitWKTab.inheritedEngine == nil)
            #expect(explicitWKTab.loadedEngine == .webKit)

            let explicitWKWin = try #require(coordinator.openLinkInNewWindow(explicitWK, isPrivate: false, from: crTab))
            let explicitWKWinTab = try #require(explicitWKWin.browser.activeTab)
            _ = await explicitWKWinTab.waitForPendingNavigation()
            #expect(explicitWKWinTab.inheritedEngine == nil)
            #expect(explicitWKWinTab.loadedEngine == .webKit)

            // New Window and New Private Window from CR inherit CR without leaking an active Chromium signInEngine.
            let regularWin = try #require(coordinator.openLinkInNewWindow(unconfigured, isPrivate: false, from: crTab))
            let regularOpened = try #require(regularWin.browser.activeTab)
            _ = await regularOpened.waitForPendingNavigation()
            #expect(regularOpened.inheritedEngine == .chromium)
            #expect(regularOpened.loadedEngine == .chromium)

            crTab.signInEngine = .chromium
            try #require(crTab.openerSignInContext != nil)
            let privateWin = try #require(coordinator.openLinkInNewWindow(unconfigured, isPrivate: true, from: crTab))
            let privateOpened = try #require(privateWin.browser.activeTab)
            _ = await privateOpened.waitForPendingNavigation()
            crTab.signInEngine = nil
            #expect(privateOpened.inheritedEngine == .chromium)
            #expect(privateOpened.signInEngine == nil)
            #expect(privateOpened.pendingOpenerSignIn == nil)
            #expect(privateOpened.loadedEngine == .chromium)

            // Google sign-in opened in new tab from CR still opens in WK and clears inheritedEngine.
            crTab.onOpenInNewTab?(google, true)
            let googleTab = try #require(coordinator.browser.tabs.first { $0.urlString == google.absoluteString })
            _ = await googleTab.waitForPendingNavigation()
            #expect(googleTab.loadedEngine == .webKit)
            #expect(googleTab.inheritedEngine == nil)

            // From a WK page: unconfigured link stays WK, explicit CR site still switches to CR.
            let wkTab = coordinator.browser.makeTab(for: sourceWK)
            coordinator.browser.tabs.append(wkTab)
            wkTab.urlString = sourceWK.absoluteString
            try #require(wkTab.page.engine == .webKit)
            wkTab.committedURL = sourceWK

            let beforeWKChildIDs = Set(coordinator.browser.tabs.map(\.id))
            wkTab.onOpenInNewTab?(unconfigured, true)
            let wkChild = try #require(coordinator.browser.tabs.first { !beforeWKChildIDs.contains($0.id) })
            _ = await wkChild.waitForPendingNavigation()
            #expect(wkChild.inheritedEngine == .webKit)
            #expect(wkChild.loadedEngine == .webKit)

            wkTab.onOpenInNewTab?(explicitCR, true)
            let explicitChild = try #require(coordinator.browser.tabs.first { $0.urlString == explicitCR.absoluteString })
            _ = await explicitChild.waitForPendingNavigation()
            #expect(explicitChild.loadedEngine == .chromium)
        }
    }

    @Test(.boundedWebViews) func comparisonAndAgentDefaultOverridesTakePrecedenceOverLinkInheritance() async throws {
        try await withIsolatedProfile("Engine override precedence") { app, profile in
            let sourceCR = try #require(URL(string: "https://source-cr.example/home"))
            let sourceWK = try #require(URL(string: "https://source-wk.example/home"))
            let unconfigured = try #require(URL(string: "https://unconfigured.example/article"))

            let coordinator = app.newWindow(profile: profile, settingsOwner: profile, show: false)

            // A comparison tab (`engineOverride`) opening an unconfigured site does not pass inheritedEngine.
            let comparisonTab = coordinator.browser.makeTab(for: nil)
            comparisonTab.engineOverride = .chromium
            comparisonTab.urlString = sourceCR.absoluteString
            comparisonTab.committedURL = sourceCR
            coordinator.browser.tabs.append(comparisonTab)
            try #require(comparisonTab.linkInheritedEngine == nil)
            comparisonTab.onOpenInNewTab?(unconfigured, true)
            let comparisonChild = try #require(coordinator.browser.tabs.first {
                $0 !== comparisonTab && $0.urlString == unconfigured.absoluteString
            })
            _ = await comparisonChild.waitForPendingNavigation()
            #expect(comparisonChild.inheritedEngine == nil)
            #expect(comparisonChild.loadedEngine == .webKit)

            // Agent Micro `defaultEngineOverride` (.chromium) wins over inherited .webKit engine.
            let companion = AgentCompanionInfo(hostName: "T3 Code", threadId: "engine-inherit", threadTitle: "Inherit")
            let agentCoordinator = app.openAgentMicroWindow(
                profile: profile,
                companion: companion,
                url: nil,
                engine: .chromium,
                floatOnTop: false,
                open: false
            )
            let wkAgentTab = agentCoordinator.browser.newTab(url: sourceWK, activate: true, transition: .agent)
            _ = await wkAgentTab.waitForPendingNavigation()
            #expect(await agentCoordinator.browser.setEngine(.webKit, for: wkAgentTab))
            try #require(wkAgentTab.page.engine == .webKit)
            wkAgentTab.committedURL = sourceWK
            let agentBeforeIDs = Set(agentCoordinator.browser.tabs.map(\.id))
            wkAgentTab.onOpenInNewTab?(unconfigured, true)
            let agentChild = try #require(agentCoordinator.browser.tabs.first { !agentBeforeIDs.contains($0.id) })
            _ = await agentChild.waitForPendingNavigation()
            #expect(agentChild.defaultEngineOverride == .chromium)
            #expect(agentCoordinator.browser.engine(for: agentChild) == .chromium)
            #expect(agentChild.loadedEngine == .chromium)
            #expect(agentChild.inheritedEngine == nil)
            #expect(!agentChild.canInheritLinkEngine(to: SitePermissions.origin(for: unconfigured)))

            let agentExplicitInherited = agentCoordinator.browser.openTab(
                unconfigured,
                openerSignIn: nil,
                inheritedEngine: .webKit,
                transition: .agent,
                byPerson: false
            )
            _ = await agentExplicitInherited.waitForPendingNavigation()
            #expect(agentExplicitInherited.defaultEngineOverride == .chromium)
            #expect(agentCoordinator.browser.engine(for: agentExplicitInherited) == .chromium)
            #expect(agentExplicitInherited.loadedEngine == .chromium)
            #expect(agentExplicitInherited.inheritedEngine == nil)
        }
    }

    @Test(.boundedWebViews) func addressBarReloadBackAndExplicitSwitchUpdateInheritedEngine() async throws {
        let permissions = temporaryPermissions()
        let first = try #require(URL(string: "https://cr-origin.example/"))
        let unconfigured = try #require(URL(string: "https://linked.example/page"))
        let unconfiguredTwo = try #require(URL(string: "https://linked-two.example/page"))
        let google = try #require(URL(string: "https://accounts.google.com/ServiceLogin"))
        permissions.setEngine(.chromium, for: SitePermissions.origin(for: first))
        let browser = BrowserModel(database: .temporary(), sitePermissions: permissions)
        defer { browser.closeAllTabs(saving: false) }

        let opener = browser.makeTab(for: first)
        browser.tabs.append(opener)
        opener.urlString = first.absoluteString
        try #require(opener.page.engine == .chromium)
        opener.committedURL = first

        // Open linked tab in CR via inheritance.
        opener.onOpenInNewTab?(unconfigured, true)
        let tab = try #require(browser.tabs.first { $0 !== opener })
        _ = await tab.waitForPendingNavigation()
        #expect(tab.inheritedEngine == .chromium)
        #expect(tab.loadedEngine == .chromium)
        tab.committedURL = unconfigured

        // Reload preserves inheritedEngine and stays CR.
        tab.load(unconfigured, transition: .reload, startedByUser: true, byPerson: true)
        _ = await tab.waitForPendingNavigation()
        #expect(tab.inheritedEngine == .chromium)
        #expect(tab.loadedEngine == .chromium)
        tab.committedURL = unconfigured

        // Switching to a WebKit-only origin via link saves inheritedEngineBeforeSwitch; Back restores CR + inheritedEngine.
        #expect(!tab.permitsEngineNavigation(URLRequest(url: google), isMainFrame: true))
        _ = await tab.waitForPendingNavigation()
        #expect(tab.loadedEngine == .webKit)
        #expect(tab.inheritedEngine == nil)
        #expect(tab.inheritedEngineBeforeSwitch == .chromium)
        #expect(tab.pageBeforeEngineSwitch?.url == unconfigured)
        tab.goBack()
        _ = await tab.waitForPendingNavigation()
        #expect(tab.inheritedEngine == .chromium)
        #expect(tab.loadedEngine == .chromium)

        // Fresh address bar visit clears inheritedEngine and returns to WK for unconfigured sites.
        tab.load(unconfiguredTwo, transition: .typed, startedByUser: true, byPerson: true)
        _ = await tab.waitForPendingNavigation()
        #expect(tab.inheritedEngine == nil)
        #expect(tab.loadedEngine == .webKit)

        // Explicit toolbar engine switch clears inheritedEngine.
        opener.onOpenInNewTab?(unconfigured, true)
        let switchedTab = try #require(browser.tabs.last { $0 !== opener && $0 !== tab })
        _ = await switchedTab.waitForPendingNavigation()
        #expect(switchedTab.inheritedEngine == .chromium)
        #expect(await browser.setEngine(.webKit, for: switchedTab))
        #expect(switchedTab.inheritedEngine == nil)
        #expect(switchedTab.loadedEngine == .webKit)
        switchedTab.committedURL = unconfigured
        #expect(switchedTab.permitsEngineNavigation(URLRequest(url: unconfiguredTwo), isMainFrame: true))
        #expect(switchedTab.inheritedEngine == .webKit)
        #expect(switchedTab.loadedEngine == .webKit)

        // Explicit Website Settings default switch clears inheritedEngine on tabs showing that origin.
        opener.onOpenInNewTab?(unconfigured, true)
        let settingsSwitchedTab = try #require(browser.tabs.last { $0 !== opener && $0 !== tab && $0 !== switchedTab })
        _ = await settingsSwitchedTab.waitForPendingNavigation()
        #expect(settingsSwitchedTab.inheritedEngine == .chromium)
        #expect(settingsSwitchedTab.loadedEngine == .chromium)
        #expect(await browser.setEngine(.webKit, for: SitePermissions.origin(for: unconfigured)))
        #expect(settingsSwitchedTab.inheritedEngine == nil)
        #expect(settingsSwitchedTab.loadedEngine == .webKit)
        settingsSwitchedTab.committedURL = unconfigured
        #expect(settingsSwitchedTab.permitsEngineNavigation(URLRequest(url: unconfiguredTwo), isMainFrame: true))
        #expect(settingsSwitchedTab.inheritedEngine == .webKit)
        #expect(settingsSwitchedTab.loadedEngine == .webKit)
    }

    func withIsolatedProfile(
        _ name: String,
        _ body: (BrowserApplication, Profile) async throws -> Void
    ) async throws {
        let app = BrowserApplication()
        let previousProfile = ProfileStore.shared.current
        let profile = ProfileStore.shared.add(name: name)
        ProfileStore.shared.markCurrent(profile, remember: false)
        Profile.dataStoreForTesting[profile.id] = .nonPersistent()
        var failure: Error?
        do {
            try await body(app, profile)
        } catch {
            failure = error
        }
        app.windows.forEach { $0.closeWindow() }
        try? await app.clearDataOnQuitIfNeeded()
        BrowserProfileContext.forget(profile.id)
        try? await Profile.eraseLocalData(profile)
        Profile.dataStoreForTesting[profile.id] = nil
        ProfileStore.shared.markCurrent(previousProfile, remember: false)
        await ProfileStore.shared.remove(profile)
        if let failure {
            throw failure
        }
    }
}
