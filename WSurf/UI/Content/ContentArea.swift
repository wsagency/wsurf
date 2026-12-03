// SPDX-FileCopyrightText: 2026 Kavoye
// SPDX-License-Identifier: Apache-2.0 AND BUSL-1.1
// Modified for WSurf by wsagency in 2026; based on Linen by Kavoye.
// Linen portions: Apache-2.0; WSurf modifications: BUSL-1.1. See NOTICE.

import AppKit
import SwiftUI

struct ContentArea: View {
    let browser: BrowserModel
    let coordinator: AppCoordinator
    let settingsWorkspace: SettingsWorkspace
    let canvasTrailingInset: CGFloat
    /// The Minimal window has no toolbar: the page starts at the theme's page spacing.
    var isFullHeight = false
    /// How far below the page's top edge the find bar sits; lower under a Minimal bar at the top.
    var findBarTop: CGFloat = 10

    @State private var pull = PullToRefreshMonitor()
    @State private var pullState = PullState.idle

    private var showStartPage: Bool {
        ChromeBand.showsStartPage(browser: browser)
    }

    private var showsPagePanelFill: Bool {
        if let panes = browser.splitPanes {
            return panes.allSatisfy { ChromeBand.showsStartPage(for: $0) }
        }
        return showStartPage || browser.activeTab?.internalPage != nil
    }

    var body: some View {
        LoomPageCanvas(
            trailingInset: canvasTrailingInset,
            showsPanelFill: showsPagePanelFill,
            topInset: isFullHeight ? BrowserSettings.application.chromeShape.pageSpacing : LoomChrome.canvasTop
        ) {
            page
        }
        .onAppear {
            pull.pageProvider = { browser.activeTab?.page }
            pull.isCovered = {
                coordinator.isPaletteOpen || coordinator.onboarding.isPresented || browser.activeTab?.reader.isActive == true
            }
            pull.onChange = { state, animation in
                if let animation {
                    withAnimation(animation) { pullState = state }
                } else {
                    pullState = state
                }
            }
            pull.start()
        }
        .onDisappear {
            pull.stop()
        }
        .onChange(of: browser.activeTab?.id) { _, _ in resetInlineAutofill() }
        .onChange(of: coordinator.isShowingSettings) { _, _ in resetInlineAutofill() }
        .animation(Theme.Motion.settle, value: browser.activeTab?.find.isActive)
    }

    private func resetInlineAutofill() {
        for tab in browser.tabs {
            if let page = tab.liveView ?? tab.retiredView {
                AutofillSuggestions.shared.reset(in: page)
            }
        }
    }

    private var pullsAWebPage: Bool {
        guard !coordinator.isShowingSettings else { return false }
        guard let tab = browser.activeTab else { return false }
        return tab.internalPage == nil && !showStartPage && browser.activeSplit == nil && !tab.reader.isActive
    }

    private var landing: SplitDropPlan.Target? {
        guard browser.activeSplit == nil, coordinator.sidebarDrag.source == .row else { return nil }
        return coordinator.sidebarDrag.target
    }

