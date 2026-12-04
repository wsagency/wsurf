// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import AppKit
import CefKit
import Foundation
import os
import WebKit

extension BrowserTab {
    func revokeChromiumCapture(in view: BrowserPage, permission: WebPermission) {
        guard let chromium = view.chromium else { return }
        Task { [weak self, weak view] in
            do {
                try await chromium.revokeCapture(permission)
            } catch {
                guard let self, let view, self.liveView === view else { return }
                // A failed revocation must not leave untracked live device access.
                await view.close()
                restartPage()
                let alert = NSAlert()
                alert.messageText = String(localized: "Could not change website device access")
                alert.informativeText = error.localizedDescription
                alert.alertStyle = .warning
                if let window = view.window {
                    await alert.beginSheetModal(for: window)
                } else {
                    alert.runModal()
                }
            }
        }
    }

    func navigationStarted(_ navigation: PageNavigation?, url: URL?) {
        if var departure = leavingSignIn {
            if let navigation, departure.navigation == nil, departure.source === committedNavigation, departure.address == url {
                departure.navigation = navigation
                leavingSignIn = departure
            } else if departure.navigation !== navigation {
                leavingSignIn = nil
            }
        }
        pendingPDFOpening = nil
        // A Back, Reload or typed address that stops the error document while it loads reports nothing for it, so the flag would
        // outlive it: only the error document's own start (the one `navigationFailed` made) keeps it.
        if isLoadingErrorPage, navigation !== errorDocumentNavigation {
            isLoadingErrorPage = false
        }
        if !isLoadingErrorPage {
            isShowingError = false
        }
        noteNavigationStarted()
        provisionalNavigation = navigation
        refreshChrome()
        if let url {
            if !SystemPages.isStart(url), !isLoadingErrorPage {
                urlString = url.absoluteString
            }
            onNavigationStarted?(url)
        }
    }

    func navigationCommitted(_ navigation: PageNavigation?) {
        if let navigation, let departure = leavingSignIn, departure.navigation === navigation,
           provisionalNavigation === navigation, departure.source === committedNavigation {
            signInEngine = nil
            inheritedSignInOrigin = nil
            leavingSignIn = nil
        }
        pendingPDFOpening = nil
        committedNavigation = navigation
        navigation?.authorization = nil
        autofillSave.resetDismissalsForNavigation()
        if provisionalNavigation === navigation {
            provisionalNavigation = nil
        }
        noteDocumentChanged()
        notifyDocumentCommitted()
        // WebKit applies Developer mode's page appearance in its own didCommit; the committed document decides it here too, so
        // leaving a website in Developer mode puts the page's own color scheme back.
        if page.chromium != nil {
            applyDevModeAppearance()
        }
        translation.documentChanged()
        reader.pageChanged()
        probeReader()
        noteHoveredLink(nil)
        clearPageActivity()
        if isShowingRealPage, !hasPresentedContent {
            coverUntilPresented()
        }
        holdPageColorUntilLoaded()
        refreshChrome()
        invalidateSessionState()
        developmentDocumentChanged()
        dialogs.documentCommitted()
        let committedErrorPage = isLoadingErrorPage && navigation != nil && navigation === errorDocumentNavigation
        if isProvisionalDownloadPopup, (isShowingRealPage && !isShowingError) || committedErrorPage {
            isProvisionalDownloadPopup = false
            onProvisionalPopupCommitted?()
        }
    }

    func navigationFinished(_ navigation: PageNavigation?) {
        guard !isClosed else { return }
        let wasRestore = isRestoring
        isRestoring = false
        finishReclaim()
        isLoadingErrorPage = false
        refreshChrome()
        invalidateSessionState()
        guard isShowingRealPage else {
            onNavigationFinished?(true)
            return
        }
        didPresentContent()
        // WebKit re-applies Developer mode's overlays in its own didFinish; Chromium's new document gets them here.
        if page.chromium != nil {
            applyDevModeOverlays()
        }
        refreshFavicon()
        releasePageColorHold()
        // A woken Chromium tab looks at its band once the page has settled, after the scroll below has been put back: the band
        // of a page scrolled past its header is not the band of its top.
        refreshPageColor(from: page, onShow: wasRestore && page.chromium != nil)
        restoreScrollOffsetIfNeeded()
        if wasRestore {
            // A woken tab that was left before its load finished does not look in the background; its next show decides.
            if page.chromium != nil, isInFront {
                scheduleBandRecheck(restart: true, after: Self.bandWakeDelay)
            } else {
                bandWakePending = false
            }
        }
        probeReader()
        offerTranslation()
        onNavigationFinished?(wasRestore || isShowingError)
    }

