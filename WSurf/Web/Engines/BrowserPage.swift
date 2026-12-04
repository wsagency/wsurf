// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import AppKit
import Foundation
import WebKit
import WSurfVault

@MainActor
final class BrowserPage: NSView {
    let engine: BrowserEngine
    let webKit: WKWebView?
    let chromium: ChromiumPage?
    let context: BrowserProfileContext
    var vaultScopeProvider: (@MainActor () -> BrowserVaultScope)?
    var vaultScope: BrowserVaultScope {
        guard !isClosed, !isPrivate else { return .unavailable }
        return vaultScopeProvider?() ?? .profile(context.profile)
    }

    nonisolated struct VaultContext: Equatable, Sendable {
        let scope: BrowserVaultScope
        let generation: UInt64
    }

    var vaultContext: VaultContext {
        VaultContext(scope: vaultScope, generation: credentialGeneration)
    }

    var profileID: UUID {
        context.profile.id
    }
    var isPrivate: Bool {
        context.profile.isPrivate
    }
    var nativeView: NSView {
        self
    }
    /// Told when light or dark mode reaches the page's view, for the tab to look at its page colour again.
    var onEffectiveAppearanceChange: (() -> Void)?

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onEffectiveAppearanceChange?()
    }
    var topBarInset: CGFloat = 0 {
        didSet {
            guard topBarInset != oldValue else { return }
            (superview as? WebViewContainer)?.layoutPage()
        }
    }

    /// MCP development viewport in CSS pixels; nil is normal layout. Never persisted. The real page is laid out at this size
    /// (it may exceed the host, which clips it) so `innerWidth`/`innerHeight` are the requested values.
    var developmentViewport: CGSize? {
        didSet {
            guard developmentViewport != oldValue else { return }
            (superview as? WebViewContainer)?.layoutPage()
        }
    }

    func frameInViewport(_ viewport: CGRect) -> CGRect {
        if let size = developmentViewport {
            let zoom = pageZoom
            let height = size.height * zoom
            return CGRect(x: viewport.minX, y: viewport.maxY - topBarInset - height, width: size.width * zoom, height: height)
        }
        return CGRect(x: viewport.minX, y: viewport.minY, width: viewport.width, height: max(1, viewport.height - topBarInset))
    }

    /// True while the page waits off screen on its window's parking shelf. It still renders, but it must never take keyboard
    /// focus: the person may be typing in the page the window shows.
    var isParked: Bool {
        superview is WebViewParkingShelf
    }

    /// Until when input WSurf dispatched for an agent counts as recent: longer than an engine's transient user activation, so a
    /// page cannot use that input to open a file chooser or menu in front of the person later (`markAutomatedInput`).
    var automatedInputUntil: ContinuousClock.Instant?

    /// Whether the page is hidden while it waits on the shelf. The shelf is in the window and no part of it is hidden, so both
    /// engines count a parked page shown: it reports `visible` and runs animation frames at the display rate. A hidden page
    /// reports `hidden`, runs none and paints nothing, and still loads and plays. The tab keeps this in step with what it is
    /// doing (`BrowserTab.followBackgroundHiding`); a page nobody sets it on stays shown, as it always was.
    var hidesWhileParked = false {
        didSet {
            guard hidesWhileParked != oldValue else { return }
            if !hidesWhileParked {
                isHidden = false
            } else if isParked {
                isHidden = true
            }
        }
    }

    /// Key-value coding finds the private getter `_windowOcclusionDetectionEnabled` and setter `_setWindowOcclusionDetectionEnabled:`
    /// from this key; the underscored name as a key would match no setter and raise.
    private static let occlusionKey = "windowOcclusionDetectionEnabled"

    /// WebKit stops painting, pauses animation frames, throttles timers and reports `document.visibilityState` hidden in a page
    /// whose window is covered by other apps. A tab an external connection controls stays visible instead, so its screenshots,
    /// waits and pages that wait to be seen (bot checks) work with WSurf in the background. Private API, used only where the
    /// view answers to it. Chromium gets the same from a process-wide switch (`ChromiumRuntime.ensureInitialized`).
    var ignoresWindowOcclusion: Bool {
        get {
            guard let webKit, webKit.responds(to: NSSelectorFromString("_windowOcclusionDetectionEnabled")) else { return false }
            return webKit.value(forKey: Self.occlusionKey) as? Bool == false
        }
        set {
            guard let webKit, webKit.responds(to: NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")),
                newValue != ignoresWindowOcclusion
            else { return }
            webKit.setValue(!newValue, forKey: Self.occlusionKey)
            // WebKit reads the setting only when it next works out whether the view is visible, which a window that stays
            // covered never prompts. `viewDidUnhide` is that prompt and changes nothing else, so the page turns visible now
            // (or hidden again once nobody controls it) instead of at the next window change.
            webKit.viewDidUnhide()
        }
    }

    @objc dynamic var url: URL?
    @objc dynamic var title: String?
    @objc dynamic var isLoading = false
    @objc dynamic var estimatedProgress: Double = 0
    @objc dynamic var canGoBack = false
    @objc dynamic var canGoForward = false
    @objc dynamic var hasOnlySecureContent = false
    @objc dynamic var underPageBackgroundColor: NSColor = .windowBackgroundColor
    @objc dynamic var isFullscreen = false

    var onNavigationStarted: ((PageNavigation?, URL?) -> Void)?
    var onNavigationCommitted: ((PageNavigation?) -> Void)?
    var onNavigationFinished: ((PageNavigation?) -> Void)?
    var onNavigationFailed: ((PageNavigation?, Error) -> Void)?
    var onMainFrameResponse: ((URLResponse) -> Void)?
    var onContentProcessTerminated: (() -> Void)?
    var onHistoryChanged: (() -> Void)?
    /// The engine saw the page move inside its document, to an address that differs in more than the fragment. Chromium only:
    /// WebKit has no such event, and the tab tells the move from its address and history entry.
    var onNavigatedWithinDocument: (() -> Void)?
    var onLinkHovered: ((URL?) -> Void)?
    /// Chromium only: these frames (the engine's ids) are gone, or show another document, so what they said is over.
    var onFramesRetired: ((Set<String>) -> Void)?
    var onNativeAudioChanged: ((Bool) -> Void)?
    var isNativeAudioPlaying = false
    /// Prevents background view parking while a dismissed tab or Peek is closing.
    var suppressesParking = false
    var onZoomChanged: (() -> Void)?
    /// The tab's dialog queue, which the engine's dialog handler asks before it shows a sheet.
    weak var dialogs: PageDialogQueue?
    private(set) var credentialGeneration: UInt64 = 0
    private var credentialInvalidationObservers: [UUID: @MainActor @Sendable (BrowserPage, String?) -> Void] = [:]

    @discardableResult
    func addCredentialInvalidationObserver(
        _ handler: @escaping @MainActor @Sendable (BrowserPage, String?) -> Void
    ) -> UUID {
        let id = UUID()
        credentialInvalidationObservers[id] = handler
        return id
    }

    func removeCredentialInvalidationObserver(_ id: UUID) {
        credentialInvalidationObservers[id] = nil
    }

    func invalidateCredentialContexts(documentID: String? = nil) {
        if documentID == nil {
            precondition(credentialGeneration < .max, "WebAuthn context generation exhausted.")
            credentialGeneration += 1
        }
        for handler in Array(credentialInvalidationObservers.values) {
            handler(self, documentID)
        }
    }

    /// A WebKit page's `hasOnlySecureContent` is WebKit's own and its certificates' (`CertificateStanding`). Chromium sets the
    /// property itself and never touches this.
    var certificateStanding = CertificateStanding() {
        didSet { hasOnlySecureContent = certificateStanding.isSecure }
    }
    var observations: [NSKeyValueObservation] = []
    var nativeAudioObserver: NativeAudioObserver?
    var inspectorFrameObserver: NSObjectProtocol?
    var inspectorObscuredObserver: NSKeyValueObservation?
    weak var observedInspectorView: WKWebView?
    var isAdjustingInspectorLayout = false
    private let navigations = NSMapTable<WKNavigation, PageNavigation>(keyOptions: .weakMemory, valueOptions: .weakMemory)
    static let owners = NSMapTable<WKWebView, BrowserPage>(keyOptions: .weakMemory, valueOptions: .weakMemory)
    private static let scriptWorlds = NSMapTable<WKUserScript, WKContentWorld>(keyOptions: .weakMemory, valueOptions: .strongMemory)
    static let playingAudioKey = "_isPlayingAudio"
    static let playingAudioSelector = Selector(("_isPlayingAudio"))
    static let closeSelector = Selector(("_close"))
    var handlers: [String: (BrowserScriptMessage) -> Void] = [:]
    var closed = false
    var isClosed: Bool {
        closed || chromium?.isClosed == true
    }

    /// Where WSurf's own DOM-only page scripts and their message handlers live, on both engines: an isolated world, so the
    /// page sees none of their globals, wrappers, message handlers or `__wsurfSend`.
    static let servicesWorld = WKContentWorld.world(name: "WSurfServices")

    init(webKit: WKWebView, context: BrowserProfileContext) {
        engine = .webKit
        self.webKit = webKit
        chromium = nil
        self.context = context
        super.init(frame: webKit.frame)
        embed(webKit)
        Self.owners.setObject(self, forKey: webKit)
        observe(webKit)
        observeNativeAudio(webKit)
    }

    init(chromium: ChromiumPage) {
        engine = .chromium
        webKit = nil
        self.chromium = chromium
        context = chromium.context
        super.init(frame: chromium.frame)
        chromium.owner = self
        embed(chromium)
    }

    required init?(coder: NSCoder) {
        nil
    }

    isolated deinit {
        stopObservingInspector()
    }

    /// WebKit's docked Web Inspector lays out its sibling `WKWebView` using unflipped AppKit coordinates
    /// (`y = 0` at the bottom), so WebKit pages stay unflipped while Chromium keeps top-left coordinates.
    override var isFlipped: Bool {
        chromium != nil
    }

    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        handleAddedInspectorSubview(subview)
    }

    override func willRemoveSubview(_ subview: NSView) {
        super.willRemoveSubview(subview)
        handleRemovedInspectorSubview(subview)
    }

    override func layout() {
        super.layout()
        normalizeDockedInspectorLayout()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        normalizeDockedInspectorLayout()
    }
    override var acceptsFirstResponder: Bool {
        !closed
    }

    /// The browser window is full-size content under a transparent titlebar with a toolbar, so the top of the page (up to
    /// about 66 pt from the window's top) lies in the titlebar. There the window server moves the window on a press and the
    /// click never reaches the app, except over the views this private AppKit hook names. AppKit names a WKWebView by itself
    /// but not Chromium's plain host view, so a Chromium page lost every click in that band (a Google avatar in the Minimal
    /// window). Answering for the page covers both engines. Only the part on screen counts: a parked page sits at full size
    /// in a zero-size shelf. A view that does not clip can report a visible rect past its bounds, so it is cut to them.
    @objc(_opaqueRectForWindowMoveWhenInTitlebar)
    func opaqueRectForWindowMoveWhenInTitlebar() -> NSRect {
        isHiddenOrHasHiddenAncestor ? .zero : visibleRect.intersection(bounds)
    }

    override func becomeFirstResponder() -> Bool {
        guard !closed else { return false }
        if let webKit {
            return window?.makeFirstResponder(webKit) == true
        }
        if let chromium, let remote = chromium.remote {
            // A page that runs in the Chromium service takes the keys and text through its content view (D4-11), as a web view does
            // itself: that view is the first responder, never the page.
            guard let view = remote.contentView else { return true }
            return window?.makeFirstResponder(view) == true
        }
        return chromium?.becomeFirstResponder() == true
    }

    static func from(_ view: WKWebView) -> BrowserPage? {
        owners.object(forKey: view)
    }

    private func embed(_ view: NSView) {
        autoresizingMask = [.width, .height]
        view.frame = bounds
        view.autoresizingMask = [.width, .height]
        addSubview(view)
    }

    private func observe(_ view: WKWebView) {
        observations = [
            view.observe(\.url, options: [.initial, .new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.url = view.url }
            },
            view.observe(\.title, options: [.initial, .new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.title = view.title }
            },
            view.observe(\.isLoading, options: [.initial, .new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.isLoading = view.isLoading }
            },
            view.observe(\.estimatedProgress, options: [.initial, .new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.estimatedProgress = view.estimatedProgress }
            },
            view.observe(\.canGoBack, options: [.initial, .new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.canGoBack = view.canGoBack }
            },
            view.observe(\.canGoForward, options: [.initial, .new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.canGoForward = view.canGoForward }
            },
            view.observe(\.hasOnlySecureContent, options: [.initial, .new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.certificateStanding.webKitSecure = view.hasOnlySecureContent }
            },
            view.observe(\.serverTrust, options: [.initial, .new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.serverTrustChanged(view.serverTrust) }
            },
            view.observe(\.underPageBackgroundColor, options: [.initial, .new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.underPageBackgroundColor = view.underPageBackgroundColor }
            },
            view.observe(\.fullscreenState, options: [.initial, .new]) { [weak self] view, _ in
                MainActor.assumeIsolated {
                    self?.isFullscreen = view.fullscreenState == .inFullscreen || view.fullscreenState == .enteringFullscreen
                }
            },
        ]
    }

    func navigation(for native: WKNavigation?) -> PageNavigation? {
        guard let native else { return nil }
        if let existing = navigations.object(forKey: native) {
            return existing
        }
        let wrapped = PageNavigation(webKit: native)
        navigations.setObject(wrapped, forKey: native)
        return wrapped
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // A dialog waiting for the tab to come to the front needs the window its page is in.
        dialogs?.screenChanged()
    }

    /// A page sent elsewhere has its waiting dialogs answered as cancelled first: a sheet shown later would ask about a
    /// document that is gone, and the page may be unable to leave while its dialog is unanswered.
    private func leave() {
        dialogs?.cancelAll()
    }

    /// `byPerson`: a person asked for this load (see `BrowserTab.load(byPerson:)`). Only a page in the Chromium service reads it
    /// (it ends a crash loop there); a WebKit or in-process page ignores it.
    @discardableResult
    func load(
        _ request: URLRequest, byPerson: Bool = false, authorized: (@MainActor () -> Bool)? = nil
    ) -> PageNavigation? {
        guard !closed, authorized?() ?? true else { return nil }
        leave()
        if let webKit {
            let navigation = navigation(for: webKit.load(request))
            navigation?.authorization = authorized
            return navigation
        }
        return chromium?.loadInHistory(request, byPerson: byPerson, authorized: authorized)
    }

    /// Chromium has no read-access parameter: `ChromiumFileScope` holds a `file:` page to the same scope, frame by frame.
    @discardableResult
    func loadFileURL(_ url: URL, allowingReadAccessTo directory: URL) -> PageNavigation? {
        guard !closed else { return nil }
        leave()
        if let webKit {
            return navigation(for: webKit.loadFileURL(url, allowingReadAccessTo: directory))
        }
        return chromium?.load(URLRequest(url: url))
    }

    @discardableResult
    func loadHTMLString(_ html: String, baseURL: URL?) -> PageNavigation? {
        guard !closed else { return nil }
        leave()
        if let webKit {
            return navigation(for: webKit.loadHTMLString(html, baseURL: baseURL))
        }
        return chromium?.loadHTML(html, baseURL: baseURL)
    }

    @discardableResult
    func reload(byPerson: Bool = false) -> PageNavigation? {
        leave()
        if let webKit {
            return navigation(for: webKit.reload())
        }
        return chromium?.reloadInHistory(byPerson: byPerson)
    }

    @discardableResult
    func reloadFromOrigin(byPerson: Bool = false) -> PageNavigation? {
        leave()
        if let webKit {
            return navigation(for: webKit.reloadFromOrigin())
        }
        return chromium?.reloadInHistory(ignoreCache: true, byPerson: byPerson)
    }

    @discardableResult
    func goBack() -> PageNavigation? {
        leave()
        if let webKit {
            return navigation(for: webKit.goBack())
        }
        return chromium?.goBackInHistory()
    }

    @discardableResult
    func goForward() -> PageNavigation? {
        leave()
        if let webKit {
            return navigation(for: webKit.goForward())
        }
        return chromium?.goForwardInHistory()
    }

    @discardableResult
    func go(to item: PageHistoryItem) -> PageNavigation? {
        leave()
        if let webKit, let native = item.webKit {
            return navigation(for: webKit.go(to: native))
        }
        return chromium?.goInHistory(to: item)
    }

    func stopLoading() {
        webKit?.stopLoading()
        chromium?.stopLoading()
    }

    var pageZoom: CGFloat {
        get { webKit?.pageZoom ?? chromium?.pageZoom ?? 1 }
        set {
            webKit?.pageZoom = newValue
            chromium?.pageZoom = newValue
            if developmentViewport != nil {
                (superview as? WebViewContainer)?.layoutPage()
            }
        }
    }

    var magnification: CGFloat {
        get { webKit?.magnification ?? 1 }
        set {
            if let webKit {
                webKit.magnification = newValue
            } else {
                pageZoom = newValue * pageZoom
            }
        }
    }

    var backForwardList: PageHistoryList {
        guard let webKit else { return chromium?.history ?? PageHistoryList() }
        return PageHistoryList(
            backList: webKit.backForwardList.backList.map(PageHistoryItem.init(webKit:)),
            forwardList: webKit.backForwardList.forwardList.map(PageHistoryItem.init(webKit:)),
            currentItem: webKit.backForwardList.currentItem.map(PageHistoryItem.init(webKit:)))
    }

    private struct SavedState: Codable {
        let engine: BrowserEngine
        let webKit: Data?
        var chromium: ChromiumHistoryRecord.Saved?
        var keepsWebKitSignIn: Bool?
    }

    static func webKitHistory(in data: Data) -> (data: Data, keepsSignIn: Bool)? {
        guard let saved = try? JSONDecoder().decode(SavedState.self, from: data) else {
            // Older sessions contain WebKit's untagged native state.
            return (data, false)
        }
        guard saved.engine == .webKit, let native = saved.webKit else { return nil }
        return (native, saved.keepsWebKitSignIn == true)
    }

    func savedInteractionState(keepingWebKitSignIn: Bool) -> Data? {
        if let chromium {
            return chromium.savedHistory().flatMap { try? JSONEncoder().encode(SavedState(engine: .chromium, webKit: nil, chromium: $0)) }
        }
        guard let data = webKit?.interactionState as? Data else { return nil }
        return try? JSONEncoder().encode(SavedState(engine: .webKit, webKit: data, keepsWebKitSignIn: keepingWebKitSignIn ? true : nil))
    }

    /// WebKit silently ignores unusable state. An accepted restore sets the current item or starts a provisional load.
    @discardableResult
    func restoreWebKitHistory(_ data: Data) -> Bool {
        guard let webKit else { return false }
        let previous = webKit.backForwardList.currentItem
        let wasLoading = webKit.isLoading
        webKit.interactionState = data
        let restored = webKit.backForwardList.currentItem
        return (restored != nil && restored !== previous) || (!wasLoading && webKit.isLoading)
    }

    /// Gives a Chromium page the Back and Forward entries of a saved Chromium state, before the caller loads the tab's address. Any
    /// other state, or another engine's page, is left alone.
    func seedHistory(from data: Data) {
        guard let chromium, let history = Self.chromiumHistory(in: data) else { return }
        chromium.seedHistory(history)
    }

    /// The Back and Forward entries of a saved Chromium state; nil for any other state.
    static func chromiumHistory(in data: Data) -> ChromiumHistoryRecord.Saved? {
        guard let saved = try? JSONDecoder().decode(SavedState.self, from: data), saved.engine == .chromium else { return nil }
        return saved.chromium
    }

    func evaluateJavaScript(_ script: String, completionHandler: (@MainActor (Any?, Error?) -> Void)? = nil) {
        Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await evaluateJavaScript(script)
                completionHandler?(result, nil)
            } catch { completionHandler?(nil, error) }
        }
    }

    func evaluateJavaScript(_ script: String) async throws -> Any {
        try await evaluateJavaScript(script, in: nil, contentWorld: .page)
    }

    /// Script round trips made through this page, counted so a test can show that a wait asks the page once instead of polling.
    private(set) var evaluations = 0
    var webKitFrameRevision: UInt64 = 0
    private(set) var asyncCalls = 0

    /// Without a user gesture on either engine (`WKWebView.evaluate`; CDP `userGesture: false`); `userGesture` replays a
    /// person's own action.
    func evaluateJavaScript(
        _ script: String, in frame: BrowserFrame?, contentWorld: WKContentWorld, userGesture: Bool = false
    ) async throws -> Any {
        evaluations += 1
        guard !closed else { throw ChromiumError.closed }
        if let webKit {
            if let frame, frame.webKit == nil {
                throw ChromiumError.staleFrame
            }
            var result: Result<Any, Error>!
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                do {
                    try Task.checkCancellation()
                    guard PageAutomationGuard.allowsExecution else { throw ChromiumError.staleFrame }
                    if let selected = PageDriver.selectedFrame {
                        guard let frame, selected.frame === frame,
                              PageFrameRegistry.shared.isCurrent(selected.frame, in: self) else {
                            throw ChromiumError.staleFrame
                        }
                    }
                    webKit.evaluate(script, asFunction: false, userGesture: userGesture, in: frame?.webKit, in: contentWorld, completionHandler: {
                        result = $0
                        continuation.resume()
                    })
                } catch {
                    result = .failure(error)
                    continuation.resume()
                }
            }
            return try result.get()
        }
        guard let chromium else { throw ChromiumError.closed }
        try await chromium.ensureReady()
        return try await chromium.devTools.evaluate(script, in: frame, world: contentWorld, userGesture: userGesture)
    }

    func callAsyncJavaScript(
        _ body: String, arguments: [String: Any] = [:], in frame: BrowserFrame?, contentWorld: WKContentWorld,
        userGesture: Bool = false
    ) async throws -> Any {
        asyncCalls += 1
        guard !closed else { throw ChromiumError.closed }
        if let webKit {
            if let frame, frame.webKit == nil {
                throw ChromiumError.staleFrame
            }
            var result: Result<Any, Error>!
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                do {
                    try Task.checkCancellation()
                    guard PageAutomationGuard.allowsExecution else { throw ChromiumError.staleFrame }
                    if let selected = PageDriver.selectedFrame {
                        guard let frame, selected.frame === frame,
                              PageFrameRegistry.shared.isCurrent(selected.frame, in: self) else {
                            throw ChromiumError.staleFrame
                        }
                    }
                    webKit.evaluate(body, asFunction: true, arguments: arguments, userGesture: userGesture,
                                    in: frame?.webKit, in: contentWorld, completionHandler: {
                        result = $0
                        continuation.resume()
                    })
                } catch {
                    result = .failure(error)
                    continuation.resume()
                }
            }
            return try result.get()
        }
        guard let chromium else { throw ChromiumError.closed }
        try await chromium.ensureReady()
        return try await chromium.devTools.callAsync(
            body, arguments: arguments, in: frame, world: contentWorld, userGesture: userGesture)
    }

    /// `fastEncoding` is for Chromium's PNG encoder only (`ChromiumPage.capture`); WebKit's snapshot has no such choice.
    func capture(
        rect: CGRect? = nil, width: CGFloat? = nil, afterScreenUpdates: Bool = false, fastEncoding: Bool = false
    ) async throws -> NSImage {
        guard !closed else { throw ChromiumError.closed }
        if let webKit {
            let configuration = WKSnapshotConfiguration()
            if let rect {
                configuration.rect = rect
            }
            configuration.snapshotWidth = width.map { NSNumber(value: Double($0)) }
            configuration.afterScreenUpdates = afterScreenUpdates
            return try await withCheckedThrowingContinuation { continuation in
                webKit.takeSnapshot(with: configuration) { image, error in
                    if let image {
                        continuation.resume(returning: image)
                    } else {
                        continuation.resume(
                            throwing: error ?? ChromiumError.unavailable(
                                String(localized: "The page image is unavailable.")
                            )
                        )
                    }
                }
            }
        }
        guard let chromium else { throw ChromiumError.closed }
        return try await chromium.capture(rect: rect, width: width, fastEncoding: fastEncoding)
    }

    func insertText(_ text: String) async throws {
        guard !closed else { throw ChromiumError.closed }
        if let webKit {
            webKit.insertText(text)
        } else {
            try await chromium?.insertText(text)
        }
    }

    /// True when `responder` is this page's engine view or one of its descendants.
    func ownsResponder(_ responder: NSResponder?) -> Bool {
        guard let webKit else { return chromium?.ownsResponder(responder) == true }
        return responder === webKit || (responder as? NSView)?.isDescendant(of: webKit) == true
    }

    /// True only when the engine's own responder held keyboard focus and was invoked. A key for a page that is not the
    /// first responder is dropped, never reported as delivered.
    func sendKeyEvent(_ event: NSEvent) -> Bool {
        markAutomatedInput()
        if webKit != nil {
            guard let responder = window?.firstResponder, ownsResponder(responder) else { return false }
            if event.type == .keyUp {
                responder.keyUp(with: event)
            } else {
                responder.keyDown(with: event)
            }
            return true
        }
        return chromium?.sendKeyEvent(event) ?? false
    }

    func callAsyncJavaScript(
        _ body: String,
        in frame: BrowserFrame?,
        contentWorld: WKContentWorld,
        prepareArguments: @escaping @MainActor @Sendable () throws -> [String: Any],
        dispatchCheck: @escaping @MainActor @Sendable () throws -> Void = {}
    ) async throws -> Any {
        guard !closed else { throw ChromiumError.closed }
        if let webKit {
            if let frame, frame.webKit == nil {
                throw ChromiumError.staleFrame
            }
            guard PageAutomationGuard.allowsExecution else { throw ChromiumError.staleFrame }
            if let selected = PageDriver.selectedFrame {
                guard let frame, selected.frame === frame,
                      PageFrameRegistry.shared.isCurrent(selected.frame, in: self) else {
                    throw ChromiumError.staleFrame
                }
            }
            let arguments = try prepareArguments()
            try dispatchCheck()
            var result: Result<Any, Error>!
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                webKit.evaluate(body, asFunction: true, arguments: arguments, in: frame?.webKit, in: contentWorld, completionHandler: {
                    result = $0
                    continuation.resume()
                })
            }
            return try result.get()
        }
        guard let chromium else { throw ChromiumError.closed }
        try await chromium.ensureReady()
        return try await chromium.devTools.callAsync(
            body, in: frame, world: contentWorld,
            prepareArguments: prepareArguments, dispatchCheck: dispatchCheck
        )
    }

    func validateCredentialContext(_ context: WebAuthnContext) async throws {
        guard context.belongs(to: self) else { throw WebAuthnContextError.staleFrame }
        guard !isClosed else { throw WebAuthnContextError.closedPage }
        guard !isPrivate else { throw WebAuthnContextError.privateProfile }
        guard context.credentialGeneration == credentialGeneration,
              context.profileID == profileID, context.vaultScope == vaultScope, !context.isPrivate,
              context.frame.documentID == context.frameDocumentID,
              context.frame.securityOrigin == context.originEvidence,
              context.frame.hasTrustedSecurityOrigin else {
            throw WebAuthnContextError.staleFrame
        }
        let origin = try Self.credentialOrigin(context.frame.securityOrigin)
        guard origin.serialized == context.origin else { throw WebAuthnContextError.untrustedOrigin }
        if let chromium {
            let chain = try await chromium.devTools.frameChain(for: context.frame)
            guard let topFrame = chain.last, topFrame.isMainFrame,
                  chain.first?.documentID == context.frameDocumentID else {
                throw WebAuthnContextError.staleFrame
            }
            let top = try Self.credentialOrigin(topFrame.securityOrigin)
            let crossOrigin = try chain.contains { candidate in
                try Self.credentialOrigin(candidate.securityOrigin).serialized != origin.serialized
            }
            guard crossOrigin == context.crossOrigin,
                  (crossOrigin ? top.serialized : nil) == context.topOrigin,
                  let executionContextID = context.executionContextID else {
                throw WebAuthnContextError.staleFrame
            }
            guard try await chromium.devTools.permissionsPolicyAllows(
                frame: context.frame, feature: context.policyFeature
            ) else { throw WebAuthnContextError.policyDenied }
            let currentContextID = try await chromium.devTools.executionContextIdentity(
                for: context.frame, world: PageAutomationGuard.world
            )
            guard currentContextID == executionContextID else { throw WebAuthnContextError.staleFrame }
        } else {
            guard let top = webKitPolicyFrame(for: context), await PageFrameRegistry.shared.isLive(context.frame, in: self) else {
                throw WebAuthnContextError.staleFrame
            }
            guard PageFrameRegistry.shared.mainFramePolicyAllows(
                top, feature: context.policyFeature, in: self
            ) == true else { throw WebAuthnContextError.policyDenied }
        }
        guard !isClosed, credentialGeneration == context.credentialGeneration, context.vaultScope == vaultScope else {
            throw WebAuthnContextError.staleFrame
        }
    }

    func validateCredentialContextForDispatch(_ context: WebAuthnContext) throws {
        guard context.belongs(to: self), !isClosed else { throw WebAuthnContextError.closedPage }
        guard !isPrivate,
              credentialGeneration == context.credentialGeneration,
              context.profileID == profileID, context.vaultScope == vaultScope, !context.isPrivate,
              context.frame.documentID == context.frameDocumentID,
              context.frame.securityOrigin == context.originEvidence,
              context.frame.hasTrustedSecurityOrigin else {
            throw WebAuthnContextError.staleFrame
        }
        let origin = try Self.credentialOrigin(context.frame.securityOrigin)
        guard origin.serialized == context.origin else { throw WebAuthnContextError.untrustedOrigin }
        if let chromium {
            guard let executionContextID = context.executionContextID,
                  chromium.devTools.isCurrentCredentialContext(
                    frame: context.frame, executionContextID: executionContextID
                  ) else { throw WebAuthnContextError.staleFrame }
        } else {
            guard let top = webKitPolicyFrame(for: context) else { throw WebAuthnContextError.staleFrame }
            guard PageFrameRegistry.shared.mainFramePolicyAllows(
                top, feature: context.policyFeature, in: self
            ) == true else { throw WebAuthnContextError.policyDenied }
        }
    }

    static func credentialOrigin(_ origin: BrowserSecurityOrigin) throws -> (url: URL, serialized: String) {
        guard let scheme = ["https", "http"].first(where: { $0 == origin.protocol }),
              let host = RelyingPartyPolicy.canonicalDomain(origin.host),
              scheme == "https" || (scheme == "http" && host == "localhost"),
              (0...65_535).contains(origin.port) else {
            throw WebAuthnContextError.insecureOrigin
        }
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        let standardPort = scheme == "https" ? 443 : 80
        if origin.port != 0, origin.port != standardPort {
            components.port = origin.port
        }
        guard let url = components.url else { throw WebAuthnContextError.untrustedOrigin }
        let serialized = url.absoluteString.hasSuffix("/")
            ? String(url.absoluteString.dropLast())
            : url.absoluteString
        return (url, serialized)
    }

    private final class MessageAdapter: NSObject, WKScriptMessageHandler {
        let world: WKContentWorld
        init(world: WKContentWorld) {
            self.world = world
        }
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let native = message.webView, let page = BrowserPage.from(native), !page.closed else { return }
            let key = BrowserPage.handlerKey(name: message.name, world: world)
            page.handlers[key]?(BrowserScriptMessage(page: page, body: message.body,
                frameInfo: BrowserFrame(webKit: message.frameInfo), name: message.name))
        }
    }

    private static func handlerKey(name: String, world: WKContentWorld) -> String {
        let realm = world === WKContentWorld.page ? "page" : "isolated:\(world.name ?? "defaultClient")"
        return realm + ":" + name
    }

    private static let bridgeSource = """
        (() => {
          if (Object.prototype.hasOwnProperty.call(globalThis, '__wsurfSend')) return;
          Object.defineProperty(globalThis, '__wsurfSend', { value: (name, body) => {
            const handler = window.webkit?.messageHandlers?.[name];
            if (!handler) throw new Error('WSurf message handler unavailable');
            handler.postMessage(body);
          }});
        })();
        """

    /// What WebKit stores for `source`: an isolated world's script starts with the `__wsurfSend` relay. A page-world script
    /// never does; one that needs native registers a handler (`addScriptMessageHandler`), which adds the relay on purpose.
    private static func stored(_ source: String, in world: WKContentWorld) -> String {
        world === WKContentWorld.page ? source : bridgeSource + "\n" + source
    }

    static func installBridge(in controller: WKUserContentController, world: WKContentWorld) {
        guard !controller.userScripts.contains(where: {
            ($0.source == bridgeSource || $0.source.hasPrefix(bridgeSource + "\n")) &&
            Self.scriptWorlds.object(forKey: $0) === world
        }) else { return }
        let userScript = WKUserScript(source: bridgeSource, injectionTime: .atDocumentStart,
            forMainFrameOnly: false, in: world)
        Self.scriptWorlds.setObject(world, forKey: userScript)
        controller.addUserScript(userScript)
    }

    func installScript(_ source: String, in world: WKContentWorld, injectionTime: WKUserScriptInjectionTime, forMainFrameOnly: Bool) {
        if let webKit {
            let controller = webKit.configuration.userContentController
            let source = Self.stored(source, in: world)
            guard !controller.userScripts.contains(where: {
                $0.source == source && Self.scriptWorlds.object(forKey: $0) === world &&
                $0.injectionTime == injectionTime && $0.isForMainFrameOnly == forMainFrameOnly
            }) else { return }
            let userScript = WKUserScript(source: source, injectionTime: injectionTime,
                forMainFrameOnly: forMainFrameOnly, in: world)
            Self.scriptWorlds.setObject(world, forKey: userScript)
            controller.addUserScript(userScript)
        } else {
            chromium?.devTools.installScript(source, in: world, injectionTime: injectionTime, forMainFrameOnly: forMainFrameOnly)
        }
    }
    func replaceScript(_ old: String, with new: String, in world: WKContentWorld) async throws {
        guard !closed else { throw ChromiumError.closed }
        if let webKit {
            let controller = webKit.configuration.userContentController
            var scripts = controller.userScripts
            let oldSource = Self.stored(old, in: world)
            let newSource = Self.stored(new, in: world)
            guard let index = scripts.firstIndex(where: {
                $0.source == oldSource && Self.scriptWorlds.object(forKey: $0) === world
            }) else {
                guard scripts.contains(where: {
                    $0.source == newSource && Self.scriptWorlds.object(forKey: $0) === world
                }) else { throw ChromiumError.staleFrame }
                return
            }
            let previous = scripts[index]
            let replacement = WKUserScript(
                source: newSource,
                injectionTime: previous.injectionTime,
                forMainFrameOnly: previous.isForMainFrameOnly,
                in: world
            )
            Self.scriptWorlds.setObject(world, forKey: replacement)
            // Mutate before clearing the controller so bridged storage is copied while its elements still exist.
            scripts[index] = replacement
            controller.removeAllUserScripts()
            for script in scripts {
                controller.addUserScript(script)
            }
        } else if let chromium {
            try await chromium.devTools.replaceScript(old, with: new, in: world)
        } else {
            throw ChromiumError.closed
        }
    }

    /// Removes a script `installScript` added to this page's own WebKit content controller; later documents no longer run it.
    /// Documents that already ran it keep what it did. Uses the retained-array mutation `replaceScript` does, so the scripts
    /// that stay are re-added from the same objects.
    func removeScript(_ source: String, in world: WKContentWorld) {
        guard let controller = webKit?.configuration.userContentController else { return }
        let source = Self.stored(source, in: world)
        var scripts = controller.userScripts
        guard let index = scripts.firstIndex(where: { $0.source == source && Self.scriptWorlds.object(forKey: $0) === world }) else { return }
        scripts.remove(at: index)
        controller.removeAllUserScripts()
        for script in scripts {
            controller.addUserScript(script)
        }
    }

    /// `bridge: false` registers the handler without installing the page-callable `__wsurfSend` relay for that world.
    func addScriptMessageHandler(name: String, in world: WKContentWorld, bridge: Bool = true, handler: @escaping (BrowserScriptMessage) -> Void) {
        handlers[Self.handlerKey(name: name, world: world)] = handler
        if let webKit {
            let controller = webKit.configuration.userContentController
            if bridge {
                Self.installBridge(in: controller, world: world)
            }
            controller.removeScriptMessageHandler(forName: name, contentWorld: world)
            // Opener-created views can share a controller; route by the emitting native view, not the last installed tab.
            controller.add(MessageAdapter(world: world), contentWorld: world, name: name)
        } else {
            chromium?.devTools.addScriptMessageHandler(name: name, in: world, handler: handler)
        }
    }

    func removeScriptMessageHandler(name: String, in world: WKContentWorld) {
        handlers[Self.handlerKey(name: name, world: world)] = nil
        chromium?.devTools.removeScriptMessageHandler(name: name, in: world)
    }
}

