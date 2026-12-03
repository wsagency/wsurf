// SPDX-FileCopyrightText: 2026 Kavoye
// SPDX-License-Identifier: Apache-2.0 AND BUSL-1.1
// Modified for WSurf by wsagency in 2026; based on Linen by Kavoye.
// Linen portions: Apache-2.0; WSurf modifications: BUSL-1.1. See NOTICE.

import AppKit
import WebKit

final class TabWebView: WKWebView {
    private static let newWindowItems: [String: LocalizedStringResource] = [
        "WKMenuItemIdentifierOpenLinkInNewWindow": "Open Link in New Tab",
        "WKMenuItemIdentifierOpenImageInNewWindow": "Open Image in New Tab",
        "WKMenuItemIdentifierOpenFrameInNewWindow": "Open Frame in New Tab",
        "WKMenuItemIdentifierOpenMediaInNewWindow": "Open Video in New Tab",
    ]

    static let liveInstances = NSHashTable<TabWebView>.weakObjects()
    weak var profileContext: BrowserProfileContext?
    /// Set while WebKit hands a new popup view to its tab.
    var opensAsProvisionalDownloadPopup = false

    static var refreshHoverShield: (() -> Void)?

    private(set) var isHoverParked = false
    private var parkedHoverAreas: [NSTrackingArea] = []

    func setHoverParked(_ parked: Bool) {
        guard parked != isHoverParked else { return }
        isHoverParked = parked
        if parked {
            for area in trackingAreas where area.owner !== self {
                parkedHoverAreas.append(area)
                super.removeTrackingArea(area)
            }
            NSCursor.arrow.set()
        } else {
            for area in parkedHoverAreas {
                super.addTrackingArea(area)
            }
            parkedHoverAreas.removeAll()
        }
    }

    override func addTrackingArea(_ trackingArea: NSTrackingArea) {
        if isHoverParked, trackingArea.owner !== self {
            parkedHoverAreas.append(trackingArea)
            return
        }
        super.addTrackingArea(trackingArea)
    }

    override func removeTrackingArea(_ trackingArea: NSTrackingArea) {
        parkedHoverAreas.removeAll { $0 === trackingArea }
        super.removeTrackingArea(trackingArea)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        Self.liveInstances.add(self)
        Self.refreshHoverShield?()
    }

    var onContextDownload: ((WKDownload, URL?) -> Void)?
    var onOpenLinkInNewWindow: ((URL, Bool) -> Void)?
    var onPeekLink: ((URL) -> Void)?
    var onSummarizeLink: ((URL, CGPoint?) -> Void)?
    /// Download PDF: whether the tab shows a PDF it can save (`BrowserTab.shownPDF`), and what choosing the item does
    /// (`BrowserTab.savePDF`).
    var showsPDF: (() -> Bool)?
    var onSavePDF: (() -> Void)?
    private var pdfMenuObserver: NSObjectProtocol?
    /// Pick Credential…: whether the tab offers it now (`CredentialPicker.isOffered`), and what choosing it does.
    var canPickCredential: (() -> Bool)?
    /// Why it is not offered, for a menu that shows the item disabled; asked only while `canPickCredential` says no.
    var credentialRefusal: (() -> CredentialPicker.Refusal?)?
    var onPickCredential: ((CredentialPicker.Menu) -> Void)?
    var onGeneratePassword: ((CredentialPicker.Menu) -> Void)?
    private var pickCredentialMenu: CredentialPicker.Menu?
    /// The page's own hit test found the right-click on a `readonly` or disabled input or textarea. WebKit's menu is as editable
    /// for those as for a writable field (it has Paste), Chromium's is not, so Pick Credential… is left out of it here. Unknown
    /// (false) until the hit test answers, and reset by every right-click.
    private var contextFieldLocked = false
    private weak var pickCredentialItem: NSMenuItem?
    /// Which right-click, or menu, an answer of the hit test belongs to: a reply from an earlier one is dropped.
    private var contextGeneration = 0

    var onZoomChanged: (() -> Void)?

    // MARK: - Zoom

    static let zoomRange: ClosedRange<CGFloat> = 0.5...3
    static let zoomStep: CGFloat = 0.1

    private var wheelZoomBank: CGFloat = 0

    private static func isFromTouchSurface(_ event: NSEvent) -> Bool {
        !event.phase.isEmpty || !event.momentumPhase.isEmpty
    }