    func navigationFailed(_ navigation: PageNavigation?, error: Error) {
        guard !isClosed else { return }
        if let navigation, leavingSignIn?.navigation === navigation {
            leavingSignIn = nil
        }
        if (error as? URLError)?.code != .cancelled {
            autofillSave.submissions.clear()
        }
        // A navigation another one replaced fails after the new one started and must not end the new one's wait.
        if let navigation, provisionalNavigation === navigation || committedNavigation === navigation {
            noteNavigationEnded()
        }
        if provisionalNavigation === navigation {
            provisionalNavigation = nil
        }
        isRestoring = false
        bandWakePending = false
        finishReclaim()
        releasePageColorHold()
        refreshPageColor(from: page)
        if !ErrorPage.isSilent(error) {
            // A Chromium service that is given up cannot make the error document, and making it must not ask for the service (an
            // automatic load never ends a crash loop): the tab stays blank and not loading until a person reloads. No alert either:
            // a background tab has no window to hang it on. An error document that was loading is gone with the service: the flag
            // would otherwise turn the person's next failed load into an alert instead of the error page.
            if page.chromium?.remoteConnection.isGivenUp == true {
                isLoadingErrorPage = false
                refreshChrome()
                return
            }
            if isLoadingErrorPage {
                isLoadingErrorPage = false
                let failedPage = page
                Task { [weak self, weak failedPage] in
                    guard let self, !isClosed, let failedPage, page === failedPage else { return }
                    let alert = NSAlert()
                    alert.messageText = String(localized: "This page didn’t load")
                    alert.informativeText = error.localizedDescription
                    alert.alertStyle = .warning
                    if let window = failedPage.window {
                        await alert.beginSheetModal(for: window)
                    } else {
                        alert.runModal()
                    }
                }
                refreshChrome()
                return
            }
            let fallback = URL(string: urlString)
            if ErrorPage.failedURL(from: error, fallback: fallback) != nil {
                isShowingError = true
                isLoadingErrorPage = true
                errorDocumentNavigation = ErrorPage.show(error, in: page, fallbackURL: fallback)
                // A Back or Forward to a restored Chromium entry that failed keeps its place in the list (D3b).
                page.chromium?.keepHopThroughErrorDocument(failed: navigation)
            }
        }
        refreshChrome()
    }

    /// Keep sign-in in one engine from the first request to the return redirect so every hop uses the same session.
    /// A new visit the user starts ends the hold. Links within the same website and sign-in redirects keep it.
    /// The provider hop also records the sites the flow came from (`signInChainOrigins`), so its callbacks may return to them.
    func noteNavigation(
        to url: URL,
        startedByUser: Bool,
        submittingWith engine: BrowserEngine? = nil,
        preservesInheritedEngine: Bool = false
    ) {
        if SitePermissions.webKitOnlyOrigins.contains(SitePermissions.origin(for: url)) {
            leavingSignIn = nil
            pendingOpenerSignIn = nil
            inheritedSignInOrigin = nil
            if startedByUser && !preservesInheritedEngine {
                inheritedEngine = nil
            }
            let ongoing = startedByUser ? nil : signInEngine
            // An address the person opened starts no flow from the sites before it.
            if startedByUser {
                signInChain = SignInChain()
            }
            let now = signInClock()
            let flow = startedByUser ? [] : heldSignInChainOrigins.union(signInChain.origins(leadingTo: url, now: now))
            signInEngine = engine ?? ongoing ?? .webKit
            signInChainOrigins = flow
            // Each provider page (a second factor, a consent screen) extends the hold, so a slow sign-in keeps its return.
            signInChainDeadline = flow.isEmpty ? nil : now.addingTimeInterval(SignInChain.lifetime)
        } else if startedByUser {
            leavingSignIn = nil
            pendingOpenerSignIn = nil
            inheritedSignInOrigin = nil
            if !preservesInheritedEngine {
                inheritedEngine = nil
            }
            signInEngine = nil
            signInChain = SignInChain()
        } else if signInChainDeadline != nil, SitePermissions.webKitOnlyOrigins.contains(signInOrigin) {
            // The provider's callback starts a fresh window, however long the person spent on its pages.
            signInChainDeadline = signInClock().addingTimeInterval(SignInChain.lifetime)
        }
    }

    private func canInheritLinkEngine(to destination: String) -> Bool {
        guard extensionBaseURL == nil,
              engineOverride == nil,
              defaultEngineOverride == nil,
              !destination.isEmpty,
              !signInOrigin.isEmpty,
              destination != signInOrigin,
              !SitePermissions.webKitOnlyOrigins.contains(destination),
              sitePermissions.storedEngine(for: destination) == nil,
              pinnedEngine?.origin != destination else {
            return false
        }
        return true
    }

    /// Only safe GET navigation is reissued in another engine; submitted requests stay in their original engine.
    func permitsEngineNavigation(
        _ request: URLRequest, isMainFrame: Bool, userLinkFrom sourceOrigin: String? = nil,
        navigation: PageNavigation? = nil, isRedirect: Bool = false
    ) -> Bool {
        guard isMainFrame, let url = request.url,
              SitePermissions.origin(for: url).isEmpty == false else { return true }
        // A late redirect cannot change the session of the navigation which superseded it.
        if isRedirect, let navigation, let provisionalNavigation, provisionalNavigation !== navigation {
            return navigation.authorization == nil
        }
        let authorization = navigation?.authorization
        guard authorization?() ?? true else { return false }
        resolveOpenerSignIn(for: url)
        let canReissue = (request.httpMethod ?? "GET").uppercased() == "GET"
            && request.httpBody == nil && request.httpBodyStream == nil
        let destination = SitePermissions.webOrigin(for: url)
        if !canReissue, engine == .chromium, enforcesWebKitOnlySignIn, SitePermissions.webKitOnlyOrigins.contains(destination) {
            // Reissuing would discard the form body.
            return false
        }
        if canReissue {
            promoteSameSiteWebKitSignInIfNeeded(for: url, destination: destination)
        }
        let userLeavesSignIn = canReissue && leavesSignIn(from: sourceOrigin, to: destination)
        let inheritedLeavesSignIn = canReissue && leavesSignIn(from: inheritedSignInOrigin, to: destination)
        let leavesSignIn = userLeavesSignIn || inheritedLeavesSignIn
        if !isRedirect {
            leavingSignIn = nil
        }
        noteNavigation(to: url, startedByUser: false, submittingWith: canReissue ? nil : engine)
        let followsDeparture = isRedirect && navigation != nil && leavingSignIn?.navigation === navigation
        let outside = leavesSignIn || followsDeparture
        // A reissue below records the other engine instead (`load`).
        signInChain.note(destination, engine: engine, now: signInClock())
        guard canReissue else { return true }
        if canInheritLinkEngine(to: destination) {
            inheritedEngine = engine
        }
        if preferredEngine(for: url, keepingSignIn: !outside) == engine {
            if leavesSignIn {
                leavingSignIn = SignInDeparture(
                    source: committedNavigation,
                    address: url,
                    navigation: isRedirect ? (navigation ?? provisionalNavigation) : nil
                )
            }
            return true
        }
        load(url, transition: pendingTransition, startedByUser: outside, byPerson: userLeavesSignIn, authorized: authorization)
        return false
    }

