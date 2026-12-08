// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import AppKit
import QuartzCore
import SwiftUI
import Testing
import WebKit

@testable import WSurf

/// The full address on the Ask surface's row, which the toolbar, the Minimal bar and the micro window's bar all carry: the
/// line stops before the controls at the row's end, the controls keep their size, and hovering shows the whole address.
@MainActor
struct AskAddressLayoutTests {
    /// A local page, so Developer mode is on for it without a setting being written: the full address shows and its badge
    /// joins the row's controls. A long path and query make the line far wider than any row.
    private static let longAddress = "http://app.localhost:5173/" + String(repeating: "very-long-path/", count: 12)
        + "?q=" + String(repeating: "x", count: 80) + "#section"

    private struct Frames: Equatable {
        var address = CGRect.zero
        var controls = CGRect.zero
    }

    /// Lays the toolbar's row out at `width` for the page at `longAddress` and returns where the address line and the
    /// controls ended up, in the row's own space. `content` replaces what the row shows when it is not the model's own.
    private func layout(width: CGFloat, scheme: ColorScheme, content: AskRestingContent? = nil) throws -> Frames {
        let coordinator = AppCoordinator(browser: BrowserModel(database: .temporary()))
        defer { coordinator.closeWindow() }
        let tab = coordinator.browser.newTab()
        tab.urlString = Self.longAddress
        // A page playing sound adds its badge to the row's controls, as the window's Micro badge does in the app.
        tab.isPlayingAudio = true
        let model = AskSurfaceModel(placement: .toolbar, browser: coordinator.browser, coordinator: coordinator)
        let shown = try #require(content ?? model.restingContent)

        var frames = Frames()
        let row = AskSurfaceRow(
            model: model,
            sections: [],
            restingContent: shown,
            placeholder: "",
            accessibilityValue: "",
            security: .secure
        ) { part, frame in
            switch part {
            case .address:
                frames.address = frame
            case .controls:
                frames.controls = frame
            }
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: 60),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: AnyView(row.environment(\.colorScheme, scheme).frame(width: width)))
        window.contentView = host

