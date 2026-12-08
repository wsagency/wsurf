// SPDX-FileCopyrightText: 2026 Kavoye
// SPDX-License-Identifier: Apache-2.0 AND BUSL-1.1
// Modified for WSurf by wsagency in 2026; based on Linen by Kavoye.
// Linen portions: Apache-2.0; WSurf modifications: BUSL-1.1. See NOTICE.

import AppKit
import Foundation
import os
import WebKit

final class TabNavigationDelegate: NSObject, WKNavigationDelegate, WKUIDelegate {
    weak var tab: BrowserTab?
    private var pendingMainFrameURL: URL?
    private var mainFrameActionGeneration = 0

    /// Only the first navigation of a new window opened directly to a web address can close it on download.
    private enum InitialPopupNavigation {
        case awaitingNavigation
        case navigating
        case downloading(generation: Int)
    }
    private var initialPopupNavigation: InitialPopupNavigation?

    init(tab: BrowserTab) {
        self.tab = tab
    }

    /// WebKit asks this variant when it exists. A main-frame navigation takes the website's auto-play answer for the
    /// document it makes; every other decision is the one below.
    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        preferences: WKWebpagePreferences,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy, WKWebpagePreferences) -> Void
    ) {
        if let tab, navigationAction.targetFrame?.isMainFrame == true {
            SiteContentGuard.apply(
                SiteContentGuard.autoplay(for: navigationAction.request.url, permissions: tab.sitePermissions,
                                          settings: tab.context.settings),
                to: preferences
            )
        }
        // WebKit lets an HTML file read its folder whatever it was granted, so a downloaded page runs no script of its own. A
        // navigation with no target frame is a new window's own page, held to the same rule.
        if navigationAction.targetFrame?.isMainFrame != false, let url = navigationAction.request.url,
           !FileAccessScope.allowsScript(inFile: url) {
            preferences.allowsContentJavaScript = false
        }
        self.webView(webView, decidePolicyFor: navigationAction) { decisionHandler($0, preferences) }
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        if navigationAction.targetFrame?.isMainFrame == true {
            mainFrameActionGeneration &+= 1
        }
        // The script rule above covers a page's frames, so a frame may not bring a downloaded file into one that runs script, nor
        // any file into a downloaded page.
        if navigationAction.targetFrame?.isMainFrame == false {
            BrowserPage.from(webView)?.webKitFrameRevision &+= 1
        }
        if navigationAction.targetFrame?.isMainFrame == false, let url = navigationAction.request.url,
           FileAccessScope.refusesSubframe(to: url, inPageAt: webView.url) {
            decisionHandler(.cancel)
            return
        }
        if navigationAction.shouldPerformDownload {
            if navigationAction.targetFrame?.isMainFrame != false {
                pendingMainFrameURL = nil
            }
            if navigationAction.targetFrame?.isMainFrame == true {
                if case .awaitingNavigation = initialPopupNavigation {
                    initialPopupNavigation = .downloading(generation: mainFrameActionGeneration)
                }
            }
            decisionHandler(.download)
            return
        }
        if let url = navigationAction.request.url, SystemPages.isSystem(url) {
            decisionHandler(Self.reaches(url, by: navigationAction, in: tab) ? .allow : .cancel)
            return
        }
        if let url = navigationAction.request.url, !ExternalApp.staysInWebView(url) {
            offerExternalApp(url, for: navigationAction, in: webView)
            decisionHandler(.cancel)
            return
        }
        // A modifier click WSurf sent for an agent is not the person's: no Peek and no tab in front, only a background tab.
        if let tab, navigationAction.navigationType == .linkActivated,
           !navigationAction.modifierFlags.isDisjoint(with: [.command, .shift]) || navigationAction.buttonNumber == Self.middleButton,
           navigationAction.targetFrame?.isMainFrame != false,
           // Only a trusted click (the agent's native input) becomes a tab; a page's own synthetic Cmd-click stays a plain click.
           Self.isUserInitiated(navigationAction),
           BrowserPage.from(webView)?.isAutomatedInputRecent == true,
           let url = navigationAction.request.url {
            decisionHandler(.cancel)
            tab.onOpenScriptTab?(url)
            return
        }
        // A modifier is the person's only when they clicked: a page's own synthetic Cmd-click is a plain click.
        if let tab, let onOpenInNewTab = tab.onOpenInNewTab,
           navigationAction.navigationType == .linkActivated,
           navigationAction.modifierFlags.contains(.command)
               || navigationAction.buttonNumber == Self.middleButton,
           navigationAction.targetFrame?.isMainFrame != false,
           Self.isUserInitiated(navigationAction),
           let url = navigationAction.request.url {
            decisionHandler(.cancel)
            onOpenInNewTab(url, navigationAction.modifierFlags.contains(.shift))
            return
        }
        if let tab, let onOpenInPeek = tab.onOpenInPeek,
           navigationAction.navigationType == .linkActivated,
           navigationAction.modifierFlags == .shift,
           navigationAction.targetFrame?.isMainFrame != false,
           Self.isUserInitiated(navigationAction),
           let url = navigationAction.request.url {
            decisionHandler(.cancel)
            onOpenInPeek(url, Self.pointer(in: webView))
            return
        }
        if let tab, navigationAction.targetFrame?.isMainFrame != false {
            tab.rememberScrollOffset()
            if let mapped = Self.transition(for: navigationAction.navigationType) {
                tab.noteTransition(mapped)
            }
        }
        if let tab {
            let mainFrame = navigationAction.targetFrame?.isMainFrame == true
            let tracksSignIn = mainFrame && tab.signInEngine != nil
            let isRedirect = mainFrame && navigationAction.responds(to: NSSelectorFromString("_isRedirect"))
                && navigationAction.value(forKey: "_isRedirect") as? Bool == true
            // didStartProvisionalNavigation binds every initial link to its public WKNavigation. For a redirect, use
            // its navigation when available so an older redirect cannot act on behalf of a newer visit.
            let navigation = mainFrame && navigationAction.responds(to: NSSelectorFromString("_mainFrameNavigation"))
                ? BrowserPage.from(webView)?.navigation(for: navigationAction.value(forKey: "_mainFrameNavigation") as? WKNavigation) : nil
            if !tab.permitsEngineNavigation(
                navigationAction.request, isMainFrame: mainFrame, userLinkFrom: tracksSignIn ? Self.userLinkOrigin(navigationAction) : nil,
                navigation: navigation ?? (isRedirect ? tab.provisionalNavigation : nil), isRedirect: isRedirect
            ) {
                decisionHandler(.cancel)
                return
            }
        }

        guard let tab, let base = tab.extensionBaseURL,
              let url = navigationAction.request.url,
              url.scheme != "about",
              url.scheme != base.scheme || url.host != base.host
        else {
            tab?.autofillSave.submissions.navigationRequested(navigationAction)
            // The pending address is set only for a main-frame navigation that is allowed, after every refusal above.
            if navigationAction.targetFrame?.isMainFrame == true {
                pendingMainFrameURL = navigationAction.request.url
            }
            decisionHandler(.allow)
            return
        }
        decisionHandler(.cancel)
        tab.onNavigationOutsideExtension?(url)
    }

    /// Offers to hand `url` to its app on behalf of the page that navigated to it. The page itself never navigates.
    /// The source frame is captured now, while WebKit is still deciding, and proven later.
    private func offerExternalApp(_ url: URL, for action: WKNavigationAction, in webView: WKWebView) {
        guard let tab, let page = tab.liveView else {
            ExternalApp.noteDropped(url, .tabClosed)
            return
        }
        let requested = requestingOrigin(for: action)
        let source = PageFrameRegistry.shared.captureSourceFrame(action.sourceFrame, in: page)
        // A first HTTP redirect has no committed document to prove; its accepted request is the proof instead.
        let initialRedirect = source == nil && tab.committedNavigation == nil
            && action.sourceFrame.isMainFrame && action.targetFrame?.isMainFrame == true
            && !requested.isEmpty && action.responds(to: NSSelectorFromString("_isRedirect"))
            && action.value(forKey: "_isRedirect") as? Bool == true
        // A source that cannot be proven may still ask once, but it names no site, so nothing can be remembered.
        let origin = source == nil && !initialRedirect ? "" : requested
        let request = AppLinkRequest(
            tab: tab, webView: webView, page: page, document: tab.committedNavigation,
            source: source, origin: origin, generation: mainFrameActionGeneration,
            currentGeneration: { [weak self] in self?.mainFrameActionGeneration }
        )
        let policy = tab.externalApps
        let window = webView.window
        Task {
            await ExternalApp.offerToOpen(
                url, from: origin, policy: policy, in: window,
                staleness: { await request.staleness() },
                approvalStaleness: { await request.approvalStaleness() }
            )
        }
    }

    /// WebKit numbers the middle button 4, not NSEvent's 2.
    private static let middleButton = 4

    /// Only a person's link in the current top-level document can start a visit in a different engine.
    private static func userLinkOrigin(_ action: WKNavigationAction) -> String? {
        guard action.navigationType == .linkActivated, action.targetFrame?.isMainFrame == true, action.sourceFrame.isMainFrame,
              decidesPopUps, isUserInitiated(action), action.responds(to: NSSelectorFromString("_isRedirect")),
              action.value(forKey: "_isRedirect") as? Bool == false else { return nil }
        return frameOrigin(action.sourceFrame.securityOrigin)
    }

    private func requestingOrigin(for action: WKNavigationAction) -> String {
        let frame: WKFrameInfo? = action.sourceFrame
        guard let frame else { return "" }
        let sourceOrigin = Self.frameOrigin(frame.securityOrigin)
        // Redirects retain the old source document for main frames and iframes.
        // Only main-frame redirect provenance is tracked by this delegate.
        let selector = NSSelectorFromString("_isRedirect")
        let isRedirect = action.responds(to: selector) ? action.value(forKey: "_isRedirect") as? Bool : nil
        if isRedirect == true {
            return frame.isMainFrame ? SitePermissions.webOrigin(for: pendingMainFrameURL) : ""
        }
        if isRedirect == nil {
            guard frame.isMainFrame else { return "" }
            if pendingMainFrameURL != nil, SitePermissions.webOrigin(for: pendingMainFrameURL) != sourceOrigin {
                return ""
            }
        }
        return sourceOrigin
    }

    private static func frameOrigin(_ origin: WKSecurityOrigin) -> String {
        guard ["http", "https"].contains(origin.protocol.lowercased()), !origin.host.isEmpty else { return "" }
        var components = URLComponents()
        components.scheme = origin.protocol
        components.host = origin.host
        if origin.port != 0 {
            components.port = origin.port
        }
        return SitePermissions.webOrigin(for: components.url)
    }

    private static func reaches(
        _ url: URL,
        by action: WKNavigationAction,
        in tab: BrowserTab?
    ) -> Bool {
        guard let tab else { return false }
        if action.navigationType == .backForward || action.navigationType == .reload
            || tab.isRestoring {
            return true
        }
        return tab.permitsSystemPage(url)
    }

    private static func transition(
        for type: WKNavigationType
    ) -> HistoryStore.Transition? {
        switch type {
        case .linkActivated:
            .link
        case .formSubmitted, .formResubmitted:
            .formSubmit
        case .backForward:
            .backForward
        case .reload:
            .reload
        case .other:
            nil
        @unknown default:
            nil
        }
    }

    // MARK: - Second windows

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        guard let tab else { return nil }
        // The window the person chose from the context menu is theirs although WebKit does not say so; only that address is (`TabWebView`).
        let chosenFromMenu = (webView as? TabWebView)?.takeNewWindowChoice(for: navigationAction.request.url) == true
        // WebKit hands over every pop-up (`javaScriptCanOpenWindowsAutomatically`): one the person did not start obeys
        // the website's answer here, so the page's `window.open` stays WebKit's own.
        if tab.popups.effective.blocks, !chosenFromMenu, !Self.isUserInitiated(navigationAction) {
            if let url = navigationAction.request.url, url.scheme != "about" {
                tab.popups.note(url)
            }
            return nil
        }
        guard let onNewWindow = tab.onNewWindow else { return nil }

        // The window's first document may never be navigated (its opener can write it), so it starts under the opener's
        // auto-play answer; its own navigations then take their website's.
        SiteContentGuard.apply(
            SiteContentGuard.autoplay(for: webView.url, permissions: tab.sitePermissions, settings: tab.context.settings),
            to: configuration.defaultWebpagePreferences
        )
        let view = TabWebView(frame: webView.frame, configuration: configuration)
        tab.context.settings.apply(to: view)
        view.allowsBackForwardNavigationGestures = true
        view.allowsMagnification = true

        let modifiers = navigationAction.modifierFlags
        // A window an agent's input opened never takes the place of the person's tab.
        let activate = (!modifiers.contains(.command) || modifiers.contains(.shift)) && BrowserPage.from(webView)?.isAutomatedInputRecent != true
        let url = navigationAction.request.url
        let startsProvisional = !chosenFromMenu && !SitePermissions.webOrigin(for: url).isEmpty
        view.opensAsProvisionalDownloadPopup = startsProvisional
        onNewWindow(view, activate)
        view.opensAsProvisionalDownloadPopup = false
        if let delegate = view.navigationDelegate as? TabNavigationDelegate {
            delegate.tab?.resolveOpenerSignIn(for: url)
            if startsProvisional {
                delegate.initialPopupNavigation = .awaitingNavigation
            }
        }
        return view
    }

    /// `_isUserInitiated` (SPI): whether a person's click or key started a navigation. Without it WebKit keeps its own
    /// pop-up blocker (`BrowserSettings.apply`), and every pop-up that still reaches the tab counts as the person's.
    static let decidesPopUps = WKNavigationAction.instancesRespond(to: NSSelectorFromString("_isUserInitiated"))

    private static func isUserInitiated(_ action: WKNavigationAction) -> Bool {
        guard decidesPopUps else { return true }
        return action.value(forKey: "_isUserInitiated") as? Bool == true
    }

    func webViewDidClose(_ webView: WKWebView) {
        tab?.onCloseRequested?()
    }

    /// `WKUIDelegatePrivate`. WebKit tells the app itself, so these arrive even
    /// when the page cannot: spell them exactly or they never fire.
    @objc(_webView:mouseDidMoveOverElement:withFlags:userInfo:)
    func webView(
        _ webView: WKWebView,
        mouseDidMoveOverElement hitTestResult: NSObject?,
        withFlags flags: NSEvent.ModifierFlags,
        userInfo: Any?
    ) {
        var url: URL?
        if let hitTestResult,
           hitTestResult.responds(to: NSSelectorFromString("absoluteLinkURL")) {
            url = hitTestResult.value(forKey: "absoluteLinkURL") as? URL
        }
        (webView as? TabWebView)?.hoveredLinkURL = url
        tab?.noteHoveredLink(url, modifiers: flags, at: Self.pointer(in: webView))
    }

    static func pointer(in webView: NSView) -> CGPoint {
        guard let window = webView.window else { return .zero }
        let inWindow = window.convertPoint(fromScreen: NSEvent.mouseLocation)
        let inView = webView.convert(inWindow, from: nil)
        guard !webView.isFlipped else { return inView }
        return CGPoint(x: inView.x, y: webView.bounds.height - inView.y)
    }

    /// `WKUIDelegatePrivate`. Without an answer WebKit gives pages a zero `outerWidth`, `outerHeight`, `screenX` and
    /// `screenY`, which bot checks read as a headless browser. Safari answers with its window's frame, as here.
    @objc(_webView:getWindowFrameWithCompletionHandler:)
    func webView(_ webView: WKWebView, getWindowFrameWithCompletionHandler completionHandler: @escaping (CGRect) -> Void) {
        completionHandler(webView.window?.frame ?? .zero)
    }

    @objc(_webView:hasVideoInPictureInPictureDidChange:)
    func webView(_ webView: WKWebView, hasVideoInPictureInPictureDidChange isOut: Bool) {
        tab?.onPictureInPictureChanged?(isOut)
    }

    /// WebKit requires an on-screen destination before returning video from PiP.
    /// This callback lets the app restore a minimized window first.
    @objc(_webViewFullscreenMayReturnToInline:)
    func webViewFullscreenMayReturnToInline(_ webView: WKWebView) {
        tab?.onPictureReturnExpected?()
    }

    // MARK: - Page dialogs

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo
    ) async {
        await PageDialogs.alert(message, from: frame, over: webView, queue: tab?.dialogs)
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo
    ) async -> Bool {
        await PageDialogs.confirm(message, from: frame, over: webView, queue: tab?.dialogs)
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText:
            String?,
        initiatedByFrame frame: WKFrameInfo
    ) async -> String? {
        await PageDialogs.prompt(prompt, defaultText: defaultText, from: frame, over: webView, queue: tab?.dialogs)
    }

    func webView(
        _ webView: WKWebView,
        runOpenPanelWith parameters: WKOpenPanelParameters,
        initiatedByFrame frame: WKFrameInfo
    ) async -> [URL]? {
        guard let page = BrowserPage.from(webView) else { return nil }
        let selection = PageFileSelection.pending.object(forKey: page)
        // A chooser nobody planned, on a page out of sight or right after input WSurf sent for an agent, is not the person's.
        guard selection != nil || (!page.isParked && !page.isAutomatedInputRecent) else { return nil }
        let beforeObservation: String?
        if selection == nil {
            beforeObservation = nil
        } else {
            beforeObservation = await PageDriver.automationSnapshot(in: page)
        }
        if let selection {
            selection.requestedPanel = true
            guard !selection.isCompleted, selection.validate(), frame.isMainFrame,
                  frame.request.url == page.url,
                  SitePermissions.origin(for: frame.request.url) == selection.origin,
                  beforeObservation == selection.observationID else {
                selection.finish(nil)
                return nil
            }
        }
        let nativeParameters = PageFileSelection.Parameters(
            allowsMultipleSelection: parameters.allowsMultipleSelection,
            allowsDirectories: parameters.allowsDirectories
        )
        let files: [URL]?
        if let chooser = selection?.selectFiles {
            files = await chooser(nativeParameters)
        } else {
            files = await PageDialogs.chooseFiles(nativeParameters, in: webView.window) { panel in
                selection?.cancelPanel = { [weak panel] in panel?.cancel(nil) }
            }
        }
        if let selection {
            guard !selection.isCompleted, selection.validate(),
                  frame.request.url == page.url,
                  await PageDriver.automationSnapshot(in: page) == selection.observationID else {
                selection.finish(nil)
                return nil
            }
        }
        selection?.finish(files?.count)
        return files
    }

    // MARK: - The page's own print

    /// WebKit sends `window.print()` to this private selector. There is no
    /// public equivalent, so without it the call does nothing.
    @objc(_webView:printFrame:pdfFirstPageSize:completionHandler:)
    func webView(
        _ webView: WKWebView,
        printFrame frame: Any,
        pdfFirstPageSize: CGSize,
        completionHandler: @escaping () -> Void
    ) {
        guard let page = BrowserPage.from(webView) else { completionHandler(); return }
        PagePrinting.begin(for: page, then: completionHandler)
    }

    // MARK: - Media capture

    func webView(
        _ webView: WKWebView,
        decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
        initiatedBy frame: WKFrameInfo,
        type: WKMediaCaptureType
    ) async -> WKPermissionDecision {
        guard let tab else { return .deny }
        let wanted: [WebPermission]
        switch type {
        case .camera:
            wanted = [.camera]
        case .microphone:
            wanted = [.microphone]
        case .cameraAndMicrophone:
            wanted = [.camera, .microphone]
        @unknown default:
            return .deny
        }
        // WebKit lets one page capture at a time and mutes the others, and it counts a tab WSurf keeps alive off screen (a
        // favorite loading at launch, a parked tab) as visible. Granted at once, such a tab takes the camera and microphone from
        // the page in front, which Meet reports as muted by the system; so it waits until it is shown.
        guard await tab.untilOnScreen(webView) else { return .deny }
        for permission in wanted {
            guard await tab.permissions.decide(permission) else { return .deny }
        }
        return .grant
    }

    // MARK: - Downloads

    // WebKit's PDF viewer supplies its current bytes, including edits, through
    // these private UI delegate selectors. Chromium retains its native downloads.
    @objc(_webView:saveDataToFile:suggestedFilename:mimeType:originatingURL:)
    func webView(
        _ webView: WKWebView,
        saveDataToFile data: Data,
        suggestedFilename: String,
        mimeType: String,
        originatingURL: URL?
    ) {
        guard let tab, !tab.isClosed, tab.liveView?.webKit === webView,
              let save = tab.onSaveDocument else { return }
        Task { await save(data, suggestedFilename, originatingURL, false) }
    }

    @objc(_webView:shouldAllowPDFAtURL:toOpenFromFrame:completionHandler:)
    func webView(
        _ webView: WKWebView,
        shouldAllowPDFAtURL fileURL: URL,
        toOpenFromFrame frame: WKFrameInfo,
        completionHandler: @escaping (Bool) -> Void
    ) {
        // Never open WebKit's read-only, temporary file in Preview.
        completionHandler(false)
        guard let tab, !tab.isClosed, tab.liveView?.webKit === webView,
              let save = tab.onSaveDocument else { return }
        let source = frame.request.url
        let filename = tab.documentFilename(for: source) ?? fileURL.lastPathComponent
        Task {
            do {
                let data = try await Task.detached(priority: .userInitiated) {
                    try Data(contentsOf: fileURL)
                }.value
                await save(data, filename, source, true)
            } catch {
                Pipeline.log.error("PDF: reading WebKit's temporary copy failed")
                await PageDialogs.alert(error.localizedDescription, from: frame, over: webView)
            }
        }
    }

    nonisolated static func isAttachment(_ response: URLResponse) -> Bool {
        guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode),
              let disposition = response.value(forHTTPHeaderField: "Content-Disposition"),
              let token = disposition.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first
        else { return false }
        let asciiWhitespace = CharacterSet(charactersIn: " \t\r\n\u{000B}\u{000C}")
        return token.trimmingCharacters(in: asciiWhitespace).caseInsensitiveCompare("attachment") == .orderedSame
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void
    ) {
        let mainFramePage = navigationResponse.isForMainFrame ? BrowserPage.from(webView) : nil
        if let page = mainFramePage {
            PageFrameRegistry.shared.recordMainFrameResponse(navigationResponse, in: page)
        }
        if navigationResponse.isForMainFrame,
           let response = navigationResponse.response as? HTTPURLResponse, response.statusCode >= 400 {
            tab?.autofillSave.submissions.clear()
        }
        guard !navigationResponse.canShowMIMEType || Self.isAttachment(navigationResponse.response) else {
            mainFramePage?.onMainFrameResponse?(navigationResponse.response)
            decisionHandler(.allow)
            return
        }
        if navigationResponse.isForMainFrame {
            pendingMainFrameURL = nil
            if case .navigating = initialPopupNavigation {
                initialPopupNavigation = .downloading(generation: mainFrameActionGeneration)
            }
            if let page = mainFramePage {
                PageFrameRegistry.shared.mainFrameNavigationBecameDownload(in: page)
            }
        }
        decisionHandler(.download)
    }

    func webView(
        _ webView: WKWebView,
        navigationAction: WKNavigationAction,
        didBecome download: WKDownload
    ) {
        hand(download, source: navigationAction.request.url, mainFrame: navigationAction.targetFrame?.isMainFrame == true)
    }

    func webView(
        _ webView: WKWebView,
        navigationResponse: WKNavigationResponse,
        didBecome download: WKDownload
    ) {
        hand(download, source: navigationResponse.response.url, mainFrame: navigationResponse.isForMainFrame)
    }

    private func hand(_ download: WKDownload, source: URL?, mainFrame: Bool) {
        var closesPopup = false
        if mainFrame {
            if case .downloading(let generation) = initialPopupNavigation {
                closesPopup = mainFrameActionGeneration == generation && tab?.committedURL == nil
            }
            initialPopupNavigation = nil
        }
        tab?.onDownload?(download, source, closesPopup)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        if case .awaitingNavigation = initialPopupNavigation {
            initialPopupNavigation = .navigating
        } else {
            initialPopupNavigation = nil
        }
        guard let page = BrowserPage.from(webView) else { return }
        let nativeNavigation = page.navigation(for: navigation)
        page.certificateStanding.navigationStarted()
        PageFrameRegistry.shared.navigationStarted(navigation, in: page)
        page.onNavigationStarted?(nativeNavigation, webView.url)
    }

    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        pendingMainFrameURL = webView.url
    }

    // MARK: - Authentication

    /// The Swift name of `webView:didReceiveAuthenticationChallenge:completionHandler:`. The SDK renames the async form
    /// (`WK_SWIFT_ASYNC_NAME`), so a `didReceive challenge:` method is no requirement at all: WebKit never calls it and
    /// answers every challenge with "reject". `HTTPAuthenticationTests` pins the selector this method answers to.
    func webView(
        _ webView: WKWebView,
        respondTo challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let space = challenge.protectionSpace
        switch AuthChallenge.decision(
            for: space,
            previousFailureCount: challenge.previousFailureCount
        ) {
        case .evaluateServerTrust:
            switch await CertificateTrust.decide(
                for: challenge,
                allowsExceptions: tab?.context.settings.allowsCertificateExceptions ?? false,
                in: webView.window
            ) {
            case .useDefaultHandling:
                return (.performDefaultHandling, nil)
            case .proceed(let credential):
                // Past a certificate warning: whatever this loads, the page is no longer secure for credentials.
                BrowserPage.from(webView)?.certificateStanding.exceptionAccepted()
                return (.useCredential, credential)
            case .cancel:
                return (.cancelAuthenticationChallenge, nil)
            }
        case .useDefaultHandling:
            return (.performDefaultHandling, nil)
        case .rejectProtectionSpace:
            return (.rejectProtectionSpace, nil)
        case .promptForCredential:
            // WebKit does not say which frame is asking. Only the page's own website or a proxy may raise the sheet; another
            // website's image or frame is turned away, as the other browsers do. `webView.url` is WebKit's own answer: the
            // committed page, or the address of the navigation in flight, and the committed page again once one is cancelled, fails
            // or turns into a download. No state of this delegate stands in for it, because that could outlive the navigation.
            guard AuthChallenge.mayPrompt(for: space, topLevel: [webView.url]) else {
                Pipeline.log.notice("HTTP sign-in cancelled: the request is not for the page's own website")
                return (.cancelAuthenticationChallenge, nil)
            }
            let credential = await AuthChallenge.requestCredential(
                for: space,
                previousFailures: challenge.previousFailureCount,
                in: webView.window
            )
            guard let credential else { return (.cancelAuthenticationChallenge, nil) }
            return (.useCredential, credential)
        }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        initialPopupNavigation = nil
        pendingMainFrameURL = nil
        guard let page = BrowserPage.from(webView) else { return }
        page.certificateStanding.navigationCommitted()
        page.syncWebKitSecurity()
        PageFrameRegistry.shared.navigationCommitted(navigation, in: page)
        // The committed document decides the inspector and the page appearance: leaving a website in Developer mode switches both off.
        tab?.context.settings.applyInspector(to: webView)
        tab?.applyDevModeAppearance()
        page.onNavigationCommitted?(page.navigation(for: navigation))
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        pendingMainFrameURL = nil
        guard let page = BrowserPage.from(webView) else { return }
        page.syncWebKitSecurity()
        tab?.applyDevModeOverlays()
        page.onNavigationFinished?(page.navigation(for: navigation))
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        pendingMainFrameURL = nil
        guard let page = BrowserPage.from(webView) else { return }
        PageFrameRegistry.shared.navigationFailed(navigation, in: page)
        page.syncWebKitSecurity()
        page.onNavigationFailed?(page.navigation(for: navigation), error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard let page = BrowserPage.from(webView) else { return }
        if tab?.provisionalNavigation === page.navigation(for: navigation) {
            pendingMainFrameURL = nil
        }
        PageFrameRegistry.shared.navigationFailed(navigation, in: page)
        page.syncWebKitSecurity()
        page.onNavigationFailed?(page.navigation(for: navigation), error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if let page = BrowserPage.from(webView) {
            page.invalidateCredentialContexts()
            PageFrameRegistry.shared.retire(page)
        }
        tab?.autofillSave.clear()
        tab?.contentProcessDidTerminate()
    }

}

/// A page's request to open an app, as the navigation delegate knew it when WebKit asked.
/// It holds the tab and page weakly: an open prompt must not keep a closed tab alive.
private struct AppLinkRequest {
    weak var tab: BrowserTab?
    weak var webView: WKWebView?
    weak var page: BrowserPage?
    let document: PageNavigation?
    /// Nil when WebKit's source frame could not be matched to exactly one registered document.
    let source: PageFrameRegistry.SourceFrameClaim?
    let origin: String
    let generation: Int
    let currentGeneration: () -> Int?

    private func live() -> (tab: BrowserTab, page: BrowserPage)? {
        guard let tab, let webView, let page, !tab.isClosed,
              tab.liveView?.webKit === webView, tab.liveView === page else { return nil }
        return (tab, page)
    }

    /// Whether the page that asked is still the one on screen. A proven frame must also still be that live document.
    /// Without a proven frame, any later main-frame navigation ends the request.
    func staleness() async -> ExternalApp.Drop? {
        guard let live = live() else { return .tabClosed }
        guard live.tab.committedNavigation === document else { return .documentChanged }
        guard let source else { return currentGeneration() == generation ? nil : .navigated }
        guard await PageFrameRegistry.shared.isLiveAfterReady(source, in: live.page) else { return .frameChanged }
        // The proof suspended; the tab may have moved on while it ran.
        guard let again = self.live() else { return .tabClosed }
        return again.tab.committedNavigation === document ? nil : .documentChanged
    }

    /// What the person approved was this link from this site. A page of that site that moved on, such as
    /// a sign-in page showing "return to the app", does not withdraw it. Another site, a replaced frame
    /// or a request that never named a site does.
    func approvalStaleness() async -> ExternalApp.Drop? {
        guard let reason = await staleness() else { return nil }
        guard reason == .documentChanged, let source, source.frame.isMainFrame, !origin.isEmpty,
              let live = live() else { return reason }
        return SitePermissions.webOrigin(for: live.tab.committedURL) == origin ? nil : .siteChanged
    }
}