    /// A return to a site the held provider flow came from (an SSO service back to its app) stays in the sign-in.
    private func leavesSignIn(from origin: String?, to destination: String) -> Bool {
        guard let origin, !origin.isEmpty, !destination.isEmpty, !heldSignInChainOrigins.contains(destination) else { return false }
        return !Self.continuesSignIn(from: origin, to: destination)
    }

    func permitsChromiumNavigation(
        _ request: URLRequest,
        isMainFrame: Bool,
        isRedirect: Bool,
        sourceURL: URL?,
        sourceFrame: BrowserFrame?,
        navigation: PageNavigation? = nil
    ) -> Bool {
        guard let url = request.url else { return false }
        if SystemPages.isSystem(url) {
            return false
        }
        // Chromium's built-in PDF viewer is an engine extension, not an external app.
        if url.scheme?.lowercased() == "chrome-extension" { return true }
        if page.chromium?.htmlDocumentURL == url {
            return true
        }
        if !ExternalApp.staysInWebView(url) {
            offerChromiumExternalApp(
                url,
                sourceURL: isRedirect ? nil : sourceURL,
                sourceFrame: sourceFrame
            )
            return false
        }
        guard permitsEngineNavigation(request, isMainFrame: isMainFrame, navigation: navigation, isRedirect: isRedirect) else { return false }
        if isMainFrame {
            rememberScrollOffset()
        }
        return true
    }

    private func offerChromiumExternalApp(_ url: URL, sourceURL: URL?, sourceFrame: BrowserFrame?) {
        let view = page
        if let chromium = view.chromium, chromium.remote != nil {
            offerExternalApp(url, fromServicePage: chromium, in: view)
            return
        }
        guard let chromium = view.chromium, let client = chromium.client else {
            ExternalApp.noteDropped(url, .stale)
            return
        }
        let document = committedNavigation
        let source: BrowserFrame?
        let requestIsCurrent: () -> Bool
        if document == nil, sourceFrame == nil {
            // Nothing committed yet (a fresh tab's first redirect): no document can prove it, and the DevTools frame map
            // can still be empty (the startup page may commit before Page.enable). No newer main-frame navigation is the
            // proof, as WebKit's first redirect; the request names no site, so nothing can be remembered.
            let generation = chromium.mainFrameGeneration
            source = nil
            requestIsCurrent = { chromium.mainFrameGeneration == generation }
        } else {
            guard let native = client.externalAppSnapshot(for: sourceFrame) else {
                ExternalApp.noteDropped(url, .stale)
                return
            }
            source = native.sourceIsUnique ? sourceFrame : nil
            // ponytail: ambiguous initiators bind every live native document until CEF can prove the source.
            let snapshot = source.map { [$0] } ?? chromium.devTools.frameSnapshot()
            // DevTools renderer RPCs are suspended by an unrelated pending top-level navigation.
            requestIsCurrent = {
                client.isCurrentExternalAppSnapshot(native.documents) && chromium.devTools.isCurrent(snapshot: snapshot)
            }
        }
        let candidate = SitePermissions.webOrigin(for: sourceURL)
        let origin = source.map { ChromiumClient.sameOrigin(candidate, $0.securityOrigin) } == true ? candidate : ""
        Task { [weak self, weak view] in
            guard let self, !isClosed, let view, liveView === view else {
                ExternalApp.noteDropped(url, .tabClosed)
                return
            }
            await ExternalApp.offerToOpen(url, from: origin, policy: externalApps, in: view.window, isCurrent: {
                requestIsCurrent() && !self.isClosed && self.liveView === view && self.committedNavigation === document
            })
        }
    }

    /// The same offer for a page in the Chromium service, which has no `ChromiumClient` and so no native documents to prove a source
    /// frame against: the request names no site (nothing is remembered, the person is asked each time), and it is current while no
    /// newer main-frame navigation has started and the DevTools frames are the ones it was made against.
    private func offerExternalApp(_ url: URL, fromServicePage chromium: ChromiumPage, in view: BrowserPage) {
        let document = committedNavigation
        let generation = chromium.mainFrameGeneration
        let snapshot = chromium.devTools.frameSnapshot()
        Task { [weak self, weak view, weak chromium] in
            guard let self, !isClosed, let view, liveView === view else {
                ExternalApp.noteDropped(url, .tabClosed)
                return
            }
            await ExternalApp.offerToOpen(url, from: "", policy: externalApps, in: view.window, isCurrent: {
                guard let chromium else { return false }
                return chromium.mainFrameGeneration == generation && chromium.devTools.isCurrent(snapshot: snapshot)
                    && !self.isClosed && self.liveView === view && self.committedNavigation === document
            })
        }
    }