        // The controls' width is measured, and the line is laid out again with it: wait for the frames to stop moving.
        var previous = frames
        var steady = 0
        for _ in 0..<60 where steady < 3 {
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
            steady = frames == previous && frames.controls.width > 0 ? steady + 1 : 0
            previous = frames
        }
        return frames
    }

    @Test(arguments: zip([CGFloat(480), 900], [ColorScheme.light, .dark]))
    func aLongFullAddressStopsBeforeTheControlsAtTheEndOfTheRow(width: CGFloat, scheme: ColorScheme) throws {
        let address = try #require(AddressText(URL(string: Self.longAddress)))
        let whole = NSHostingView(rootView: FullAddressLine(address: address, fontSize: AskSurface.Placement.toolbar.textSize))
            .fittingSize.width
        let frames = try layout(width: width, scheme: scheme)

        #expect(whole > width, "the address is wider than the row, so something has to be cut")
        #expect(frames.controls.width > 0 && frames.address.width > 0, "both were laid out: \(frames)")
        #expect(
            frames.address.maxX + AskSurface.Placement.toolbar.controlSpacing <= frames.controls.minX + 0.5,
            "the line ends at \(frames.address.maxX), the controls start at \(frames.controls.minX)"
        )
        #expect(frames.address.width > width / 3, "the line takes the room that is left: \(frames.address.width) of \(width)")
    }

    @Test func theControlsKeepTheirSizeWhateverTheLineSays() throws {
        let long = try layout(width: 480, scheme: .light)
        let name = try layout(width: 480, scheme: .light, content: .address("app.localhost"))

        #expect(long.controls.width > 0)
        #expect(abs(long.controls.width - name.controls.width) < 0.5, "\(long.controls) against \(name.controls)")
        #expect(abs(long.controls.maxX - name.controls.maxX) < 0.5, "they stay at the end of the row")
    }

    @Test func hoveringTheAddressShowsAllOfItThenTheEngine() throws {
        let address = try #require(AddressText(URL(string: Self.longAddress)))
        let full = AskRestingContent.address(address.host, scheme: address.scheme, rest: address.rest)

        #expect(full.tooltip(engine: nil) == Self.longAddress)
        #expect(full.tooltip(engine: .chromium) == Self.longAddress + "\n" + String(localized: BrowserEngine.chromium.label))
        #expect(AskRestingContent.address("app.localhost").tooltip(engine: .webKit) == String(localized: BrowserEngine.webKit.label))
        #expect(AskRestingContent.notice("Copied").tooltip(engine: nil).isEmpty)

        let row = try String(
            contentsOf: URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appending(path: "WSurf/UI/Ask/AskSurfaceRow.swift"),
            encoding: .utf8
        )
        #expect(row.contains(".help(Text(verbatim: restingContent?.tooltip(engine: model.addressEngine) ?? \"\"))"))

        let appearance = try String(
            contentsOf: URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appending(path: "WSurf/UI/Ask/AskSurfaceAppearance.swift"),
            encoding: .utf8
        )
        #expect(appearance.contains(".help(Text(verbatim: content.tooltip(engine: model.addressEngine)))"))
    }

    @Test(.boundedWebViews)
    func hoveringOverCenteredAddressTextResolvesTooltipWhenEngineBadgeIsShown() async throws {
        let coordinator = AppCoordinator(browser: BrowserModel(database: .temporary()))
        defer { coordinator.closeWindow() }
        let tab = coordinator.browser.newTab()
        tab.urlString = Self.longAddress
        let configuration = interactiveWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let page = BrowserPage(
            webKit: WKWebView(frame: NSRect(x: 0, y: 0, width: 200, height: 200), configuration: configuration),
            context: tab.context
        )
        tab.liveView = page

        var addressFrame = CGRect.zero
        var controlsFrame = CGRect.zero
        let model = AskSurfaceModel(placement: .toolbar, browser: coordinator.browser, coordinator: coordinator)
        var capturedTooltip = ""
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 60),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        do {
            let shown = try #require(model.restingContent)
            let expectedTooltip = shown.tooltip(engine: model.addressEngine)
            #expect(model.addressEngine == .webKit)
            #expect(expectedTooltip == Self.longAddress + "\n" + String(localized: BrowserEngine.webKit.label))
            capturedTooltip = expectedTooltip

            let row = AskSurfaceRow(
                model: model,
                sections: [],
                restingContent: shown,
                placeholder: "",
                accessibilityValue: "",
                security: .secure
            ) { part, frame in
                switch part {
                case .address:
                    addressFrame = frame
                case .controls:
                    controlsFrame = frame
                }
            }
            let host = NSHostingView(
                rootView: AnyView(
                    row.environment(\.colorScheme, .light)
                        .frame(width: 480, height: 60, alignment: .top)
                )
            )
            window.contentView = host

            var previousAddress = addressFrame
            var steady = 0
            for _ in 0..<60 where steady < 3 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
                steady = addressFrame == previousAddress && addressFrame.width > 0 && controlsFrame.width > 0 ? steady + 1 : 0
                previousAddress = addressFrame
            }

            #expect(addressFrame.width > 0)
            let tips = try #require(collectDynamicToolTips(in: host, across: addressFrame))
            #expect(tips.contains(capturedTooltip), "expected URL tooltip in \(tips)")
        } catch {
            tab.liveView = nil
            await page.close()
            throw error
        }
        tab.liveView = nil
        await page.close()
    }

    @Test func animatingLoadingIndicatorCausesZeroHostingViewLayoutsAndIgnoresHitTesting() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 34),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let host = LayoutCountingHostingView(
            rootView: AddressLoadingIndicator(progress: 0.4, isLoading: true, isSuppressed: false)
                .frame(width: 400, height: 34)
        )
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        host.layoutCount = 0

        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.35))
        #expect(host.layoutCount == 0)

        let expectedScale = max(1, window.backingScaleFactor)
        let layerViews = allViews(in: host).compactMap { $0 as? AddressLoadingLayerView }
        #expect(layerViews.count == 1)
        if let layerView = layerViews.first {
            #expect(layerView.hitTest(NSPoint(x: layerView.bounds.midX, y: layerView.bounds.midY)) == nil)
            if let rootLayer = layerView.layer {
                for layer in allSublayers(of: rootLayer) {
                    #expect(layer.contentsScale == expectedScale)
                }
            }
        }
        #expect(AddressLoadingLayerView().hitTest(.zero) == nil)
    }

    @Test func spinnerCausesZeroHostingViewLayoutsAndIgnoresHitTesting() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 40, height: 40),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let host = LayoutCountingHostingView(rootView: Spinner(size: 13).frame(width: 24, height: 24))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        host.layoutCount = 0

        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.35))
        #expect(host.layoutCount == 0)

        let spinnerView = SpinnerLayerView(size: 13, lineWidth: 1.6, reduceMotion: false)
        window.contentView = spinnerView
        spinnerView.layoutSubtreeIfNeeded()
        let expectedScale = max(1, window.backingScaleFactor)
        let shapeLayers = spinnerView.layer?.sublayers?.compactMap { $0 as? CAShapeLayer } ?? []
        #expect(shapeLayers.count == 2)
        for shapeLayer in shapeLayers {
            #expect(shapeLayer.contentsScale == expectedScale)
        }
        let arcLayer = try #require(shapeLayers.last)
        #expect(arcLayer.animation(forKey: "spin") != nil)
        #expect(arcLayer.animation(forKey: "breathe") == nil)

        spinnerView.update(size: 13, lineWidth: 1.6, reduceMotion: true)
        #expect(arcLayer.animation(forKey: "spin") == nil)
        #expect(arcLayer.animation(forKey: "breathe") != nil)

        #expect(SpinnerLayerView().hitTest(.zero) == nil)
        #expect(SpinnerLayerView(size: 13, lineWidth: 1.6, reduceMotion: true).hitTest(.zero) == nil)
    }

    private func allSublayers(of root: CALayer) -> [CALayer] {
        [root] + (root.sublayers ?? []).flatMap { allSublayers(of: $0) }
    }

    private func allViews(in root: NSView) -> [NSView] {
        [root] + root.subviews.flatMap { allViews(in: $0) }
    }

    private func collectDynamicToolTips(in host: NSView, across rect: CGRect) -> [String]? {
        let managerSelector = NSSelectorFromString("_dynamicToolTipManager")
        let querySelector = NSSelectorFromString("dynamicToolTipStringAtPoint:trackingRect:")
        guard host.responds(to: managerSelector),
              let manager = host.perform(managerSelector)?.takeUnretainedValue(),
              manager.responds(to: querySelector),
              let managerClass = object_getClass(manager),
              let implementation = class_getMethodImplementation(managerClass, querySelector) else { return nil }
        typealias ToolTipQuery = @convention(c) (AnyObject, Selector, NSPoint, UnsafeMutablePointer<NSRect>) -> NSString?
        let query = unsafeBitCast(implementation, to: ToolTipQuery.self)
        var results: [String] = []
        let startX = rect.minX + 8
        let endX = rect.maxX - 8
        if startX <= endX {
            for x in stride(from: startX, through: endX, by: 16) {
                var trackingRect = NSRect.zero
                if let tip = query(manager, querySelector, NSPoint(x: x, y: rect.midY), &trackingRect) {
                    results.append(tip as String)
                }
            }
        }
        return results
    }
}

private final class LayoutCountingHostingView<Content: View>: NSHostingView<Content> {
    var layoutCount = 0

    override func layout() {
        layoutCount += 1
        super.layout()
    }
}
