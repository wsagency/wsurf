// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import AppKit
import Foundation
import SwiftUI
import Testing
import WebKit

@testable import WSurf

@MainActor
@Suite(.serialized, .boundedWebViews)
struct ClosedTabAudioTests {
    private static let playerHTML = """
        <!doctype html><title>Audio Test</title>
        <p>Audio fixture</p>
        """

    private static let routes: [String: HTTPFixtureServer.Response] = [
        "/": .html(playerHTML),
    ]

    private func withProfile(_ name: String, _ body: @MainActor (Profile) async throws -> Void) async throws {
        let catalog = ProfileStore.shared
        let previous = catalog.current
        let profile = catalog.add(name: name)
        var failure: (any Error)?
        do {
            try await body(profile)
        } catch {
            failure = error
        }
        await catalog.remove(profile)
        catalog.markCurrent(previous)
        if let failure {
            throw failure
        }
    }

    @Test(arguments: [BrowserEngine.webKit, .chromium])
    func closingAnAudibleTabTearsDownItsPageAndReleasesMediaState(engine: BrowserEngine) async throws {
        let server = try await HTTPFixtureServer.start(routes: Self.routes)
        let url = try server.url("/")
        let catalog = ProfileStore.shared
        let previous = catalog.current
        let profile = catalog.add(name: "Closed tab audio")
        LiveWindowRig.useSharedDataStore(for: profile)
        let context = BrowserProfileContext.shared(for: profile)
        context.sitePermissions.setEngine(engine, for: SitePermissions.origin(for: url))
        let app = BrowserApplication(defaults: InMemoryUserDefaults(inheriting: .standard), notifications: NotificationCenter())
        let main = app.newWindow(profile: profile, show: false)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 420),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 420))
        let shelf = WebViewParkingShelf(frame: .zero)
        root.addSubview(shelf)
        window.contentView = root

        var failure: (any Error)?
        var closedTab: BrowserTab?
        var watchedTab: BrowserTab?
        do {
            main.settings.showsLyrics = true
            let keeper = main.browser.addPage("https://keeper.example/")
            let secondary = main.browser.addPage("https://lyrics.example/")
            watchedTab = secondary
            let tab = main.browser.newTab(url: url, activate: false)
            closedTab = tab
            let page = tab.page
            let container = WebViewContainer(page: page)
            container.parksWhenIdle = true
            container.frame = NSRect(x: 0, y: 0, width: 640, height: 420)
            root.addSubview(container)

            try #require(await waitUntil { page.title == "Audio Test" && !page.isLoading })
            #expect(page.engine == engine)

            main.media.receiveScriptMessage("audio:1", from: page, isMainFrame: true)
            main.controlPlayback(in: tab)
            main.watchForLyrics(secondary)
            try #require(tab.isPlayingAudio)
            try #require(main.media.controlledTabID == tab.id)
            try #require(main.media.watched.controlledTabID == secondary.id)
            try #require(app.audibleTabs(for: main).map(\.id) == [tab.id])

            main.browser.activate(keeper)
            main.browser.close(tab)
            container.uninstall()

            #expect(tab.isClosed)
            #expect(!tab.isPlayingAudio)
            #expect(page.isClosed)
            #expect(page.suppressesParking)
            #expect(page.window == nil)
            #expect(shelf.subviews.isEmpty)
            #expect(MediaCenter.pageAudio.object(forKey: page) == nil)
            #expect(main.media.controlledTabID == nil)
            #expect(main.media.watched.controlledTabID == secondary.id)
            #expect(app.audibleTabs(for: main).isEmpty)

            main.browser.close(secondary)
            #expect(main.media.watched.controlledTabID == nil)

            await tab.waitForRetirement()
            await secondary.waitForRetirement()
        } catch {
            failure = error
        }
        window.close()
        for coordinator in app.windows {
            coordinator.closeWindow()
        }
        await closedTab?.waitForRetirement()
        await watchedTab?.waitForRetirement()
        await ChromiumRuntime.shared.releaseContext(contextID: context.contextID)
        await catalog.remove(profile)
        await LiveWindowRig.releaseSharedDataStore(for: profile)
        catalog.markCurrent(previous)
        withExtendedLifetime(server) {}
        if let failure {
            throw failure
        }
    }

    @Test func dismissingAPeekSilencesItImmediatelyAndStillDetachesAfterPanelRelease() async throws {
        try await withProfile("Peek dismissal") { profile in
            let app = BrowserApplication(defaults: InMemoryUserDefaults(inheriting: .standard), notifications: NotificationCenter())
            let main = app.newWindow(profile: profile, show: false)
            let opener = main.browser.addPage("https://opener.example/")
            let peekURL = try #require(URL(string: "https://video.example/watch"))
            let peekTab = main.browser.makePeekTab(peekURL, from: opener)
            let peekPage = peekTab.page
            peekTab.isPlayingAudio = true

            var panel: PeekPanel? = PeekPanel()
            panel?.show(peekTab, from: opener.id, at: .zero)

            #expect(panel?.dismiss(using: main.browser) == true)
            #expect(!peekTab.isPlayingAudio)
            #expect(peekPage.suppressesParking)

            panel = nil
            #expect(await waitUntil(timeout: .seconds(2)) { peekTab.isClosed && peekPage.isClosed })
            await peekTab.waitForRetirement()

            for coordinator in app.windows {
                coordinator.closeWindow()
            }
        }
    }

    @Test func sidebarTabSplitAndFavoriteViewsRenderAudioIndicatorInFullAndIconModes() throws {
        let rig = SidebarRowRig(space: "ClosedTabAudioTests")
        defer { rig.restore() }
        defer { rig.browser.closeAllTabs(saving: false) }

        let tab = rig.browser.addPage("https://music.example/")
        tab.title = "Live Set"

        func diffPixelCount(between first: SidebarRowRig.Picture, and second: SidebarRowRig.Picture) throws -> Int {
            var count = 0
            let width = Int(min(
                CGFloat(first.bitmap.pixelsWide) / first.scale,
                CGFloat(second.bitmap.pixelsWide) / second.scale
            ))
            let height = Int(min(
                CGFloat(first.bitmap.pixelsHigh) / first.scale,
                CGFloat(second.bitmap.pixelsHigh) / second.scale
            ))
            for y in 1..<(height - 1) {
                for x in 1..<(width - 1) {
                    let firstColor = try first.color(x: CGFloat(x), y: CGFloat(y))
                    let secondColor = try second.color(x: CGFloat(x), y: CGFloat(y))
                    let delta = max(
                        abs(firstColor.redComponent - secondColor.redComponent),
                        abs(firstColor.greenComponent - secondColor.greenComponent),
                        abs(firstColor.blueComponent - secondColor.blueComponent)
                    )
                    if delta > 0.05 {
                        count += 1
                    }
                }
            }
            return count
        }

        // Icon-only tab row gains the speaker badge when playing audio.
        let iconsQuiet = try rig.picture(of: rig.sidebar(
            SidebarTabRow(tab: tab, depth: 0, context: rig.context),
            width: 44,
            height: rig.rowHeight,
            style: .icons
        ))
        tab.isPlayingAudio = true
        let iconsPlaying = try rig.picture(of: rig.sidebar(
            SidebarTabRow(tab: tab, depth: 0, context: rig.context),
            width: 44,
            height: rig.rowHeight,
            style: .icons
        ))
        #expect(try diffPixelCount(between: iconsQuiet, and: iconsPlaying) > 0)

        // Favorites tile gains the speaker badge when playing or muted.
        tab.isPlayingAudio = false
        let favoriteQuiet = try rig.picture(of: rig.sidebar(
            SidebarFavoriteButton(tab: tab, browser: rig.browser, coordinator: rig.coordinator),
            width: 48,
            height: 36,
            style: .full
        ))
        tab.isMuted = true
        let favoriteMuted = try rig.picture(of: rig.sidebar(
            SidebarFavoriteButton(tab: tab, browser: rig.browser, coordinator: rig.coordinator),
            width: 48,
            height: 36,
            style: .full
        ))
        #expect(try diffPixelCount(between: favoriteQuiet, and: favoriteMuted) > 0)

        // Icon-only split row renders the compact speaker badge when a pane plays audio.
        let second = rig.browser.addPage("https://docs.example/")
        second.title = "Docs"
        rig.browser.split(tab, with: second, axis: .sideBySide)
        let split = try #require(rig.browser.splits.split(containing: tab.id))

        tab.isMuted = false
        tab.isPlayingAudio = false
        let splitQuiet = try rig.picture(of: rig.sidebar(
            SidebarSplitRow(leading: tab, split: split, depth: 0, context: rig.context),
            width: 44,
            height: rig.rowHeight * 2 + SidebarMetrics.rowVerticalSpacing(settings: BrowserSettings.application),
            style: .icons
        ))
        tab.isPlayingAudio = true
        let splitPlaying = try rig.picture(of: rig.sidebar(
            SidebarSplitRow(leading: tab, split: split, depth: 0, context: rig.context),
            width: 44,
            height: rig.rowHeight * 2 + SidebarMetrics.rowVerticalSpacing(settings: BrowserSettings.application),
            style: .icons
        ))
        #expect(try diffPixelCount(between: splitQuiet, and: splitPlaying) > 0)
    }
}