    func adopt(_ view: BrowserPage) {
        precondition(view.context === context)
        translation.documentChanged()
        view.vaultScopeProvider = { [weak self, weak view] in
            guard let self, let view, liveView === view, !isClosed, !isVaultAccessRevoked else { return .unavailable }
            return vaultBrowser?.vaultScope(for: self) ?? .profile(context.profile)
        }
        liveView = view
        followBackgroundHiding(of: view)
        lastVaultScope = view.vaultScope
        view.dialogs = dialogs
        dialogs.leaseHolder = { [weak self] in self?.dialogLeaseHolder }
        engine = view.engine
        Self.applyObscuredInsets(to: view)
        fullscreenObservation = view.observe(\.isFullscreen, options: [.new]) { view, _ in
            MainActor.assumeIsolated {
                Self.applyObscuredInsets(to: view)
            }
        }
        view.onNavigationStarted = { [weak self] navigation, url in self?.navigationStarted(navigation, url: url) }
        view.onNavigationCommitted = { [weak self] navigation in self?.navigationCommitted(navigation) }
        view.onNavigationFinished = { [weak self] navigation in self?.navigationFinished(navigation) }
        view.onNavigationFailed = { [weak self] navigation, error in self?.navigationFailed(navigation, error: error) }
        view.onMainFrameResponse = { [weak self, weak view] response in
            guard let self, let view, !isClosed, liveView === view else { return }
            noteMainFrameResponse(response)
            refreshChrome()
        }
        view.onContentProcessTerminated = { [weak self] in self?.contentProcessDidTerminate() }
        // Chromium's list can change with no commit (`pushState`): the saved state follows it.
        view.onHistoryChanged = { [weak self] in
            self?.refreshChrome()
            self?.invalidateSessionState()
        }
        view.onNavigatedWithinDocument = { [weak self, weak view] in
            guard let self, let view, !isClosed, liveView === view, isShowingRealPage, !isRestoring else { return }
            onInPageMove?()
        }
        view.onLinkHovered = { [weak self, weak view] url in
            guard let view else { return }
            self?.noteHoveredLink(url, modifiers: NSEvent.modifierFlags, at: TabNavigationDelegate.pointer(in: view))
        }
        if let native = view.webKit {
            let delegate = TabNavigationDelegate(tab: self)
            navigationDelegate = delegate
            native.navigationDelegate = delegate
            native.uiDelegate = delegate
            if let tabView = native as? TabWebView {
                tabView.profileContext = context
                tabView.onOpenLinkInNewWindow = { [weak self, weak view] url, isPrivate in
                    guard let self, let view, !isClosed, liveView === view else { return }
                    onOpenInNewWindow?(url, isPrivate || self.isPrivate)
                }
                tabView.onContextDownload = { [weak self] download, source in self?.onDownload?(download, source, false) }
                tabView.onPeekLink = { [weak self, weak view] url in
                    guard let view else { return }
                    self?.onOpenInPeek?(url, TabNavigationDelegate.pointer(in: view))
                }
                tabView.onSummarizeLink = { [weak self, weak view] url, anchor in
                    guard let view else { return }
                    self?.onSummarizeLink?(url, anchor ?? TabNavigationDelegate.pointer(in: view))
                }
                tabView.onZoomChanged = { [weak self] in self?.zoomDidChange() }
                installCredentialPicker(on: tabView, in: view)
                tabView.showsPDF = { [weak self, weak view] in
                    guard let self, let view else { return false }
                    return liveView === view && shownPDF != nil
                }
                tabView.onSavePDF = { [weak self, weak view] in
                    guard let self, let view, liveView === view else { return }
                    savePDF()
                }
            }
        } else if let chromium = view.chromium {
            installChromiumCallbacks(on: chromium, in: view)
            installCredentialPicker(on: chromium, in: view)
            chromium.canInspect = { [weak self, weak view] in
                guard let self, let view else { return false }
                return liveView === view && canShowWebInspector
            }
            chromium.showsPDF = { [weak self, weak view] in
                guard let self, let view else { return false }
                return liveView === view && shownPDF != nil
            }
            chromium.onSavePDF = { [weak self, weak view] opening in
                guard let self, let view, liveView === view else { return }
                savePDF(opening: opening)
            }
        }

        context.webViewPool.configurePage?(view)
        PageActivityMonitor.shared.install(in: view) { [weak self] signal in self?.notePageActivity(signal) }
        view.onEffectiveAppearanceChange = { [weak self, weak view] in
            guard let self, let view, liveView === view else { return }
            appearanceDidChange()
        }
        ScrollPositionMonitor.shared.install(in: view) { [weak self] y, url in
            self?.lastReportedScrollY = y
            self?.lastReportedScrollURL = url
        }
        FaviconWatcher.shared.install(in: view) { [weak self] in self?.declaredFaviconChanged() }
        PageClickWatcher.shared.install(in: view) { [weak view] point in
            guard let view else { return }
            PageClickWatcher.shared.onClick?(view, point)
        }
        PullToRefreshMonitor.install(in: view)
        SiteContentGuard.shared.install(in: view, permissions: sitePermissions, settings: context.settings)
        PaymentCardAutofill.shared.install(in: view)
        ContactAutofill.shared.install(in: view)
        PasswordAutofill.shared.install(in: view)
        WebAuthnAdapter.install(in: view)
        AutofillSaveCoordinator.shared.install(in: view, session: autofillSave)
        if isVaultAccessRevoked {
            invalidateSpaceVault()
        }
        InputHistoryCapture.shared.install(in: view) { [weak self] in self?.isUnderAssistantControl ?? false }
        installPageObservations(for: view)
        installPermissionCallbacks(for: view)
        permissions.pageChanged(url: view.url ?? (urlString.isEmpty ? nil : URL(string: urlString)))
        assistantAccess.pageChanged(url: view.url ?? (urlString.isEmpty ? nil : URL(string: urlString)))
        applySiteZoom()
        applySitePopups()
    }
    private func installPageObservations(for view: BrowserPage) {
        progressObservation = page.observe(\.estimatedProgress, options: [.new]) { [weak self] _, change in
            let value = change.newValue ?? 1
            MainActor.assumeIsolated {
                self?.progress = value
            }
        }
        loadingObservation = page.observe(\.isLoading, options: [.new, .initial]) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.refreshChrome() }
        }
        addressObservation = page.observe(\.url, options: [.new]) { [weak self] view, _ in
            MainActor.assumeIsolated { self?.pageDidChangeInPlace(view) }
        }
        titleObservation = page.observe(\.title, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.refreshChrome() }
        }
        backObservation = page.observe(\.canGoBack, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.refreshChrome() }
        }
        forwardObservation = page.observe(\.canGoForward, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.refreshChrome() }
        }
        secureContentObservation = page.observe(\.hasOnlySecureContent, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.refreshSecurity() }
        }
        pageBackgroundObservation = view.observe(\.underPageBackgroundColor, options: [.new, .initial]) { [weak self] view, _ in
            MainActor.assumeIsolated {
                self?.refreshCanvas(from: view)
                self?.measureBandUnderBar()
            }
        }
        guard let native = view.webKit else { return }
        cameraObservation = native.observe(\.cameraCaptureState, options: [.new, .initial]) { [weak self] view, _ in
            MainActor.assumeIsolated { self?.permissions.setLive(.camera, view.cameraCaptureState != .none) }
        }
        microphoneObservation = native.observe(\.microphoneCaptureState, options: [.new, .initial]) { [weak self] view, _ in
            MainActor.assumeIsolated { self?.permissions.setLive(.microphone, view.microphoneCaptureState != .none) }
        }
        displayCaptureObservation = DisplayCaptureObservation(native) { [weak self] isSharing in
            self?.notePageActivity(PageActivitySignal(
                kind: .screenShare, token: DisplayCaptureObservation.token, isActive: isSharing
            ))
        }
    }

    /// Chromium never reports a screen share ending, so one protects the tab for the rest of the document.
    func noteChromiumDisplayCapture(in view: BrowserPage?) {
        guard let view, liveView === view else { return }
        notePageActivity(PageActivitySignal(kind: .screenShare, token: "chromium-display-capture", isActive: true))
    }

    private func installPermissionCallbacks(for view: BrowserPage) {
        permissions.onRevoke = { [weak self, weak view] permission in
            guard let self, let view else { return }
            switch permission {
            case .camera:
                if let native = view.webKit {
                    native.setCameraCaptureState(.none)
                } else {
                    revokeChromiumCapture(in: view, permission: permission)
                }
            case .microphone:
                if let native = view.webKit {
                    native.setMicrophoneCaptureState(.none)
                } else {
                    revokeChromiumCapture(in: view, permission: permission)
                }
            case .location:
                onLocationRevoked?()
            case .notifications:
                break
            }
        }
    }

    /// Pick Credential… from the page's context menu. The tab's policy is asked again before every step of the picker.
    private func pickCredential(in view: BrowserPage?, menu: CredentialPicker.Menu) {
        guard let view, liveView === view else { return }
        CredentialPicker.shared.pick(in: view, menu: menu, allowed: credentialPickerPolicy(for: view))
    }

    private func generatePassword(in view: BrowserPage?, menu: CredentialPicker.Menu) {
        guard let view, liveView === view else { return }
        PasswordGeneratorFlow.shared.generate(in: view, menu: menu, allowed: credentialPickerPolicy(for: view))
    }

    /// What the engine's context menu asks and calls for Pick Credential…: whether the tab offers it, why not (for a disabled item),
    /// and what choosing it does.
    private func installCredentialPicker(on tabView: TabWebView, in view: BrowserPage) {
        tabView.canPickCredential = { [weak self, weak view] in
            guard let self, let view, liveView === view else { return false }
            return CredentialPicker.isOffered(in: view, allowedByTab: allowsCredentialPicker)
        }
        tabView.credentialRefusal = { [weak self, weak view] in
            guard let self, let view, liveView === view else { return nil }
            return credentialPickerRefusal(in: view)
        }
        tabView.onPickCredential = { [weak self, weak view] menu in self?.pickCredential(in: view, menu: menu) }
        tabView.onGeneratePassword = { [weak self, weak view] menu in self?.generatePassword(in: view, menu: menu) }
    }

    private func installCredentialPicker(on chromium: ChromiumPage, in view: BrowserPage) {
        chromium.canPickCredential = { [weak self, weak view] in
            guard let self, let view, liveView === view else { return false }
            return CredentialPicker.isOffered(in: view, allowedByTab: allowsCredentialPicker)
        }
        chromium.credentialRefusal = { [weak self, weak view] in
            guard let self, let view, liveView === view else { return nil }
            return credentialPickerRefusal(in: view)
        }
        chromium.onPickCredential = { [weak self, weak view] menu in self?.pickCredential(in: view, menu: menu) }
        chromium.onGeneratePassword = { [weak self, weak view] menu in self?.generatePassword(in: view, menu: menu) }
    }

    /// The tab's policy for `view`, asked again before every step of the picker.
    private func credentialPickerPolicy(for view: BrowserPage) -> @MainActor @Sendable () -> Bool {
        { [weak self, weak view] in
            guard let self, let view else { return false }
            return liveView === view && allowsCredentialPicker
        }
    }

    /// Whether Edit ▸ Pick Credential… may run: exactly when the context-menu item would be offered, as the tab offers it.
    var canPickFocusedCredential: Bool {
        guard let liveView else { return false }
        return CredentialPicker.isOffered(in: liveView, allowedByTab: allowsCredentialPicker)
    }

    /// Edit ▸ Pick Credential…: the picker for the field in focus, through the same gates and flow as the context-menu item.
    func pickFocusedCredential() {
        guard let view = liveView else { return }
        CredentialPicker.shared.pickFocused(in: view, allowed: credentialPickerPolicy(for: view))
    }

    /// A page's pop-up opens in a tab of its own, unless an app takes it or the pop-up blocker refuses it. The tab's page hosts the
    /// browser CEF makes for it, so the pop-up keeps `window.opener` and can close itself; nil cancels it.
    func openChromiumPopup(
        _ url: URL, userGesture: Bool, sourceURL: URL?, sourceFrame: BrowserFrame?, click: ChromiumPage.ClickDisposition
    ) -> ChromiumPage? {
        if !ExternalApp.staysInWebView(url) {
            offerChromiumExternalApp(url, sourceURL: sourceURL, sourceFrame: sourceFrame)
            return nil
        }
        if peekAtChromiumClick(url, userGesture: userGesture, click: click) {
            return nil
        }
        if popups.effective.blocks && !userGesture {
            noteBlockedPopup(url)
            return nil
        }
        // Chromium pop-ups stay in Chromium (preserving `window.opener`) unless the destination
        // is a WebKit-only sign-in origin or explicitly configured to use WebKit.
        // One with no site of its own (about:blank) also stays with its opener.
        let origin = SitePermissions.origin(for: url)
        let staysInChromium = origin.isEmpty
            || newTabDefaultEngine(for: origin) == .chromium
            || inheritedSignInEngine(for: url) == .chromium
            || (linkInheritedEngine == .chromium && sitePermissions.storedEngine(for: origin) == nil)
        guard let onNewChromiumPopup, staysInChromium else {
            openTabForChromiumWindow(url, userGesture: userGesture, click: click)
            return nil
        }
        // Reserved for CEF's browser before its tab can show it: a page shown first would make a browser of its own.
        let popup = ChromiumPage(context: context, popup: url)
        onNewChromiumPopup(BrowserPage(chromium: popup), click != .backgroundTab && !agentInputIsRecent)
        return popup
    }

    /// A page, or the person, asked for another window: it opens as a tab of its own, unless the pop-up blocker refuses a page's.
    /// A click the person made opens as it does in a WebKit tab: Command or the middle button in the background (Shift too, in
    /// front), Shift alone in a Peek.
    func openChromiumWindow(
        _ url: URL, userGesture: Bool, sourceURL: URL?, sourceFrame: BrowserFrame?, click: ChromiumPage.ClickDisposition = .other
    ) {
        if !ExternalApp.staysInWebView(url) {
            offerChromiumExternalApp(url, sourceURL: sourceURL, sourceFrame: sourceFrame)
            return
        }
        if peekAtChromiumClick(url, userGesture: userGesture, click: click) {
            return
        }
        if popups.effective.blocks && !userGesture {
            noteBlockedPopup(url)
            return
        }
        openTabForChromiumWindow(url, userGesture: userGesture, click: click)
    }

    /// A tab for a Chromium window request. A click or menu item is a person's (`onOpenInNewTab`); a script's own `window.open` the
    /// blocker lets through is not, so it never ends a Chromium crash loop (`onOpenScriptTab`).
    private func openTabForChromiumWindow(_ url: URL, userGesture: Bool, click: ChromiumPage.ClickDisposition) {
        if userGesture, !agentInputIsRecent {
            onOpenInNewTab?(url, click != .backgroundTab)
        } else {
            onOpenScriptTab?(url)
        }
    }

    /// Shift-click on a link, which the engine reports as a window: a Peek, as in WebKit (`TabNavigationDelegate`). Only the person's
    /// own click counts, and only where the tab can peek.
    private func peekAtChromiumClick(_ url: URL, userGesture: Bool, click: ChromiumPage.ClickDisposition) -> Bool {
        guard click == .window, userGesture, !agentInputIsRecent, let onOpenInPeek, let view = liveView else { return false }
        onOpenInPeek(url, TabNavigationDelegate.pointer(in: view))
        return true
    }

    /// Input WSurf sent for an agent is recent on this tab's page (`BrowserPage.markAutomatedInput`): a click or key behind a new
    /// window is the agent's, so it opens no Peek and no tab in front of the person, and does not count as theirs.
    /// ponytail: a person's own modifier click within those 6 s is treated as the agent's (a background tab); fails safe.
    private var agentInputIsRecent: Bool {
        liveView?.isAutomatedInputRecent == true
    }

    /// The pop-up notice, for a window the blocker refused. A pop-up with no address of its own is refused without one.
    private func noteBlockedPopup(_ url: URL) {
        if url.scheme != "about" {
            popups.note(url)
        }
    }

    /// A page called `window.open`: when no click was behind it and the site's answer blocks pop-ups, the notice is shown here, as
    /// Chromium's own blocker may refuse the window before `openChromiumPopup` is asked.
    func noteChromiumWindowOpen(_ url: URL, userGesture: Bool) {
        if popups.effective.blocks && !userGesture {
            noteBlockedPopup(url)
        }
    }

    /// A WSurf item of a Chromium page's context menu that is not an Open item: what its WebKit twin does (`TabWebView`).
    func runChromiumContextAction(_ action: ChromiumClient.ContextAction, in view: BrowserPage) {
        switch action {
        case .peek(let url):
            onOpenInPeek?(url, TabNavigationDelegate.pointer(in: view))
        case .summarize(let url):
            onSummarizeLink?(url, TabNavigationDelegate.pointer(in: view))
        case .download(let url):
            view.chromium?.startDownload(of: url)
        case .savePage:
            PageSaving.begin(for: view)
        case .printPage:
            PagePrinting.begin(for: view)
        }
    }

    /// An Open Link item of a Chromium page's context menu. A tab is the person's own choice, as a click is.
    private func openChromiumLink(_ url: URL, from sourceURL: URL?, opening: ChromiumPage.LinkOpening, sourceFrame: BrowserFrame?) {
        switch opening {
        case .tab:
            openChromiumWindow(url, userGesture: true, sourceURL: sourceURL, sourceFrame: sourceFrame)
        case .window:
            onOpenInNewWindow?(url, isPrivate)
        case .privateWindow:
            onOpenInNewWindow?(url, true)
        }
    }

    /// What a Chromium page's windows, clicks and context-menu items ask of the tab.
    private func installChromiumWindowCallbacks(on chromium: ChromiumPage, in view: BrowserPage) {
        chromium.openWindow = { [weak self, weak view] url, userGesture, sourceURL, sourceFrame, click in
            guard let self, let view, self.liveView === view else { return }
            openChromiumWindow(url, userGesture: userGesture, sourceURL: sourceURL, sourceFrame: sourceFrame, click: click)
        }
        chromium.openPopup = { [weak self, weak view] url, userGesture, sourceURL, sourceFrame, click in
            guard let self, let view, self.liveView === view else { return nil }
            return openChromiumPopup(url, userGesture: userGesture, sourceURL: sourceURL, sourceFrame: sourceFrame, click: click)
        }
        chromium.windowOpenAttempt = { [weak self, weak view] url, userGesture in
            guard let self, let view, self.liveView === view else { return }
            noteChromiumWindowOpen(url, userGesture: userGesture)
        }
        chromium.onContextAction = { [weak self, weak view] action in
            guard let self, let view, self.liveView === view else { return }
            runChromiumContextAction(action, in: view)
        }
        chromium.openLinkFromMenu = { [weak self, weak view, weak chromium] url, sourceURL, opening in
            guard let self, let view, self.liveView === view else { return }
            openChromiumLink(url, from: sourceURL, opening: opening, sourceFrame: chromium?.sourceFrame(for: sourceURL))
        }
    }

    private func installChromiumCallbacks(on chromium: ChromiumPage, in view: BrowserPage) {
        chromium.navigationDecision = { [weak self, weak view, weak chromium] request, main, gesture, redirect, type, sourceURL, sourceFrame in
            guard let self, let view, let chromium, self.liveView === view else { return false }
            let matchesLoad = !gesture && chromium.awaitingNativeNavigation && chromium.requestedURL == request.url
            let navigation = main && (redirect || matchesLoad) ? chromium.navigation : nil
            guard permitsChromiumNavigation(
                request,
                isMainFrame: main,
                isRedirect: redirect,
                sourceURL: sourceURL,
                sourceFrame: sourceFrame,
                navigation: navigation
            ) else { return false }
            let kind: AutofillSubmissionTracker.NavigationKind
            switch type {
            case .linkActivated:
                kind = .linkActivated
            case .backForward:
                kind = .backForward
            case .reload:
                kind = .reload
            case .formSubmitted:
                kind = .formSubmitted
            case .formResubmitted:
                kind = .formResubmitted
            case .other:
                kind = .other
            @unknown default:
                kind = .other
            }
            autofillSave.submissions.navigationRequested(isMainFrame: main, kind: kind, sourceURL: sourceURL)
            return true
        }
        installChromiumWindowCallbacks(on: chromium, in: view)
        chromium.onCloseRequested = { [weak self, weak view] in
            guard let self, let view, self.liveView === view else { return }
            onCloseRequested?()
        }
        chromium.permissionDecision = { [weak self, weak view, weak chromium] frame, wanted in
            guard let self, let view, let chromium, self.liveView === view,
                  SitePermissions.origin(for: frame.request.url) == permissions.origin,
                  (try? await chromium.isLive(frame: frame)) == true else { return false }
            for permission in wanted {
                guard await permissions.decide(permission) else { return false }
            }
            guard self.liveView === view, (try? await chromium.isLive(frame: frame)) == true else { return false }
            return true
        }
        chromium.captureChanged = { [weak self, weak view] camera, microphone in
            guard let self, let view, self.liveView === view else { return }
            permissions.setLive(.camera, camera)
            permissions.setLive(.microphone, microphone)
        }
        chromium.displayCaptureStarted = { [weak self, weak view] in self?.noteChromiumDisplayCapture(in: view) }
        chromium.downloadDecision = { [weak self, weak view] download, name, completion in
            guard let self, let view, self.liveView === view, let handler = onChromiumDownload else {
                completion(.deny)
                return
            }
            handler(view, download, name, completion)
        }
        chromium.downloadProgress = { [weak self, weak view] download in
            guard let self, let view, self.liveView === view else { return }
            onChromiumDownloadProgress?(view, download)
        }
    }
    private func pageDidChangeInPlace(_ page: BrowserPage) {
        let previous = urlString
        // The start page is a surface over the tab, not a place it went.
        if !SystemPages.isStart(page.url) {
            permissions.pageChanged(url: page.url)
            assistantAccess.pageChanged(url: page.url)
        }
        applySiteZoom()
        applySitePopups()
        refreshChrome()
        guard urlString != previous else { return }
        refreshPageColor(from: page)
        refreshFavicon()
        measureBandUnderBar()
        invalidateSessionState()
        readerPageMoved(from: previous)
        translationPageMoved()
        onSameDocumentNavigation?()
        if movedWithinDocument(from: previous, in: page) {
            onInPageMove?()
        }
    }

    /// Whether a WebKit page's address changed inside the document the tab already shows, which is what `pushState`,
    /// `replaceState` and Back or Forward between such entries do. A change of the fragment is a jump within the page, not
    /// a move. The URL of the committed history entry is the proof: it is the address of the entry the page is on, so a
    /// document that is still loading, and whose entry is not committed, does not pass. A Chromium page reports its moves
    /// itself (`onNavigatedWithinDocument`); its history is read later than its address, so this proof does not fit it.
    func movedWithinDocument(from previous: String, in page: BrowserPage) -> Bool {
        guard page.webKit != nil, isShowingRealPage, !isRestoring, let url = page.url, url == committedURL,
              var before = URLComponents(string: previous),
              var after = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return false }
        before.fragment = nil
        after.fragment = nil
        return before != after
    }
    func contentProcessDidTerminate() {
        guard !isClosed else { return }
        isPlayingAudio = false
        awaitsVisit = false
        dialogs.cancelAll()
        onContentProcessTerminated?()
        // Only a WebKit page can come back from its saved interaction state; a Chromium page
        // reloads in place, as before, because unloading would drop its back/forward history.
        if liveView?.webKit != nil, canDiscardWebContent, mayUnloadAfterTermination?() == true {
            Pipeline.log.notice("web content process died in a background tab; restoring it when shown")
            unloadUntilShown()
            return
        }
        if !processState.shouldReloadAfterUnexpectedTermination() {
            Pipeline.log.error("web content process died twice; leaving the tab alone")
            // A service that is given up shows no frame of a page that is not coming (`ChromiumPage.recoverAfterLoss`): the page the tab
            // kept uncovered for the wait is blank now, and is covered like any other until a person's reload presents a document.
            if page.chromium?.remoteConnection.isGivenUp == true {
                hasPresentedContent = false
            }
            return
        }
        Pipeline.log.notice("web content process died; reloading the tab")
        guard let url = URL(string: urlString), !urlString.isEmpty else { return }
        // A Chromium page that kept its last frame for the relaunch (`ChromiumPage.retainedPreview`) stays shown: the cover would
        // hide that frame behind the window's background until the new document commits.
        if page.chromium?.retainedPreview == nil {
            hasPresentedContent = false
        }
        page.load(URLRequest(url: url))
    }

    func coverUntilPresented() {
        hasPresentedContent = false
        coverHold?.cancel()
        coverHold = nil
        awaitPresentation()
    }

    private func awaitPresentation() {
        guard let view = liveView, view.window != nil else { return }
        guard let native = view.webKit else {
            uncover()
            return
        }
        if (native.value(forKey: "_webProcessIdentifier") as? NSNumber)?.int32Value == 0 {
            uncover()
            return
        }
        guard native.responds(to: Self.presentationUpdateSelector),
              let method = native.method(for: Self.presentationUpdateSelector)
        else {
            uncover()
            return
        }
        let done: @convention(block) () -> Void = { [weak self, weak view] in
            MainActor.assumeIsolated {
                guard let self, let view, self.liveView === view else { return }
                if self.isArmingPresentation {
                    self.uncover()
                } else {
                    self.didPresentContent()
                }
            }
        }
        // This SPI returns void; invoke its block-taking IMP without perform's object-return ABI.
        typealias SchedulePresentationUpdate = @convention(c) (
            AnyObject,
            Selector,
            @convention(block) () -> Void
        ) -> Void
        let schedule = unsafeBitCast(method, to: SchedulePresentationUpdate.self)
        isArmingPresentation = true
        schedule(native, Self.presentationUpdateSelector, done)
        isArmingPresentation = false
    }

    func didPresentContent() {
        guard !hasPresentedContent, let view = liveView else { return }
        guard presentedFrameWouldFlash(view) else {
            uncover()
            return
        }
        if coverHold == nil {
            coverHold = Task { [weak self, presentationClock] in
                try? await presentationClock.sleep(for: Self.coverCeiling)
                guard !Task.isCancelled else { return }
                self?.uncover()
            }
        }
        awaitPresentation()
    }

    private func uncover() {
        guard !hasPresentedContent, let view = liveView else { return }
        coverHold?.cancel()
        coverHold = nil
        hasPresentedContent = true
        refreshCanvas(from: view)
        // A Chromium tab that has just been brought back or shown takes its band capture after it has settled.
        refreshPageColor(from: view, onShow: true)
    }

    private func presentedFrameWouldFlash(_ view: BrowserPage) -> Bool {
        Self.wouldFlash(
            painting: view.underPageBackgroundColor,
            inDark: view.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        )
    }
}
