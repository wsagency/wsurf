// SPDX-FileCopyrightText: 2026 Kavoye
// SPDX-License-Identifier: Apache-2.0 AND BUSL-1.1
// Modified for WSurf by wsagency in 2026; based on Linen by Kavoye.
// Linen portions: Apache-2.0; WSurf modifications: BUSL-1.1. See NOTICE.

import AppKit
import CefKit
import Foundation
import Observation
import os
import SwiftUI
import WebKit

@MainActor
@Observable
final class BrowserTab: Identifiable {
    static let placeholderTitle = String(localized: "New Page")

    let id: UUID
    let autofillSave = AutofillSaveSession()
    /// The title of the document, never the name a person gave the tab. History records this one.
    var pageTitle = BrowserTab.placeholderTitle {
        didSet {
            if pageTitle != oldValue {
                onTitleChanged?()
                if customTitle.isEmpty {
                    onPropertiesChanged?(.title)
                }
            }
        }
    }
    var customTitle = "" {
        didSet {
            if customTitle != oldValue {
                onPropertiesChanged?(.title)
            }
        }
    }
    var documentTitles: [URL: String] = [:]
    /// Open in Preview on a Chromium PDF waits for the one download it started (`BrowserTab.savePDF`).
    @ObservationIgnored var pendingPDFOpening: PendingPDFOpening?
    /// How long that wait lasts.
    @ObservationIgnored var pdfOpeningLifetime = Duration.seconds(30)

    var title: String {
        get { customTitle.isEmpty ? pageTitle : customTitle }
        set { pageTitle = newValue }
    }
    var urlString = "" {
        didSet {
            // A tab not loaded yet shows this address to extensions; a loaded one shows `committedURL`.
            if urlString != oldValue, !isMaterialised {
                onPropertiesChanged?(.URL)
            }
            guard oldValue.isEmpty, !urlString.isEmpty, let onFirstAddress else { return }
            self.onFirstAddress = nil
            onFirstAddress()
        }
    }
    /// Called once, when a tab that opened with no address gets one: the moment a person has typed where it goes.
    var onFirstAddress: (() -> Void)?
    var isLoading = false {
        didSet {
            if isLoading != oldValue {
                onPropertiesChanged?(.loading)
            }
        }
    }
    /// Called on a real change of the tab's address, title or loading state, for both engines (every change lands here
    /// through `refreshChrome`). The extension manager turns it into `tabs.onUpdated`.
    @ObservationIgnored var onPropertiesChanged: ((WKWebExtension.TabChangedProperties) -> Void)?
    var isFavorite = false
    var favicon: NSImage?
    var faviconHost = ""
    var progress: Double = 0
    var pageColor: NSColor?
    var isRestoring = false
    var isPlayingAudio = false
    var hasVideo = false
    var isPictureOut = false
    var isAgentWorking: Bool {
        processState.isAgentWorking
    }
    var isMuted = false
    /// True from the moment a tab opens in the background until it first comes on screen. It is not saved, so a
    /// restored, imported or reopened tab is never new.
    var isUnseen = false
    /// The tab the sidebar draws as current. The model keeps it (`BrowserModel.refreshSidebarActive`), so a row reads
    /// its own flag and a switch redraws two rows instead of every row that asked which tab is active.
    var isSidebarActive = false
    var hasNoPageYet: Bool {
        urlString.isEmpty && !isLoading
    }

    private(set) var hoveredLink: URL?

    func noteHoveredLink(
        _ url: URL?,
        modifiers: NSEvent.ModifierFlags = [],
        at anchor: CGPoint = .zero
    ) {
        onLinkHovered?(url, modifiers, anchor)
        guard hoveredLink != url else { return }
        hoveredLink = url
    }

    var canGoBackInWeb = false
    var canGoForwardInWeb = false

    var isShowingStartPage: Bool {
        SystemPages.isStart(committedURL)
    }

    var canGoBack: Bool {
        _ = canGoBackInWeb
        guard isMaterialised else { return false }
        return page.canGoBack || pageBeforeEngineSwitch != nil || hasOpener?() == true
    }

    var canGoForward: Bool {
        _ = canGoForwardInWeb
        guard isMaterialised else { return false }
        return page.canGoForward
    }

    /// `urlString` may include a provisional navigation; this URL reflects the committed page.
    var committedURL: URL? {
        didSet {
            if committedURL != oldValue {
                onPropertiesChanged?(.URL)
            }
        }
    }

    var isControlledByMediaDock = false

    private(set) var preview: NSImage?

    func refreshPreview() {
        guard isMaterialised, isShowingRealPage, !isDeferred, page.window != nil else { return }
        let view = page
        Task { [weak self] in
            guard let image = try? await view.capture(width: 480, fastEncoding: true) else { return }
            guard self?.liveView === view else { return }
            self?.preview = image
        }
    }

    var canvasColor: NSColor?

    /// Page background shown before the web view presents and during pull gestures.
    var surfaceColor: Color {
        canvasColor.map(Color.init(nsColor:)) ?? Theme.windowBackground
    }