    private var page: some View {
        ZStack(alignment: .topLeading) {
            KeptAliveTabs(browser: browser, media: coordinator.media)

            Group {
                if let split = browser.activeSplit, let panes = browser.splitPanes {
                    SplitSurface(
                        browser: browser,
                        coordinator: coordinator,
                        settingsWorkspace: settingsWorkspace,
                        split: split,
                        panes: panes,
                        pull: pullState
                    )
                    .transition(.identity)
                } else if let tab = browser.activeTab, let internalPage = tab.internalPage {
                    InternalPageSurface(
                        page: internalPage,
                        tab: tab,
                        browser: browser,
                        coordinator: coordinator,
                        settingsWorkspace: settingsWorkspace
                    )
                    .transition(.identity)
                } else if let tab = browser.activeTab, !showStartPage {
                    ActiveWebSurface(tab: tab, coordinator: coordinator)
                        .transition(.identity)
                        .offset(y: pullState.offset)
                        .overlay(alignment: .top) {
                            tab.surfaceColor
                                .frame(height: pullState.offset)
                                .allowsHitTesting(false)
                        }
                } else {
                    StartPage(browser: browser, coordinator: coordinator, tab: browser.activeTab)
                        .transition(
                            .asymmetric(
                                insertion: .opacity.animation(Theme.Motion.settle),
                                removal: .move(edge: .top).combined(with: .opacity)
                            )
                        )
                }
            }

            if let landing {
                SplitLandingSlot(
                    outcome: .arrives,
                    topInset: 0
                )
                .frame(width: landing.slot.width, height: landing.slot.height)
                .offset(x: landing.slot.minX, y: landing.slot.minY)
                .animation(Theme.Motion.quick, value: landing)
                .zIndex(6)
            }

            if !coordinator.isShowingSettings, let tab = browser.activeTab, tab.find.isActive {
                HStack {
                    Spacer()
                    FindBar(session: tab.find)
                }
                .id(tab.id)
                .padding(.top, findBarTop)
                .padding(.trailing, 14)
                .zIndex(5)
                .transition(.move(edge: .top).combined(with: .opacity))
            }

            PeekSurface(browser: browser, coordinator: coordinator)
                .zIndex(8)

            if pullsAWebPage {
                PullIndicator(state: pullState)
                    .frame(maxWidth: .infinity)
                    .offset(y: pullState.offset / 2 - PullIndicator.size / 2)
                    .zIndex(4)
                    .allowsHitTesting(false)
            }

        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
            coordinator.sidebarDrag.contentFrameInWindow = frame
        }
        .animation(Theme.Motion.settle, value: browser.activeTab?.isLoading)
    }
}

private struct KeptAliveTabs: View {
    let browser: BrowserModel
    let media: MediaCenter

    var body: some View {
        let kept = browser.tabs.filter { tab in
            // `isMaterialised` is not observed (`liveView` is `@ObservationIgnored`); `isDeferred` is, and turns true when the
            // tab is unloaded, so the shelf drops the closed page instead of holding it until something else redraws.
            tab.isMaterialised && !tab.isDeferred
                && tab.id != browser.activeTab?.id
                && !browser.isVisibleInSplit(tab)
                && tab.internalPage == nil
                && (tab.isFavorite || tab.isPlayingAudio || media.controlledTabID == tab.id)
                && tab.page !== media.model.picturePage
        }
        ForEach(kept) { tab in
            // A favorite with nothing going on stays loaded and in its window but, once it has waited a while, hidden, so its page
            // runs no animation frames and paints nothing (`BrowserTab.reconsiderBackgroundHiding`).
            WebViewRepresentable(
                page: tab.page,
                parksWhenIdle: true,
                hidesPage: media.controlledTabID != tab.id && tab.hidesPageInBackground
            )
                .id(tab.id)
                .opacity(0)
                .allowsHitTesting(false)
        }
    }
}

private struct ActiveWebSurface: View {
    let tab: BrowserTab
    let coordinator: AppCoordinator

    var body: some View {
        WebViewRepresentable(
            page: tab.page,
            parksWhenIdle: true,
            onReady: { tab.webViewDidBecomeVisible() }
        )
            .id(tab.id)
            .background(tab.surfaceColor)
            .overlay {
                if !tab.hasPresentedContent {
                    Theme.windowBackground
                        .transition(.identity)
                }
            }
            .overlay {
                ReaderPresenter(tab: tab)
            }
            .onChange(of: tab.reader.isActive) { _, _ in
                tab.find.pageChanged()
            }
            .overlay(alignment: .bottomLeading) {
                LinkPreview(
                    address: tab.hoveredLink?.absoluteString,
                    intent: .of(coordinator.linkModifiers),
                    ground: tab.canvasColor
                )
            }
            .overlay {
                LinkPeekOverlay(peek: coordinator.linkPeek, tabID: tab.id)
            }
    }
}