    override func scrollWheel(with event: NSEvent) {
        guard event.modifierFlags.contains(.command), !Self.isFromTouchSurface(event) else {
            wheelZoomBank = 0
            super.scrollWheel(with: event)
            return
        }
        if event.hasPreciseScrollingDeltas {
            wheelZoomBank += event.scrollingDeltaY
            let threshold: CGFloat = 20
            while wheelZoomBank >= threshold {
                wheelZoomBank -= threshold
                stepZoom(Self.zoomStep)
            }
            while wheelZoomBank <= -threshold {
                wheelZoomBank += threshold
                stepZoom(-Self.zoomStep)
            }
        } else if event.scrollingDeltaY != 0 {
            stepZoom(event.scrollingDeltaY > 0 ? Self.zoomStep : -Self.zoomStep)
        }
    }

    override func magnify(with event: NSEvent) {
        super.magnify(with: event)
        guard event.phase == .ended || event.phase == .cancelled else { return }
        onZoomChanged?()
    }

    private func stepZoom(_ delta: CGFloat) {
        pageZoom = min(max(pageZoom + delta, Self.zoomRange.lowerBound), Self.zoomRange.upperBound)
        onZoomChanged?()
    }

    /// The image or video the page's own hit test found under the right-click.
    var contextImageURL: URL?
    private var contextLinkURL: URL?
    private var contextLinkAnchor: CGPoint?
    /// The link under the pointer as WebKit last reported it (`TabNavigationDelegate`), in any frame.
    var hoveredLinkURL: URL?
    /// The link a context menu was opened on. The page's own hit test (`rightMouseDown`) finds one in the document it runs in
    /// and none in a frame, which only WebKit's own hit test, behind the hover, can see into.
    private var linkAtContextMenu: URL? {
        contextLinkURL ?? hoveredLinkURL
    }

    /// WebKit does not call the window that follows a choice from its context menu (Open Link in New Tab and the like) the
    /// person's own: for `createWebViewWith` it is not user-initiated, as a script's pop-up is not, so the pop-up gate would
    /// refuse it. Choosing the item is the person's act, so the items that name the address they open are wrapped to record it:
    /// the choice and that address, which the one window WebKit then asks for must have (`takeNewWindowChoice(for:)`), so a
    /// page's own `window.open` in that moment is not the choice. Open Frame has no address to bind to and is not wrapped.
    private var wrappedNewWindowItems: [(item: NSMenuItem, target: AnyObject?, action: Selector?)] = []
    private var newWindowChoice: (url: URL, at: ContinuousClock.Instant)?
    /// How long WebKit may take, after the item's action, to ask for its window. The request is one message to the web process
    /// and back: 1 to 6 ms after the choice in a hosted run on a loaded Mac (`OpenInNewTabTests`), so this is about forty times that.
    /// A window that takes longer is refused like any pop-up, with its notice, which the person can allow.
    var newWindowChoiceLifetime = Duration.milliseconds(250)
    /// A menu that closes drops a choice older than this. A choice younger is its own menu's, made by the action that came
    /// first, and its window is still on its way.
    private static let choiceGraceAtClose = Duration.milliseconds(50)
    private static let choiceItems: Set<String> = [
        openLinkItem, "WKMenuItemIdentifierOpenImageInNewWindow", "WKMenuItemIdentifierOpenMediaInNewWindow",
    ]

    @objc private func chooseNewWindowItem(_ sender: NSMenuItem) {
        guard let wrapped = wrappedNewWindowItems.first(where: { $0.item === sender }), let action = wrapped.action else { return }
        let address = sender.identifier?.rawValue == Self.openLinkItem ? linkAtContextMenu : contextImageURL
        newWindowChoice = address.map { ($0, .now) }
        NSApp.sendAction(action, to: wrapped.target, from: sender)
    }

    /// Whether `url` is the window the person just chose from the menu, which WebKit asks for now. True once per choice, and only
    /// for the address that was chosen: another window is a page's own, and leaves the choice for the one that is the person's.
    func takeNewWindowChoice(for url: URL?) -> Bool {
        guard let choice = newWindowChoice else { return false }
        guard choice.at.duration(to: .now) < newWindowChoiceLifetime else {
            newWindowChoice = nil
            return false
        }
        guard let url, url.absoluteString == choice.url.absoluteString else { return false }
        newWindowChoice = nil
        return true
    }