    var hasPresentedContent = false
    static let presentationUpdateSelector = Selector(("_doAfterNextPresentationUpdate:"))
    static let coverCeiling: Duration = .milliseconds(400)
    @ObservationIgnored var presentationClock: any Clock<Duration> = ContinuousClock()
    @ObservationIgnored var coverHold: Task<Void, Never>?
    @ObservationIgnored var isArmingPresentation = false
    /// Whether the tab is on screen: the active tab, or a pane beside it. The model keeps it (`BrowserModel.noteFrontTabs`), and a
    /// tab that leaves the front starts the wait before its page is hidden (`reconsiderBackgroundHiding`).
    @ObservationIgnored var isInFront = false {
        didSet {
            guard isInFront != oldValue else { return }
            hasBeenInFront = hasBeenInFront || isInFront
            reconsiderBackgroundHiding()
            dialogs.screenChanged()
        }
    }
    @ObservationIgnored var hasBeenInFront = false
    /// How long a tab that has been in front waits in the background before its page is hidden, so going straight back finds it
    /// shown. `.zero` hides at once.
    @ObservationIgnored var backgroundHidingGrace: Duration = .seconds(10)
    @ObservationIgnored var backgroundClock: any Clock<Duration> = ContinuousClock()
    @ObservationIgnored var backgroundHidingTask: Task<Void, Never>?
    /// True once the tab's page is to be hidden whenever it is not shown: the tab is in the background, nothing needs the page
    /// (`hidesInBackground`) and the wait is over. A kept-alive favorite hides by it, and a page on the shelf by its page's flag.
    var hidesPageInBackground = false
    /// When this tab last stopped being in front, or was created. Monotonic, so time the Mac spends asleep counts as idle.
    @ObservationIgnored var lastForegroundAt = ContinuousClock.now
    /// When the person last used this tab, for the archive. Saved with the session, unlike `lastForegroundAt`.
    @ObservationIgnored var lastActiveAt = Date()

    var security: PageSecurity = .none

    var internalPage: InternalPage? {
        if let addressed = InternalPage(url: URL(string: urlString)) {
            return addressed
        }
        if isMaterialised, !isLoading, let standing = page.url {
            return InternalPage(url: standing)
        }
        return InternalPage(url: committedURL)
    }

    var isShowingSystemPage: Bool {
        internalPage != nil || isShowingStartPage
    }

    /// Only permit internal navigation to the `wsurf:` URL requested by the app.
    private var permittedSystemPage: URL?

    func permitSystemPage(_ url: URL?) {
        permittedSystemPage = SystemPages.isSystem(url) ? url : nil
    }

    func permitsSystemPage(_ url: URL) -> Bool {
        permittedSystemPage == url
    }

    // MARK: - The pin

    var pinnedURL: URL?
    var pinnedTitle = ""
    /// The profile pin this tab is the window's page for. Nil when the tab is not part of the profile's pins.
    var pinID: UUID?
    /// The shared Space row (`SpaceRow`) this tab is the window's page for. Nil for a tab only this window shows.
    var spaceTabID: UUID?
    /// Set on a tab an assistant or MCP client opened in the background. It stays in its window, out of the other windows'
    /// sidebars, until the person moves it into a folder or another Space.
    var staysInItsWindow = false
    var mcpAgentTabOrigin: MCPAgentTabOrigin?
    /// A popup that may close itself on its initial download stays local until a document commits.
    @ObservationIgnored var isProvisionalDownloadPopup = false
    var onProvisionalPopupCommitted: (() -> Void)?
    /// The space of the window this tab belongs to. Nil while it is a pin or inside a pinned folder, which every space
    /// shows, and for a tab that has not joined a space yet.
    var spaceID: UUID? {
        didSet {
            if oldValue != spaceID {
                refreshVaultScope()
            }
        }
    }
    @ObservationIgnored weak var vaultBrowser: BrowserModel?
    // The last scope of the live page is used to retire credentials when its routing changes.
    @ObservationIgnored var lastVaultScope: BrowserVaultScope?
    @ObservationIgnored private(set) var isVaultAccessRevoked = false
    /// Set on the row a window keeps for one of its pages while that page is in a micro window: the id of the page's tab
    /// there. Such a row refers to that tab and is not a tab itself: it never loads, is never in front, and opening it
    /// brings the page back (`AppCoordinator.openMicroPlaceholder`). Nil on every real tab.
    var microTabID: UUID?

