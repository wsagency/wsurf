// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import AppKit
import Foundation
import WebKit

extension BrowserPage {
    func observeNativeAudio(_ view: WKWebView) {
        guard view.responds(to: Self.playingAudioSelector) else { return }
        nativeAudioObserver = NativeAudioObserver(target: view, keyPath: Self.playingAudioKey) { [weak self] playing in
            self?.handleNativeAudioChanged(playing)
        }
    }

    func handleNativeAudioChanged(_ playing: Bool) {
        guard !closed, isNativeAudioPlaying != playing else { return }
        isNativeAudioPlaying = playing
        onNativeAudioChanged?(playing)
    }

    func stopObservingNativeAudio() {
        nativeAudioObserver?.stop()
        nativeAudioObserver = nil
        onNativeAudioChanged = nil
        isNativeAudioPlaying = false
    }

    private func silenceWebKitMedia(_ view: WKWebView) {
        view.closeAllMediaPresentations(completionHandler: nil)
        view.setAllMediaPlaybackSuspended(true, completionHandler: nil)
        view.pauseAllMediaPlayback(completionHandler: nil)
    }

    /// Silences active playback immediately and prevents parking while a tab or Peek animates out.
    func silenceMediaForDismissal() {
        suppressesParking = true
        if let webKit {
            silenceWebKitMedia(webKit)
        }
        chromium?.setAudioMuted(true)
    }

    /// Runs idempotent synchronous teardown before async Chromium close completes so closed pages
    /// never continue playing audio or remain attached to WebKit/CEF controllers.
    func beginClose() {
        guard !closed else { return }
        closed = true
        suppressesParking = true
        invalidateCredentialContexts()
        AutofillSuggestions.shared.reset(in: self)
        PageFrameRegistry.shared.retire(self)
        stopLoading()
        handlers.removeAll()
        observations.removeAll()
        stopObservingNativeAudio()
        stopObservingInspector()
        if let webKit {
            webKit.navigationDelegate = nil
            webKit.uiDelegate = nil
            Self.owners.removeObject(forKey: webKit)
            silenceWebKitMedia(webKit)
            if webKit.responds(to: Self.closeSelector) {
                _ = webKit.perform(Self.closeSelector)
            } else {
                webKit.loadHTMLString("", baseURL: nil)
            }
        }
        autoreleasepool {
            chromium?.beginClose()
            removeFromSuperview()
        }
    }

    func close() async {
        beginClose()
        await chromium?.close()
    }

    func handleAddedInspectorSubview(_ subview: NSView) {
        guard let inspector = subview as? WKWebView, inspector !== webKit else { return }
        if observedInspectorView !== inspector {
            stopObservingInspector()
            observedInspectorView = inspector
            inspector.postsFrameChangedNotifications = true
            inspectorFrameObserver = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: inspector,
                queue: nil
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.normalizeDockedInspectorLayout()
                }
            }
            inspectorObscuredObserver = inspector.observe(\.obscuredContentInsets, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated {
                    self?.normalizeDockedInspectorLayout()
                }
            }
        }
        normalizeDockedInspectorLayout()
    }

    func handleRemovedInspectorSubview(_ subview: NSView) {
        guard subview === observedInspectorView else { return }
        stopObservingInspector()
    }

    func stopObservingInspector() {
        if let token = inspectorFrameObserver {
            NotificationCenter.default.removeObserver(token)
            inspectorFrameObserver = nil
        }
        inspectorObscuredObserver?.invalidate()
        inspectorObscuredObserver = nil
        observedInspectorView = nil
    }

    /// Keeps WebKit's docked Web Inspector flush with this page's top edge even when the hosting window
    /// uses `.fullSizeContentView` with a transparent unified toolbar (`window.contentLayoutRect`).
    func normalizeDockedInspectorLayout() {
        guard !closed, !isAdjustingInspectorLayout, let webKit else { return }
        guard let inspector = subviews.first(where: { $0 !== webKit && $0 is WKWebView }) as? WKWebView else {
            return
        }
        isAdjustingInspectorLayout = true
        defer { isAdjustingInspectorLayout = false }

        let isSideDocked = abs(webKit.frame.height - bounds.height) < 1 && webKit.frame.width < bounds.width - 1
        if isSideDocked {
            var frame = inspector.frame
            if abs(frame.minY) > 0.5 || abs(frame.height - bounds.height) > 0.5 {
                frame.origin.y = 0
                frame.size.height = bounds.height
                inspector.frame = frame
            }
        }
        let zero = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        if inspector.obscuredContentInsets.top != 0
            || inspector.obscuredContentInsets.bottom != 0
            || inspector.obscuredContentInsets.left != 0
            || inspector.obscuredContentInsets.right != 0 {
            inspector.obscuredContentInsets = zero
        }
    }
}

@MainActor
final class NativeAudioObserver: NSObject {
    // Kept strong until `stop()` so `removeObserver` always balances `addObserver` even if the page outlives the target.
    private var target: NSObject?
    private nonisolated let keyPath: String
    private var active = false
    private nonisolated let onChange: @MainActor @Sendable (Bool) -> Void

    init(target: NSObject, keyPath: String, onChange: @escaping @MainActor @Sendable (Bool) -> Void) {
        self.target = target
        self.keyPath = keyPath
        self.onChange = onChange
        super.init()
        active = true
        target.addObserver(self, forKeyPath: keyPath, options: [.initial, .new], context: nil)
    }

    func stop() {
        guard active else { return }
        active = false
        target?.removeObserver(self, forKeyPath: keyPath)
        target = nil
    }

    isolated deinit {
        stop()
    }

    // String-key KVO is required here because WebKit's `_isPlayingAudio` property has no public KeyPath.
    // swiftlint:disable:next block_based_kvo
    nonisolated override func observeValue(
        forKeyPath keyPath: String?,
        of object: Any?,
        change: [NSKeyValueChangeKey: Any]?,
        context: UnsafeMutableRawPointer?
    ) {
        guard keyPath == self.keyPath else {
            super.observeValue(forKeyPath: keyPath, of: object, change: change, context: context)
            return
        }
        let playing = (change?[.newKey] as? Bool)
            ?? (change?[.newKey] as? NSNumber)?.boolValue
            ?? false
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                guard self.active else { return }
                self.onChange(playing)
            }
        } else {
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.active else { return }
                    self.onChange(playing)
                }
            }
        }
    }
}