    /// A choice nobody used goes when a menu closes, as it does when a menu opens.
    override func didCloseMenu(_ menu: NSMenu, with event: NSEvent?) {
        super.didCloseMenu(menu, with: event)
        // The next menu may open without a right-click (Control-click): it gets no answer from this one's hit test.
        contextGeneration += 1
        contextFieldLocked = false
        pickCredentialItem = nil
        if let choice = newWindowChoice, choice.at.duration(to: .now) > Self.choiceGraceAtClose {
            newWindowChoice = nil
        }
    }

    private static let reloadItem = "WKMenuItemIdentifierReload"
    private static let openLinkItem = "WKMenuItemIdentifierOpenLinkInNewWindow"

    private static let downloadItems: Set<String> = [
        "WKMenuItemIdentifierDownloadImage",
        "WKMenuItemIdentifierDownloadLinkedFile",
        "WKMenuItemIdentifierDownloadMedia",
    ]

    override func rightMouseDown(with event: NSEvent) {
        prepareContextMenu(with: event)
        super.rightMouseDown(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            prepareContextMenu(with: event)
        }
        super.mouseDown(with: event)
    }

    private func prepareContextMenu(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        let zoom = pageZoom == 0 ? 1 : pageZoom
        let x = local.x / zoom
        let y = (isFlipped ? local.y : bounds.height - local.y) / zoom

        contextImageURL = nil
        contextLinkURL = nil
        contextLinkAnchor = nil
        contextFieldLocked = false
        contextGeneration += 1
        let generation = contextGeneration
        evaluateJavaScript(Self.hitTest(x: x, y: y)) { [weak self] value, _ in
            guard let self, let json = value as? String,
                  let data = json.data(using: .utf8),
                  let found = try? JSONSerialization.jsonObject(with: data) as? [String: String]
            else { return }
            contextImageURL = found["image"].flatMap(URL.init(string:))
            contextLinkURL = found["link"].flatMap(URL.init(string:))
            contextLinkAnchor = found["linkBottom"]
                .flatMap { Double($0) }
                .map { CGPoint(x: local.x, y: $0 * zoom) }
            if generation == contextGeneration {
                contextFieldResolved(locked: found["locked"] == "1")
            }
        }

        awaitPDFMenu()
    }

