// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import Foundation
import Testing

@testable import WSurf

extension OpenInNewTabTests {
    enum PopupEngineCase: CaseIterable, Sendable {
        case unconfigured, explicitWebKit, webKitOnly
    }

    /// An unconfigured cross-site pop-up from a Chromium page inherits Chromium and keeps `window.opener`;
    /// an explicit WebKit site default or a WebKit-only sign-in origin falls back to a plain WebKit tab without `window.opener`.
    @Test(arguments: PopupEngineCase.allCases)
    func aChromiumPopupFollowsItsSitesEngine(mode: PopupEngineCase) async throws {
        try await withRig(.chromium) { rig in
            let popupURL = try #require(URL(string: "http://localhost:\(rig.url.port ?? 0)/"))
            let popupOrigin = SitePermissions.origin(for: popupURL)
            switch mode {
            case .unconfigured, .webKitOnly:
                rig.permissions.clearEngine(for: popupOrigin)
            case .explicitWebKit:
                rig.permissions.setEngine(.webKit, for: popupOrigin)
            }

            let expectsWebKit = mode != .unconfigured
            let runPopupCheck: () async throws -> Void = {
                rig.showOpenedTabs()
                try await rig.click("crossOauth")
                let landed = try expectOpened(await waitForAnyTab(in: rig), by: rig, "a cross-site pop-up")
                let expectedEngine: BrowserEngine = expectsWebKit ? .webKit : .chromium
                try #require(await waitUntil {
                    landed.liveView?.engine == expectedEngine && landed.urlString.hasSuffix("/popup")
                }, "\(landed.urlString)")
                if expectsWebKit {
                    try await rig.settle()
                    #expect(try await rig.evaluate("window.__popup === null") as? Bool == true, "the page got no window")
                    #expect(try await !rig.messages().contains("{\"from\":\"popup\"}"), "no opener")
                } else {
                    try #require(await waitUntil {
                        try await rig.messages().contains("{\"from\":\"popup\"}")
                    }, "the pop-up reached window.opener")
                    #expect(try await rig.evaluate("window.__popup !== null") as? Bool == true)
                }
            }

            if mode == .webKitOnly {
                try await SitePermissions.withWebKitOnlyOriginForTesting(popupOrigin) {
                    try await runPopupCheck()
                }
            } else {
                try await runPopupCheck()
            }
        }
    }
}
