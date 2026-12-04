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
        chromium?.beginClose()
        removeFromSuperview()
    }

    func close() async {
        beginClose()
        await chromium?.close()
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
