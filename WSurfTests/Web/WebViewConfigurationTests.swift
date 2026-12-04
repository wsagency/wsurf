// SPDX-FileCopyrightText: 2026 Kavoye
// SPDX-License-Identifier: Apache-2.0 AND BUSL-1.1
// Modified for WSurf by wsagency in 2026; based on Linen by Kavoye.
// Linen portions: Apache-2.0; WSurf modifications: BUSL-1.1. See NOTICE.

import Foundation
import Testing
import WebKit

@testable import WSurf

@MainActor
struct WebViewConfigurationTests {
    @Test(.boundedWebViews) func configurationsSurviveOtherViewsBeingReleased() async throws {
        let survivor = WKWebView(frame: .zero, configuration: WebViewPool.makeConfiguration())
        weak var released: WKWebView?
        do {
            let temporary = WKWebView(frame: .zero, configuration: WebViewPool.makeConfiguration())
            released = temporary
            temporary.loadHTMLString("<title>Temporary</title>", baseURL: nil)
            try #require(await waitUntil { !temporary.isLoading && temporary.title == "Temporary" })
        }
        try #require(await waitUntil { released == nil })
        survivor.loadHTMLString("<title>Survivor</title>", baseURL: nil)
        try #require(await waitUntil { !survivor.isLoading && survivor.title == "Survivor" })
    }

    /// A shallow copy hands out the template's own preferences, which would
    /// make one tab's settings every tab's.
    @Test func aConfigurationKeepsItsOwnPreferences() {
        let first = WebViewPool.makeConfiguration()
        let second = WebViewPool.makeConfiguration()

        #expect(first.preferences !== second.preferences)
        #expect(first.defaultWebpagePreferences !== second.defaultWebpagePreferences)
    }

    @Test func turningJavaScriptOffForOnePageLeavesTheOthersAlone() {
        let first = WebViewPool.makeConfiguration()
        let second = WebViewPool.makeConfiguration()

        first.defaultWebpagePreferences.allowsContentJavaScript = false

        #expect(second.defaultWebpagePreferences.allowsContentJavaScript)
    }

    @Test(.boundedWebViews) func theLinkPreviewUsesItsInitiatingContextSettings() async throws {
        let context = BrowserProfileContext(profile: .privateBrowsing())
        context.settings.javaScriptEnabled = false

        let tab = context.webViewPool.makeColdView()
        let configuration = LinkPeekLoader.configuration(context: context)

        #expect(!tab.configuration.defaultWebpagePreferences.allowsContentJavaScript)
        #expect(!configuration.defaultWebpagePreferences.allowsContentJavaScript)
        #expect(!configuration.websiteDataStore.isPersistent)
    }

    /// A user script belongs to the page it was put in. The copy shares its
    /// content controller, so every configuration takes a fresh one.
    @Test func aScriptInOneConfigurationStaysThere() {
        let first = WebViewPool.makeConfiguration()
        let second = WebViewPool.makeConfiguration()

        first.userContentController.addUserScript(WKUserScript(
            source: "void 0",
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))

        #expect(!second.userContentController.userScripts.contains { $0.source == "void 0" })
        #expect(second.userContentController.userScripts.contains { $0.source == PageFrameRegistry.script })
    }

    @Test(.boundedWebViews) func aBuiltViewKeepsItsOwnPreferences() {
        let pool = BrowserProfileContext.shared(for: .original()).webViewPool
        let first = pool.makeColdView()
        let second = pool.makeColdView()

        #expect(first.configuration.preferences !== second.configuration.preferences)
    }

    /// WebKit web content needs plain HTTP loads (including http:// -> https:// redirects)
    /// without ATS -1022 failures, while remote app URLSession traffic stays strictly ATS-enforced.
    @Test func appTransportSecurityAllowsWebContentAndLocalNetworkingOnly() throws {
        let ats = try #require(
            Bundle.main.object(forInfoDictionaryKey: "NSAppTransportSecurity") as? [String: Any]
        )
        #expect(ats["NSAllowsArbitraryLoadsInWebContent"] as? Bool == true)
        #expect(ats["NSAllowsLocalNetworking"] as? Bool == true)
        #expect(ats["NSAllowsArbitraryLoads"] as? Bool != true)
    }
}