    @ObservationIgnored var liveView: BrowserPage? {
        didSet {
            loadedEngine = liveView?.engine
            releaseInvalidDevelopment()
            dialogs.cancelAll()
        }
    }
    private(set) var loadedEngine: BrowserEngine? {
        didSet { presence?.noteChange() }
    }
    @ObservationIgnored weak var presence: SharedTabPresence?
    var remoteMacNames: [String] = []
    var loadedOnOtherMacs: [String] {
        isDeferred ? remoteMacNames : []
    }
    @ObservationIgnored var retiredView: BrowserPage?
    var retirementGeneration = 0
    var pageGeneration = 0 {
        didSet { releaseInvalidDevelopment() }
    }
    @ObservationIgnored var developmentOwner: DevelopmentOwner?
    let sitePermissions: SitePermissions
    let context: BrowserProfileContext
    let dataStore: WKWebsiteDataStore
    var engine: BrowserEngine = .webKit
    @ObservationIgnored var pendingNavigationTask: Task<PageNavigation?, Never>?
    @ObservationIgnored var lastRequestedNavigation: PageNavigation?
    var hasActiveDownload: (() -> Bool)?
    @ObservationIgnored var stoppedNavigation = false
    /// True from the start of a navigation until it finishes, fails or is stopped. An address change in that time belongs
    /// to the load, and its visit is recorded when the load ends.
    @ObservationIgnored var awaitsVisit = false

    var isMaterialised: Bool {
        liveView != nil
    }

    var page: BrowserPage {
        _ = pageGeneration
        if let liveView {
            return liveView
        }
        if let retiredView {
            return retiredView
        }
        engine = preferredEngine(for: deferredURL ?? URL(string: urlString))
        let view = makePage(engine: engine)
        adopt(view)
        return view
    }

    var engineOverride: BrowserEngine?  // A tab opened to compare engines: wins over the site's setting, never written to it.
    /// Default engine for tabs in an Agent Micro Window when neither a WebKit-only origin, an active `signInEngine` hold,
    /// nor an explicit `engineOverride`/`pinnedEngine` chooses otherwise.
    var defaultEngineOverride: BrowserEngine?
    /// The engine chosen for this tab on one origin. Explicitly setting the website default clears it.
    var pinnedEngine: (origin: String, engine: BrowserEngine)?
    /// The engine inherited from a page that opened or navigated this tab via a link, pop-up, peek,
    /// or new window. Applies when the destination has no explicit saved engine and is not a WebKit-only
    /// sign-in origin; cleared on fresh address-bar visits or explicit engine switches.
    var inheritedEngine: BrowserEngine?
    /// Holds a sign-in's redirects in the engine that accepted its first request.
    var signInEngine: BrowserEngine? {
        didSet {
            if signInEngine == nil {
                inheritedSignInOrigin = nil
                signInChainOrigins = []
                signInChainDeadline = nil
            }
            if signInEngine != oldValue {
                signInReturnOrigins = []
                mirroredSignInOrigins = nil
                signInMirrorDeadline = nil
                invalidateSessionState()
            }
        }
    }
    /// Actual visits before the provider, frozen before the callback. A redirect parameter cannot authorize cookie copying.
    @ObservationIgnored var signInReturnOrigins: Set<String> = []
    /// The page origins whose WebKit sign-in this hold already copied to Chromium (`mirrorSignInToChromium`). Nil until the tab
    /// passes a provider's page in this hold: a hold that a restored favourite or an opener gave it is an older sign-in, whose
    /// cookies must not replace what Chromium holds now.
    @ObservationIgnored var mirroredSignInOrigins: Set<String>?
    /// When this hold stops copying: `SignInChain.lifetime` after the tab left its latest provider page. The hold itself can
    /// last much longer, and a page the held tab reaches later is not the sign-in's return.
    @ObservationIgnored var signInMirrorDeadline: Date?
    /// `mirroredSignInOrigins` while this hold may still copy, else nil.
    var openSignInMirror: Set<String>? {
        guard let signInMirrorDeadline, signInClock() < signInMirrorDeadline else { return nil }
        return mirroredSignInOrigins
    }
    /// The HTTP(S) origin that an inherited or same-site-promoted `signInEngine` belongs to.
    /// Keeps automatic redirect and script hops from carrying that session onto unrelated websites,
    /// while staying nil for genuine sign-in provider flows (`webKitOnlyOrigins`) so OAuth callbacks stay in-session.
    @ObservationIgnored var inheritedSignInOrigin: String?
    /// The main-frame origins this tab passed through recently (`SignInChain`).
    @ObservationIgnored var signInChain = SignInChain()
    /// The sites a held provider sign-in belongs to (`SignInChain.origins(leadingTo:)`), such as an app and its SSO service: a
    /// return to any of them keeps `signInEngine`, and those Chromium served move their cookies to WebKit with the hop. Empty
    /// without a hold.
    @ObservationIgnored var signInChainOrigins: Set<String> = []
    /// When the hold on `signInChainOrigins` ends: `SignInChain.lifetime` after the latest provider page. An earlier site that only
    /// happened to be in the chain does not stay in the sign-in once the flow is over.
    @ObservationIgnored var signInChainDeadline: Date?
    /// The sign-in chain's clock; tests replace it.
    @ObservationIgnored var signInClock: () -> Date = Date.init
    /// `signInChainOrigins` while the hold lasts, else none.
    var heldSignInChainOrigins: Set<String> {
        guard let signInChainDeadline, signInClock() < signInChainDeadline else { return [] }
        return signInChainOrigins
    }
    struct SignInDeparture {
        let source: PageNavigation?
        let address: URL
        var navigation: PageNavigation?
    }
    /// Only the commit of the requested WebKit navigation can end the document's session.
    @ObservationIgnored var leavingSignIn: SignInDeparture?
    /// Deferred opener sign-in for a pop-up that starts without an HTTP(S) URL (`about:blank`).
    @ObservationIgnored var pendingOpenerSignIn: OpenerSignIn?
    /// The page a load left when it moved the tab to the other engine, whose history starts empty: Back from its first page
    /// returns there (`goBackAcrossEngines`), with its engine's saved history.
    var pageBeforeEngineSwitch: (url: URL, state: Data?)?
    @ObservationIgnored var inheritedEngineBeforeSwitch: BrowserEngine?
    /// For a tab a page opened: whether that page's tab is still open in the window, and going back to it, which closes this
    /// tab. Back ends there once the tab's own history is spent, as in Safari (`BrowserModel.bindCallbacks`).
    var hasOpener: (() -> Bool)?
    var onBackToOpener: (() -> Void)?
    // An agent tab or tab with an explicit engine cannot start a Chromium submission to a WebKit-only origin.
    var enforcesWebKitOnlySignIn: Bool {
        staysInItsWindow || engineOverride != nil || defaultEngineOverride != nil
    }