    /// WebKit's PDF viewer pops its own menu up without asking the view (`willOpenMenu` never runs for it), so the menu is
    /// met as it begins to track: the first one to do so in the moment after a right-click on a PDF, and only when it is the
    /// viewer's (its items act through `contextMenuAction:`). Items added there are on screen when the menu is.
    private func awaitPDFMenu() {
        stopAwaitingPDFMenu()
        guard showsPDF?() == true, isDisplayingPDF else { return }
        pdfMenuObserver = NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main
        ) { [weak self] note in
            nonisolated(unsafe) let menu = note.object as? NSMenu
            MainActor.assumeIsolated {
                guard let self, let menu, Self.isPDFViewerMenu(menu) else { return }
                self.stopAwaitingPDFMenu()
                self.addPDFItems(to: menu)
            }
        }
        // The viewer's menu comes back from the web process within milliseconds; after this the click was not on the PDF.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.stopAwaitingPDFMenu() }
    }

    private func stopAwaitingPDFMenu() {
        if let pdfMenuObserver {
            NotificationCenter.default.removeObserver(pdfMenuObserver)
        }
        pdfMenuObserver = nil
    }

    private static let viewerAction = NSSelectorFromString("contextMenuAction:")

    static func isPDFViewerMenu(_ menu: NSMenu) -> Bool {
        menu.items.contains { $0.action == viewerAction }
    }

    /// Download PDF goes in the viewer's first group of items, which holds Open with Preview.
    func addPDFItems(to menu: NSMenu) {
        let item = NSMenuItem(title: String(localized: "Download PDF"), action: #selector(downloadPDF), keyEquivalent: "")
        item.target = self
        item.image = NSImage(systemSymbolName: "arrow.down.doc", accessibilityDescription: nil)
        menu.insertItem(item, at: menu.items.firstIndex(where: \.isSeparatorItem) ?? menu.items.count)
    }

    @objc private func downloadPDF() {
        onSavePDF?()
    }

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        wrappedNewWindowItems.removeAll()
        newWindowChoice = nil
        var reloadIndex: Int?
        var linkIndex: Int?
        for (index, item) in menu.items.enumerated() {
            guard let identifier = item.identifier?.rawValue else { continue }

            if identifier == Self.openLinkItem {
                linkIndex = index
            }

            if let title = Self.newWindowItems[identifier] {
                item.title = String(localized: title)
                if Self.choiceItems.contains(identifier) {
                    wrappedNewWindowItems.append((item, item.target, item.action))
                    item.target = self
                    item.action = #selector(chooseNewWindowItem(_:))
                }
            }

            if identifier == Self.reloadItem {
                item.title = String(localized: "Reload Page")
                reloadIndex = index
            }

            if Self.downloadItems.contains(identifier) {
                item.target = self
                item.action = #selector(startContextDownload(_:))
            }
        }

        var added = 0
        if let linkIndex {
            added = insert(linkItems(), into: menu, after: linkIndex)
        }
        if let reloadIndex {
            let shifted = linkIndex.map { $0 < reloadIndex ? added : 0 } ?? 0
            _ = insert(pageItems(), into: menu, after: reloadIndex + shifted)
        }
        if linkIndex != nil {
            TabContextMenu.sinkLinkTail(in: menu)
        }
        TabContextMenu.sinkInspect(in: menu)
        pickCredentialMenu = nil
        pickCredentialItem = nil
        let editable = TabContextMenu.isEditable(menu) && !contextFieldLocked
        var offered = false, refusal: CredentialPicker.Refusal?
        if editable {
            offered = canPickCredential?() == true
            refusal = offered ? nil : credentialRefusal?()
            if offered {
                pickCredentialItem = TabContextMenu.addPickCredential(
                    to: menu, target: self, action: #selector(pickCredential), generate: #selector(generatePassword)
                )
                pickCredentialMenu = CredentialPicker.Menu(opened: .now)
            } else if let refusal {
                pickCredentialItem = TabContextMenu.addPickCredential(
                    to: menu, target: self, action: #selector(pickCredential), generate: #selector(generatePassword), refusal: refusal
                )
            }
        }
        if let reason = AutofillDiagnostics.menuRefusal(editable: editable, offered: offered, refusal: refusal) {
            AutofillDiagnostics.refused(reason, by: self)
        }
    }

    /// The page's hit test answered for the latest right-click. Usually before the menu opens; if the menu is already open, the
    /// item comes out of it again (with the rule after it), so the menu is the same whichever came first.
    func contextFieldResolved(locked: Bool) {
        contextFieldLocked = locked
        guard locked, let item = pickCredentialItem, let menu = item.menu else { return }
        let index = menu.index(of: item)
        menu.removeItem(item)
        if menu.item(at: index)?.identifier == TabContextMenu.generatePasswordItem {
            menu.removeItem(at: index)
        }
        if index < menu.numberOfItems, menu.item(at: index)?.isSeparatorItem == true {
            menu.removeItem(at: index)
        }
        pickCredentialItem = nil
        pickCredentialMenu = nil
        AutofillDiagnostics.refused(.menuNotEditable, by: self)
    }

    @objc private func pickCredential() {
        guard let menu = pickCredentialMenu else { return }
        pickCredentialMenu = nil
        onPickCredential?(menu)
    }

    @objc private func generatePassword() {
        guard let menu = pickCredentialMenu else { return }
        pickCredentialMenu = nil
        onGeneratePassword?(menu)
    }

    @discardableResult
    private func insert(_ items: [NSMenuItem], into menu: NSMenu, after index: Int) -> Int {
        for (offset, item) in items.enumerated() {
            menu.insertItem(item, at: index + 1 + offset)
        }
        return items.count
    }

    private func linkItems() -> [NSMenuItem] {
        let peek = NSMenuItem(
            title: String(localized: "Open Link in Peek"),
            action: #selector(peekAtContextLink),
            keyEquivalent: ""
        )
        peek.target = self
        peek.image = NSImage(systemSymbolName: "rectangle.portrait.on.rectangle.portrait", accessibilityDescription: nil)

        let summary = NSMenuItem(
            title: String(localized: "Summarize Link"),
            action: #selector(summarizeContextLink),
            keyEquivalent: ""
        )
        summary.target = self
        summary.image = NSImage(systemSymbolName: "text.line.first.and.arrowtriangle.forward", accessibilityDescription: nil)
        return TabContextMenu.linkWindowItems(
            opensPrivately: profileContext?.profile.isPrivate == true,
            target: self, action: #selector(openContextLinkInNewWindow(_:))
        ) + [peek, summary]
    }

    @objc private func openContextLinkInNewWindow(_ sender: NSMenuItem) {
        guard let url = linkAtContextMenu else { return }
        onOpenLinkInNewWindow?(url, sender.tag == 1)
    }

    @objc private func peekAtContextLink() {
        guard let url = linkAtContextMenu else { return }
        onPeekLink?(url)
    }

    @objc private func summarizeContextLink() {
        guard let url = linkAtContextMenu else { return }
        onSummarizeLink?(url, contextLinkAnchor)
    }

    private func pageItems() -> [NSMenuItem] {
        let save = NSMenuItem(
            title: String(localized: "Save Page As…"),
            action: #selector(savePage),
            keyEquivalent: ""
        )
        save.target = self
        save.image = NSImage(systemSymbolName: "square.and.arrow.down", accessibilityDescription: nil)
        let printing = NSMenuItem(
            title: String(localized: "Print Page…"),
            action: #selector(printPage),
            keyEquivalent: ""
        )
        printing.target = self
        printing.image = NSImage(systemSymbolName: "printer", accessibilityDescription: nil)
        return [.separator(), save, printing]
    }

    @objc private func savePage() {
        guard let page = BrowserPage.from(self) else { return }
        PageSaving.begin(for: page)
    }

    @objc private func printPage() {
        guard let page = BrowserPage.from(self) else { return }
        PagePrinting.begin(for: page)
    }

    @objc private func startContextDownload(_ sender: NSMenuItem) {
        let isImage = sender.identifier?.rawValue == "WKMenuItemIdentifierDownloadImage"
        guard let url = isImage ? contextImageURL : (linkAtContextMenu ?? contextImageURL) else { return }
        startDownload(using: URLRequest(url: url)) { [weak self] download in
            self?.onContextDownload?(download, url)
        }
    }

    private static func hitTest(x: CGFloat, y: CGFloat) -> String {
        """
        (function () {
          var el = document.elementFromPoint(\(x), \(y));
          if (!el) { return ''; }
          var img = el.tagName === 'IMG' ? el : el.closest('img');
          var media = el.tagName === 'VIDEO' || el.tagName === 'AUDIO' ? el : el.closest('video, audio');
          var anchor = el.closest('a[href]');
          var box = anchor ? anchor.getBoundingClientRect() : null;
          var under = box ? Math.min(box.bottom, \(y) + 28) : 0;
          var locked = (el instanceof HTMLInputElement || el instanceof HTMLTextAreaElement) && (el.readOnly || el.matches(':disabled'));
          return JSON.stringify({
            locked: locked ? '1' : '',
            image: img ? (img.currentSrc || img.src || '') : (media ? (media.currentSrc || media.src || '') : ''),
            link: anchor ? anchor.href : '',
            linkBottom: box ? String(under) : ''
          });
        })();
        """
    }
}