extension WKWebView {
    private static let evaluation = NSSelectorFromString(
        "_evaluateJavaScript:asAsyncFunction:withSourceURL:withArguments:forceUserGesture:inFrame:inWorld:completionHandler:"
    )

    /// Runs `source` (an async function body when `asFunction`) without the user gesture WebKit's public script calls grant:
    /// with it, a page WSurf merely reads or answers could open pop-ups, start sound and pass `navigator.userActivation` as
    /// if the person had acted. `userGesture` is only for replaying a person's own action. Uses WebKit's evaluation entry
    /// point (internal, guarded); a WebKit without it keeps the public calls, gesture and all.
    func evaluate(
        _ source: String, asFunction: Bool, arguments: [String: Any] = [:], userGesture: Bool = false,
        in frame: WKFrameInfo?, in world: WKContentWorld,
        completionHandler: @escaping @MainActor (Result<Any, Error>) -> Void
    ) {
        typealias Evaluate = @convention(c) (
            AnyObject, Selector, NSString, ObjCBool, NSURL?, NSDictionary?, ObjCBool, WKFrameInfo?, WKContentWorld,
            @escaping @convention(block) (Any?, Error?) -> Void
        ) -> Void
        guard !userGesture, responds(to: Self.evaluation) else {
            if asFunction {
                callAsyncJavaScript(source, arguments: arguments, in: frame, in: world, completionHandler: completionHandler)
            } else {
                evaluateJavaScript(source, in: frame, in: world, completionHandler: completionHandler)
            }
            return
        }
        unsafeBitCast(method(for: Self.evaluation), to: Evaluate.self)(
            self, Self.evaluation, source as NSString, ObjCBool(asFunction), nil,
            asFunction ? arguments as NSDictionary : nil, false, frame, world
        ) { value, error in
            MainActor.assumeIsolated { completionHandler(error.map { .failure($0) } ?? .success(value as Any)) }
        }
    }

    func evaluate(
        _ source: String, asFunction: Bool, arguments: [String: Any] = [:], in frame: WKFrameInfo?, in world: WKContentWorld
    ) async throws -> Any {
        var result: Result<Any, Error>!
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            evaluate(source, asFunction: asFunction, arguments: arguments, in: frame, in: world) {
                result = $0
                continuation.resume()
            }
        }
        return try result.get()
    }
}