    func preferredEngine(for url: URL?, keepingSignIn: Bool = true) -> BrowserEngine {
        guard extensionBaseURL == nil else { return .webKit }
        let origin = SitePermissions.origin(for: url)
        if SitePermissions.webKitOnlyOrigins.contains(origin) {
            // An ordinary tab can already be holding a sign-in started by a form that could not be reissued.
            if keepingSignIn, signInEngine == .chromium, !enforcesWebKitOnlySignIn {
                return .chromium
            }
            return .webKit
        }
        if keepingSignIn, let signInEngine, heldSignInChainOrigins.contains(origin) {
            return signInEngine
        }
        if let engineOverride {
            return engineOverride
        }
        guard !origin.isEmpty else { return defaultEngineOverride ?? inheritedEngine ?? .webKit }
        if keepingSignIn, let signInEngine {
            return signInEngine
        }
        if let pinnedEngine, pinnedEngine.origin == origin {
            return pinnedEngine.engine
        }
        if let defaultEngineOverride {
            return defaultEngineOverride
        }
        if keepingSignIn, let authorization = signInChain.authorizationEngine(for: origin, now: signInClock()) {
            return authorization
        }
        if let stored = sitePermissions.storedEngine(for: origin) {
            return stored
        }
        return inheritedEngine ?? .webKit
    }

    func resumeFavoriteSignIn(for url: URL?) {
        guard isPinnedForProfile || isFavorite, signInEngine != .chromium else { return }
        let siteChoice = pinnedEngine?.origin == SitePermissions.origin(for: url) ? pinnedEngine?.engine : nil
        signInEngine = (engineOverride ?? siteChoice) == .chromium ? nil : .webKit
    }

    func makePage(engine: BrowserEngine) -> BrowserPage {
        switch engine {
        case .webKit:
            BrowserPage(webKit: context.webViewPool.makeColdView(dataStore: dataStore), context: context)
        case .chromium:
            BrowserPage(chromium: ChromiumPage(context: context))
        }
    }
    var onNavigationStarted: ((URL) -> Void)?
    var onNavigationFinished: ((Bool) -> Void)?
    var onNavigationOutsideExtension: ((URL) -> Void)?
    var onNewWindow: ((WKWebView, Bool) -> Void)?
    /// A Chromium page's pop-up: the page that will host it, and whether to show it.
    var onNewChromiumPopup: ((BrowserPage, URL, Bool) -> Void)?
    var onOpenInNewTab: ((URL, Bool) -> Void)?
    /// A tab a page's script asked for with no click behind it (`window.open` the pop-up blocker lets through): opened in the
    /// background, and never a person's action.
    var onOpenScriptTab: ((URL) -> Void)?
    var onOpenInNewWindow: ((URL, Bool) -> Void)?
    var onOpenInPeek: ((URL, CGPoint) -> Void)?
    var onSummarizeLink: ((URL, CGPoint) -> Void)?
    var onCloseRequested: (() -> Void)?
    var onPictureInPictureChanged: ((Bool) -> Void)?
    var onPictureReturnExpected: (() -> Void)?
    var onDownload: ((WKDownload, URL?, _ closesPopup: Bool) -> Void)?
    var onSaveDocument: ((Data, String, URL?, Bool) async -> Void)?
    var onChromiumDownload: ((BrowserPage, CefDownload, String, @escaping (CefDownloadDecision) -> Void) -> Void)?
    var onChromiumDownloadProgress: ((BrowserPage, CefDownload) -> Void)?
    var onPageRetired: ((BrowserPage) -> Void)?
    var onLinkHovered: ((URL?, NSEvent.ModifierFlags, CGPoint) -> Void)?