@MainActor
final class WebViewPool {

    private let settings: BrowserSettings
    private let contentBlocker: ContentBlocker

    nonisolated static let warmUpHTML = """
        <!doctype html><html><head>
        <meta name="color-scheme" content="light dark">
        <style>html { background: Canvas; }</style>
        </head><body></body></html>
        """

    nonisolated static let safariUserAgent = makeSafariUserAgent()

    nonisolated static var safariApplicationName: String {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return "Version/\(os.majorVersion).\(os.minorVersion) Safari/605.1.15"
    }

    nonisolated static func makeSafariUserAgent(
        osVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> String {
        let version = "\(osVersion.majorVersion).\(osVersion.minorVersion)"
        return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 "
            + "(KHTML, like Gecko) Version/\(version) Safari/605.1.15"
    }

    private var idle: [WKWebView] = []
    private let targetCount = 2
    private var refillTask: Task<Void, Never>?
    private var refillNotBefore: ContinuousClock.Instant?

    var configurePage: ((BrowserPage) -> Void)?

    private var extensionController: WKWebExtensionController?
    private var extensionsPresent: () -> Bool = { true }

    let dataStore: WKWebsiteDataStore

    init(dataStore: WKWebsiteDataStore, settings: BrowserSettings, contentBlocker: ContentBlocker) {
        self.dataStore = dataStore
        self.settings = settings
        self.contentBlocker = contentBlocker
    }

    private static let configurationTemplate = WKWebViewConfiguration()

    static func makeConfiguration() -> WKWebViewConfiguration {
        guard let configuration = configurationTemplate.copy() as? WKWebViewConfiguration else {
            preconditionFailure("a WKWebViewConfiguration copy is a WKWebViewConfiguration")
        }
        configuration.preferences = WKPreferences()
        configuration.defaultWebpagePreferences = WKWebpagePreferences()
        configuration.userContentController = WKUserContentController()
        BrowserPage.installBridge(in: configuration.userContentController, world: PageAutomationGuard.world)
        PageFrameRegistry.install(in: configuration.userContentController)
        return configuration
    }

    /// `extensionsPresent` says whether any extension is switched on. Only then do pages get the extension page scripts
    /// (the `document.currentScript` fix and the external-connect relay), so a profile without extensions leaves the
    /// page world untouched.
    func installExtensionController(
        _ controller: WKWebExtensionController?, extensionsPresent: @escaping () -> Bool = { true }
    ) {
        extensionController = controller
        self.extensionsPresent = extensionsPresent
        idle.removeAll()
    }

    func warmUp() {
        while idle.count < targetCount {
            idle.append(makeWarmView())
        }
    }

    private func scheduleRefill() {
        guard refillTask == nil else { return }
        refillTask = Task { [weak self] in
            defer { self?.refillTask = nil }
            while self?.needsRefill == true {
                let delay = self?.refillNotBefore.map {
                    max(.milliseconds(320), ContinuousClock.now.duration(to: $0))
                } ?? .milliseconds(320)
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                self?.appendWarmView()
            }
        }
    }

    private var needsRefill: Bool {
        idle.count < targetCount
    }

    private func appendWarmView() {
        guard needsRefill else { return }
        idle.append(makeWarmView())
    }

    func discardIdle() {
        idle.removeAll()
        scheduleRefill()
    }

    func discardIdleForMemoryPressure() {
        refillTask?.cancel()
        refillTask = nil
        idle.removeAll()
        refillNotBefore = ContinuousClock.now + .seconds(15)
    }

    func makeView(configuration: WKWebViewConfiguration) -> WKWebView {
        let view = TabWebView(
            frame: NSRect(x: 0, y: 0, width: 800, height: 600),
            configuration: configuration
        )
        view.allowsBackForwardNavigationGestures = true
        view.allowsMagnification = true
        return view
    }

    func acquire() -> WKWebView {
        defer { scheduleRefill() }
        while let view = idle.popLast() {
            if view.configuration.websiteDataStore === dataStore {
                settings.apply(to: view)
                return view
            }
        }
        return makeWarmView()
    }

    func makeColdView(
        dataStore: WKWebsiteDataStore? = nil
    ) -> WKWebView {
        buildView(dataStore: dataStore)
    }

    static let warmsPooledViews = false

    private func makeWarmView() -> WKWebView {
        let view = buildView()
        guard Self.warmsPooledViews else { return view }
        view.loadHTMLString(Self.warmUpHTML, baseURL: nil)
        return view
    }

    private func buildView(
        dataStore: WKWebsiteDataStore? = nil
    ) -> WKWebView {
        let configuration = Self.makeConfiguration()
        configuration.websiteDataStore = dataStore ?? self.dataStore
        configuration.webExtensionController = extensionController
        settings.apply(to: configuration)
        MediaCenter.enablePictureInPicture(on: configuration.preferences)

        let contentController = configuration.userContentController

        contentBlocker.apply(to: contentController)
        // ponytail: decided when a view is made; tabs open (and two warm views) when the first extension is switched on
        // get the scripts once remade. Add them to live controllers if an extension needs them sooner.
        if extensionController != nil, extensionsPresent() {
            for source in [ExtensionPageAssets.script, ExtensionExternalConnect.pageScript] {
                contentController.addUserScript(WKUserScript(
                    source: source,
                    injectionTime: .atDocumentStart,
                    forMainFrameOnly: false
                ))
            }
        }

        configuration.setURLSchemeHandler(SystemPageSchemeHandler(), forURLScheme: SystemPages.scheme)

        let view = TabWebView(
            frame: NSRect(x: 0, y: 0, width: 800, height: 600),
            configuration: configuration
        )
        settings.apply(to: view)
        view.allowsBackForwardNavigationGestures = true
        view.allowsMagnification = true
        return view
    }
}