    let extensionBaseURL: URL?
    let popups: TabPopupPolicy
    let externalApps: TabExternalAppPolicy

    var navigationDelegate: TabNavigationDelegate?
    let permissions: TabPermissionCenter
    let assistantAccess: TabAssistantAccessCenter
    let find = FindSession()
    let translation = PageTranslation()
    let reader = ReaderSession()
    /// Whether this tab is the one in front. Only that tab asks its page for an article, so a window of background tabs does not
    /// scan them all. The model answers; a tab without one is never in front.
    @ObservationIgnored var isFrontTab: () -> Bool = { false }
    /// Whether the person can see this tab: the one in front, a pane of the split on screen, or a peek. The model answers.
    @ObservationIgnored var isOnScreen: () -> Bool = { true }
    let dialogs = PageDialogQueue()

    /// Waits until the tab is on screen. False when `webView` stopped being its page first.
    func untilOnScreen(_ webView: WKWebView) async -> Bool {
        // ponytail: polls while a capture request waits; an event from the model if many ever wait at once.
        while !isOnScreen() {
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return false }
            guard !isClosed, liveView?.webKit === webView else { return false }
        }
        return true
    }

    let isPrivate: Bool

    var progressObservation: NSKeyValueObservation?
    var loadingObservation: NSKeyValueObservation?
    var cameraObservation: NSKeyValueObservation?
    var microphoneObservation: NSKeyValueObservation?
    var displayCaptureObservation: DisplayCaptureObservation?
    var pageBackgroundObservation: NSKeyValueObservation?
    var addressObservation: NSKeyValueObservation?
    var titleObservation: NSKeyValueObservation?
    var backObservation: NSKeyValueObservation?
    var forwardObservation: NSKeyValueObservation?
    var fullscreenObservation: NSKeyValueObservation?
    var secureContentObservation: NSKeyValueObservation?
    let processState = TabProcessState()
    var provisionalNavigation: PageNavigation?
    var committedNavigation: PageNavigation?

    init(
        id: UUID = UUID(),
        extensionHost: ExtensionPageHost? = nil,
        adopting: WKWebView? = nil,
        adoptingPage: BrowserPage? = nil,
        restoring: Bool = false,
        opensBlank: Bool = true,
        privately: Bool = false,
        sitePermissions: SitePermissions? = nil,
        context: BrowserProfileContext? = nil
    ) {
        let context = context ?? .shared(for: privately ? .privateBrowsing() : .original())
        precondition(!privately || context.profile.isPrivate)
        let sitePermissions = sitePermissions ?? context.sitePermissions
        self.id = id
        self.sitePermissions = sitePermissions
        self.context = context
        dataStore = adopting?.configuration.websiteDataStore
            ?? extensionHost?.configuration.websiteDataStore ?? context.dataStore
        isPrivate = context.profile.isPrivate
        popups = TabPopupPolicy(store: sitePermissions, settings: context.settings)
        externalApps = TabExternalAppPolicy(store: sitePermissions, isPrivate: isPrivate)
        permissions = TabPermissionCenter(store: sitePermissions)
        assistantAccess = TabAssistantAccessCenter(store: sitePermissions)
        permissions.persistsAnswers = !isPrivate
        assistantAccess.persistsAnswers = !isPrivate
        let opensStartPage = opensBlank && adopting == nil && adoptingPage == nil && extensionHost == nil && !restoring
        if opensStartPage {
            pageTitle = SystemPages.startTitle
        }
        if let adopting {
            // WebKit requires this exact view, with the opener's configuration attached.
            liveView = BrowserPage(webKit: adopting, context: context)
            extensionBaseURL = nil
        } else if let adoptingPage {
            // A Chromium pop-up: CEF makes its browser in this page, with the opener's request context.
            precondition(adoptingPage.context === context)
            liveView = adoptingPage
            extensionBaseURL = nil
        } else if let extensionHost {
            liveView = BrowserPage(webKit: context.webViewPool.makeView(configuration: extensionHost.configuration), context: context)
            extensionBaseURL = extensionHost.baseURL
            pageTitle = extensionHost.name
            favicon = extensionHost.icon
        } else {
            liveView = opensStartPage ? BrowserPage(webKit: context.webViewPool.acquire(), context: context) : nil
            extensionBaseURL = nil
        }
        if let liveView {
            adopt(liveView)
        }
        find.driver = .browserPage { [weak self] in self?.shownPage }
        dialogs.isOnScreen = { [weak self] in self?.isOnScreen() ?? false }
        reader.driver = .page { [weak self] in self?.liveView }
        assistantAccess.onPolicyChanged = { [weak self] in self?.releaseInvalidDevelopment() }
        autofillSave.isAgentControlled = { [weak self] in self?.isAgentControlled ?? true }
        processState.onControlChange = { [weak self] in self?.agentControlChanged() }
        if opensStartPage {
            permitSystemPage(SystemPages.start)
            page.load(URLRequest(url: SystemPages.start))
        }
    }

    // MARK: - Discarding

    var canDiscardWebContent: Bool {
        guard !isDeferred, intrinsicProtectionReason == nil else { return false }
        return !urlString.isEmpty
    }

    var intrinsicProtectionReason: TabProtectionReason? {
        processState.protectionReason(
            isPrivate: isPrivate,
            isExtensionPage: extensionBaseURL != nil,
            hasDeviceAccess: !permissions.live.isEmpty,
            hasMediaPlayback: isControlledByMediaDock || isPlayingAudio || isPictureOut
        )
    }

    var hasEditedForm: Bool {
        processState.hasEditedForm
    }
    var isSharingScreen: Bool {
        processState.isSharingScreen
    }

    func setAgentWorking(_ isWorking: Bool) {
        processState.setAgentWorking(isWorking)
    }

    func setExternalAutomationWorking(_ isWorking: Bool) {
        processState.isExternalAutomationWorking = isWorking
    }

    func notePageActivity(_ signal: PageActivitySignal) {
        processState.notePageActivity(signal)
    }

    func clearPageActivity() {
        processState.clearPageActivity()
    }

    func discardWebContent() {
        guard canDiscardWebContent else { return }
        unloadUntilShown()
    }

    /// Drops the web view and keeps the session; a replacement view is made when the tab is shown.
    func unloadUntilShown() {
        guard let outgoing = liveView else { return }
        let state = sessionState
        let url = URL(string: urlString)
        guard state != nil || url != nil else { return }

        cancelBandRecheck()
        // The wake loads the address again, and a page loaded that way opens at the top. WebKit's own state restores the
        // position and disarms this (`restoreDeferredState`).
        if let url, lastReportedScrollURL?.absoluteString == url.absoluteString {
            rememberScrollOffset()
            wakeScroll.arm(offset: lastReportedScrollY, for: url.absoluteString)
        } else {
            wakeScroll.disarm()
        }
        retire(outgoing)
        stoppedNavigation = false
        awaitsVisit = false

        // Keep the session and create a replacement view when the tab becomes visible.
        liveView = nil
        hasPresentedContent = false
        deferRestore(state: state, url: url)
        processState.markUnloaded()
    }

    @ObservationIgnored var retirement: Task<Void, Never>?
    @ObservationIgnored var engineSwitchTask: Task<Bool, Never>?

    var onLocationRevoked: (() -> Void)?

    var onSameDocumentNavigation: (() -> Void)?
    /// The address changed without a new document: `pushState`, `replaceState`, or Back and Forward between such entries.
    /// A change of the fragment alone is not one.
    var onInPageMove: (() -> Void)?
    var onTitleChanged: (() -> Void)?

    var onContentProcessTerminated: (() -> Void)?
    /// Whether the model lets a tab whose web-content process died wait unloaded until it is shown:
    /// not the active tab, not visible in a split, not a favorite, and not otherwise protected from
    /// unloading. An unwired tab answers no, which keeps the immediate reload.
    var mayUnloadAfterTermination: (() -> Bool)?

    private(set) var isClosed = false
    @ObservationIgnored private(set) var isDismissing = false

    /// A departing Peek stays alive for its animation, including any page an in-flight engine switch installs.
    func revokeVaultAccess() {
        guard !isVaultAccessRevoked else { return }
        isVaultAccessRevoked = true
        lastVaultScope = .unavailable
        invalidateSpaceVault()
    }

    /// Silences media playback and prevents background view parking while a dismissed tab or Peek animates out.
    func silenceForDismissal() {
        isDismissing = true
        pendingNavigationTask?.cancel()
        isPlayingAudio = false
        hasVideo = false
        isPictureOut = false
        liveView?.silenceMediaForDismissal()
    }

    func detach() {
        guard !isClosed else { return }
        isClosed = true
        isPlayingAudio = false
        hasVideo = false
        isPictureOut = false
        signInChain = SignInChain()
        signInChainOrigins = []
        signInChainDeadline = nil
        releaseCurrentDevelopment(reason: .tabClosed)
        translation.documentChanged()
        reader.pageChanged()
        pendingNavigationTask?.cancel()
        coverHold?.cancel()
        backgroundHidingTask?.cancel()
        bandRecheck?.cancel()
        onChromiumDownload = nil
        onChromiumDownloadProgress = nil
        hasActiveDownload = nil
        onNavigationStarted = nil
        onProvisionalPopupCommitted = nil
        onFirstAddress = nil
        onNavigationFinished = nil
        onNavigationOutsideExtension = nil
        onNewWindow = nil
        onNewChromiumPopup = nil
        onOpenInNewTab = nil
        onOpenScriptTab = nil
        onOpenInNewWindow = nil
        onOpenInPeek = nil
        onSummarizeLink = nil
        onCloseRequested = nil
        hasOpener = nil
        onBackToOpener = nil
        onPictureInPictureChanged = nil
        onPictureReturnExpected = nil
        onDownload = nil
        onSaveDocument = nil
        onLinkHovered = nil
        onSameDocumentNavigation = nil
        onInPageMove = nil
        onTitleChanged = nil
        onPropertiesChanged = nil
        onContentProcessTerminated = nil
        mayUnloadAfterTermination = nil
        onLocationRevoked = nil
        if let view = liveView {
            retire(view)
        }
        liveView = nil
    }

    // MARK: - Page colour

    var holdsPageColor = false
    var isMeasuringBand = false
    var needsBandRemeasure = false
    /// What the band colour was measured for: the address and light or dark mode (`BandKey`).
    @ObservationIgnored var bandMeasuredKey: BandKey?
    /// The one look at a Chromium tab's band colour after it has come to the front (`scheduleBandRecheck`), and the clock that times it.
    @ObservationIgnored var bandRecheck: Task<Void, Never>?
    @ObservationIgnored var bandClock: any Clock<Duration> = ContinuousClock()
    /// True from the start of a wake until its band look has run: the page is not at its saved place yet, so no capture is taken for it.
    @ObservationIgnored var bandWakePending = false
    /// How many band captures this tab has started, for tests.
    @ObservationIgnored var bandMeasureCount = 0

    // MARK: - Zoom

    private(set) var zoomChanges = 0

    func zoomDidChange() {
        zoomChanges &+= 1
        recordSiteZoom()
    }

    // MARK: - Per-site zoom

    var zoomHost = ""

    func applySiteZoom() {
        let host = SystemPages.isSystem(page.url)
            ? ""
            : page.url?.host()?.lowercased() ?? ""
        guard host != zoomHost else { return }
        zoomHost = host
        let remembered = host.isEmpty ? nil : context.pageZoom.level(for: host)
        page.pageZoom = remembered ?? context.settings.pageZoom
        zoomChanges &+= 1
    }

    fileprivate func recordSiteZoom() {
        guard !context.privateSessionEnded, !zoomHost.isEmpty, !isPrivate || context.profile.isPrivate else { return }
        context.pageZoom.set(page.pageZoom, for: zoomHost, defaultZoom: context.settings.pageZoom)
    }

    // MARK: - Scroll return

    var lastReportedScrollY: Double = 0
    var lastReportedScrollURL: URL?
    private var scrollReturns = ScrollReturnMemory()
    /// Set when the tab sleeps, used once by the load that wakes it (`restoreScrollOffsetIfNeeded`).
    @ObservationIgnored var wakeScroll = WakeScroll()

    func rememberScrollOffset() {
        scrollReturns.remember(lastReportedScrollY, leaving: lastReportedScrollURL?.absoluteString)
    }

    /// Monotonically incremented only on real main-frame document commits (never on `history.pushState` or hash changes)
    /// and engine replacements.
    @ObservationIgnored private(set) var documentCommitEpoch: UInt64 = 0
    /// Shared by automation connections so taking over or disconnecting cannot remove the document's protection.
    @ObservationIgnored var mcpCredentialTaint: (commitEpoch: UInt64, mainDocumentID: String?)?
    @ObservationIgnored var mcpSecretWriteEpoch: UInt64?
    var isMCPCredentialTainted: Bool {
        mcpCredentialTaint?.commitEpoch == documentCommitEpoch
    }
    @ObservationIgnored private var documentCommitObservers: [UUID: @MainActor () -> Void] = [:]

    func observeDocumentCommit(id: UUID, handler: @escaping @MainActor () -> Void) {
        documentCommitObservers[id] = handler
    }

    func removeDocumentCommitObserver(id: UUID) {
        documentCommitObservers[id] = nil
    }

    func notifyDocumentCommitted() {
        documentCommitEpoch &+= 1
        mcpCredentialTaint = nil
        mcpSecretWriteEpoch = nil
        for observer in Array(documentCommitObservers.values) {
            observer()
        }
    }

    func noteDocumentChanged() {
        lastReportedScrollY = 0
        lastReportedScrollURL = nil
        if isShowingRealPage {
            find.pageChanged()
        }
    }

    func restoreScrollOffsetIfNeeded() {
        if let stored = wakeScroll.take(finishedAt: page.url?.absoluteString) {
            lastReportedScrollY = stored
            lastReportedScrollURL = page.url
            page.evaluateJavaScript(Self.restoreScrollScript(to: stored), completionHandler: nil)
            return
        }
        guard pendingTransition == .backForward,
              let stored = scrollReturns.offset(returningTo: page.url?.absoluteString)
        else { return }
        lastReportedScrollY = stored
        lastReportedScrollURL = page.url
        page.evaluateJavaScript(Self.restoreScrollScript(to: stored), completionHandler: nil)
    }

    var pendingTransition: HistoryStore.Transition = .typed

    func noteTransition(_ transition: HistoryStore.Transition) {
        pendingTransition = transition
    }

    // MARK: - Deferred restore

    private(set) var isDeferred = false {
        didSet { presence?.noteChange() }
    }
    var reclaimState: TabReclaimState {
        processState.reclaimState
    }

    private var loadedDeferredState: Data?
    /// Reads the saved state the first time it is needed, so a restored background tab does not carry it from launch.
    private var deferredStateLoader: (@MainActor () -> Data?)?
    private var deferredState: Data? {
        if let load = deferredStateLoader {
            deferredStateLoader = nil
            loadedDeferredState = load()
        }
        return loadedDeferredState
    }
    private var deferredURL: URL?

    func deferRestore(url: URL, loadState: @escaping @MainActor () -> Data?) {
        deferredStateLoader = loadState
        deferredURL = url
        isDeferred = true
    }

    func deferRestore(state: Data?, url: URL?) {
        guard state != nil || url != nil else { return }
        loadedDeferredState = state
        deferredURL = url
        isDeferred = true
    }

    private var cachedSessionState: Data?
    private var hasFreshSessionState = false

    private(set) var sessionStateGeneration = 1

    var sessionState: Data? {
        if isDeferred {
            return deferredState
        }
        guard isMaterialised else {
            return cachedSessionState
        }
        if !hasFreshSessionState {
            cachedSessionState = page.savedInteractionState(keepingWebKitSignIn: signInEngine == .webKit)
            hasFreshSessionState = true
        }
        return cachedSessionState
    }

    func invalidateSessionState() {
        hasFreshSessionState = false
        sessionStateGeneration &+= 1
    }

    /// The person asked for this deferred page (Load Tab, Reopen Closed Tab): its load, made when the tab is shown, is theirs
    /// (`load(byPerson:)`). Showing a tab does not say so by itself: a session restore shows tabs too.
    var deferredLoadByPerson = false

    /// `byPerson`: Duplicate Tab. Otherwise the restore is the person's only if `deferredLoadByPerson` says so.
    func realizeDeferredSession(byPerson: Bool = false) {
        // The page a micro window row stands for is live in the micro window; loading it here would make a second one.
        guard isDeferred, microTabID == nil else { return }
        let byPerson = byPerson || deferredLoadByPerson
        let state = deferredState
        let url = deferredURL
        processState.beginReload()
        clearDeferredSession()
        invalidateSessionState()
        isRestoring = true
        bandWakePending = true
        if let retirement {
            pendingNavigationTask?.cancel()
            pendingNavigationTask = Task { [weak self] in
                await retirement.value
                guard let self, !isClosed, !Task.isCancelled else { return nil }
                pendingNavigationTask = nil
                let navigation = restoreDeferredState(state, url: url, byPerson: byPerson)
                // WebKit can reject its saved state; the fresh load may have to replace that view with Chromium.
                return await pendingNavigationTask?.value ?? navigation
            }
        } else {
            lastRequestedNavigation = restoreDeferredState(state, url: url, byPerson: byPerson)
        }
    }

    func restoreDeferredState(_ state: Data?, url: URL?, byPerson: Bool) -> PageNavigation? {
        permitSystemPage(url)
        if let url {
            urlString = url.absoluteString
        }
        if let state, let native = BrowserPage.webKitHistory(in: state) {
            if native.keepsSignIn {
                resumeFavoriteSignIn(for: url)
            }
            if preferredEngine(for: url) == .webKit, page.restoreWebKitHistory(native.data) {
                wakeScroll.disarm()
                return nil
            }
        }
        if let url {
            if isPinnedForProfile || isFavorite {
                // End any sign-in hold. A pinned copy with Chromium history still needs its inherited engine.
                let restoresChromium = inheritedEngine == .chromium && state.flatMap(BrowserPage.chromiumHistory(in:)) != nil
                noteNavigation(to: url, startedByUser: true, preservesInheritedEngine: restoresChromium)
                if let loadedEngine, loadedEngine != preferredEngine(for: url) {
                    return load(url, transition: pendingTransition, byPerson: byPerson)
                }
            }
            if let state {
                // A Chromium state: its Back and Forward entries, which load only when visited, then the address alone.
                page.seedHistory(from: state)
            }
            return loadDirect(url, byPerson: byPerson)
        }
        isRestoring = false
        return nil
    }

    func discardDeferredSession() {
        clearDeferredSession()
        processState.finishReload()
    }

    /// Replaces the deferred page's old payload when another Mac changes its URL.
    func applySharedURL(_ url: URL) {
        if isDeferred || !isMaterialised {
            clearDeferredSession()
            urlString = url.absoluteString
            deferRestore(state: nil, url: url)
            invalidateSessionState()
        } else {
            _ = load(url, startedByUser: false)
        }
    }

    private func clearDeferredSession() {
        isDeferred = false
        deferredLoadByPerson = false
        loadedDeferredState = nil
        deferredStateLoader = nil
        deferredURL = nil
    }

    func finishReclaim() {
        processState.finishReload()
    }

    var isShowingError = false
    var isLoadingErrorPage = false
    /// The navigation of the error document that `isLoadingErrorPage` waits for. Any other navigation that starts replaces it.
    var errorDocumentNavigation: PageNavigation?
}
