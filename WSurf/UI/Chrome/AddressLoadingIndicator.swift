// SPDX-FileCopyrightText: 2026 Kavoye
// SPDX-License-Identifier: Apache-2.0 AND BUSL-1.1
// Modified for WSurf by wsagency in 2026; based on Linen by Kavoye.
// Linen portions: Apache-2.0; WSurf modifications: BUSL-1.1. See NOTICE.

import AppKit
import CoreImage
import QuartzCore
import SwiftUI

struct AddressLoadingIndicator: View {
    let progress: Double
    let isLoading: Bool
    let isSuppressed: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    private var input: AddressLoadingInput {
        AddressLoadingInput(progress: progress, isLoading: isLoading)
    }

    var body: some View {
        AddressLoadingLayerRepresentable(
            input: input,
            isSuppressed: isSuppressed,
            reduceMotion: reduceMotion,
            accentColor: NSColor(Theme.systemAccent),
            colorScheme: colorScheme,
            colorSchemeContrast: colorSchemeContrast
        )
        .opacity(isSuppressed ? 0 : 1)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct AddressLoadingInput: Equatable {
    let progress: Double
    let isLoading: Bool

    init(progress: Double, isLoading: Bool) {
        self.progress = progress.isFinite ? min(max(progress, 0), 1) : 0
        self.isLoading = isLoading
    }
}

struct AddressLoadingAnimation {
    static let advanceSpeed = 1.2
    static let fadeDuration = 0.32
    private static let slowdownStart = 0.88
    private static let tailLength = 0.10
    private static let cruiseSpeed = 0.32
    private static let speedTransition = 0.15

    private var origin = 0.0
    private var target = 0.0
    private var initialSpeed = 0.0
    private var desiredSpeed = 0.0
    private var changedAt = 0.0
    private var startedAt = 0.0
    private var finishesAt: Double?
    private var isLoading = false

    var hasProgress: Bool {
        target > 0
    }

    func completionDuration(at time: Double) -> Double {
        max(0, (finishesAt ?? time) - time) + Self.fadeDuration
    }

    mutating func update(_ input: AddressLoadingInput, at time: Double) {
        if input.isLoading {
            if !isLoading || (input.progress <= 0.1 && input.progress < target) {
                origin = 0
                target = max(0.05, input.progress)
                initialSpeed = 0
                desiredSpeed = Self.cruiseSpeed
                changedAt = time
                startedAt = time
                finishesAt = nil
            } else if input.progress > target {
                let currentDistance = distance(at: time)
                initialSpeed = speed(at: time)
                origin = currentDistance
                target = input.progress
                changedAt = time
            }
            let checkpointSpeed = max(0, Self.distance(for: target) - origin) / 0.7
            desiredSpeed = max(desiredSpeed, min(Self.advanceSpeed, checkpointSpeed))
        } else if isLoading {
            let currentDistance = distance(at: time)
            let currentSpeed = speed(at: time)
            origin = Self.loadingProgress(for: currentDistance)
            initialSpeed = currentSpeed * Self.tailScale(at: currentDistance)
            desiredSpeed = Self.advanceSpeed
            target = 1
            changedAt = time
            var lower = 0.0
            var upper = 2.0
            for _ in 0..<24 {
                let midpoint = (lower + upper) / 2
                if origin + travel(for: midpoint) >= 1 {
                    upper = midpoint
                } else {
                    lower = midpoint
                }
            }
            finishesAt = time + upper
        }
        isLoading = input.isLoading
    }

    func frame(at time: Double, reduceMotion: Bool = false) -> AddressLoadingFrame {
        let exit = finishesAt.map { reduceMotion ? 1 : Self.unit((time - $0) / Self.fadeDuration) } ?? 0
        let pulse = reduceMotion || !isLoading ? 0.5 : (1 - cos((time - startedAt) * .pi / 0.7)) / 2
        return AddressLoadingFrame(
            progress: reduceMotion ? target : fraction(at: time),
            glow: 0.5 + 0.35 * pulse,
            exit: exit,
            opacity: hasProgress ? 1 - exit : 0
        )
    }

    private func fraction(at time: Double) -> Double {
        if isLoading {
            return Self.loadingProgress(for: distance(at: time))
        }
        return min(target, distance(at: time))
    }

    private func distance(at time: Double) -> Double {
        let elapsed = max(0, time - changedAt)
        return origin + travel(for: elapsed)
    }

    private func travel(for elapsed: Double) -> Double {
        let transition = Self.speedTransition
        return desiredSpeed * elapsed
            + (initialSpeed - desiredSpeed) * transition * (1 - exp(-elapsed / transition))
    }

    private func speed(at time: Double) -> Double {
        let elapsed = max(0, time - changedAt)
        return desiredSpeed + (initialSpeed - desiredSpeed) * exp(-elapsed / Self.speedTransition)
    }

    private static func loadingProgress(for distance: Double) -> Double {
        guard distance > slowdownStart else { return distance }
        return slowdownStart + tailLength * (1 - exp(-(distance - slowdownStart) / tailLength))
    }

    private static func tailScale(at distance: Double) -> Double {
        distance > slowdownStart ? exp(-(distance - slowdownStart) / tailLength) : 1
    }

    private static func distance(for progress: Double) -> Double {
        guard progress > slowdownStart else { return progress }
        let tailProgress = min(progress - slowdownStart, tailLength * 0.99)
        return slowdownStart - tailLength * log(1 - tailProgress / tailLength)
    }

    private static func unit(_ value: Double) -> Double {
        min(max(value, 0), 1)
    }
}

struct AddressLoadingFrame {
    let progress: Double
    let glow: Double
    let exit: Double
    let opacity: Double
}

private struct AddressLoadingLayerRepresentable: NSViewRepresentable {
    let input: AddressLoadingInput
    let isSuppressed: Bool
    let reduceMotion: Bool
    let accentColor: NSColor
    let colorScheme: ColorScheme
    let colorSchemeContrast: ColorSchemeContrast

    func makeNSView(context: Context) -> AddressLoadingLayerView {
        AddressLoadingLayerView()
    }

    func updateNSView(_ nsView: AddressLoadingLayerView, context: Context) {
        nsView.update(
            input: input,
            isSuppressed: isSuppressed,
            reduceMotion: reduceMotion,
            accentColor: accentColor,
            colorScheme: colorScheme,
            colorSchemeContrast: colorSchemeContrast
        )
    }

    static func dismantleNSView(_ nsView: AddressLoadingLayerView, coordinator: ()) {
        nsView.stopAnimation()
    }
}

/// Core Animation implementation of the address bar loading sweep so 60 Hz frame updates mutate CALayers directly
/// without triggering SwiftUI / AppKit layout passes across the browser window.
@MainActor
final class AddressLoadingLayerView: NSView {
    private var animation = AddressLoadingAnimation()
    private var lastInput: AddressLoadingInput?
    private var stopAt: Double?
    private var tickTimer: Timer?
    private var isSuppressed = false
    private var reduceMotion = false
    private var accentColor: NSColor = .controlAccentColor
    private var colorScheme: ColorScheme = .light
    private var colorSchemeContrast: ColorSchemeContrast = .standard

    private let contentLayer = CALayer()
    private let trackLayer = CALayer()
    private let trackMaskLayer = CAGradientLayer()
    private let glowTailLayer = CAGradientLayer()
    private let sharpTailLayer = CAGradientLayer()
    private let headDotLayer = CALayer()
    private let headDotHighlightLayer = CALayer()
    private var layersConfigured = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerUsesCoreImageFilters = true
        configureLayersIfNeeded()
    }

    required init?(coder: NSCoder) {
        nil
    }

    isolated deinit {
        tickTimer?.invalidate()
    }

    override var isFlipped: Bool {
        true
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func layout() {
        super.layout()
        renderFrame(at: ProcessInfo.processInfo.systemUptime)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyResolvedColors()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            stopAnimation()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyBackingScale()
        let now = ProcessInfo.processInfo.systemUptime
        syncTimer(at: now)
        renderFrame(at: now)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        applyBackingScale()
    }

    func stopAnimation() {
        tickTimer?.invalidate()
        tickTimer = nil
    }

    func update(
        input: AddressLoadingInput,
        isSuppressed: Bool,
        reduceMotion: Bool,
        accentColor: NSColor,
        colorScheme: ColorScheme = .light,
        colorSchemeContrast: ColorSchemeContrast = .standard
    ) {
        let now = ProcessInfo.processInfo.systemUptime
        if lastInput != input {
            let wasLoading = lastInput?.isLoading == true
            lastInput = input
            animation.update(input, at: now)
            if input.isLoading {
                stopAt = nil
            } else if wasLoading, animation.hasProgress, !reduceMotion {
                stopAt = now + animation.completionDuration(at: now)
            } else if !wasLoading, let existingStop = stopAt, now < existingStop {
                stopAt = existingStop
            } else {
                stopAt = now
            }
        }
        self.isSuppressed = isSuppressed
        self.reduceMotion = reduceMotion
        self.accentColor = accentColor
        self.colorScheme = colorScheme
        self.colorSchemeContrast = colorSchemeContrast
        applyResolvedColors()
        syncTimer(at: now)
        renderFrame(at: now)
    }

    private func configureLayersIfNeeded() {
        guard !layersConfigured, let rootLayer = layer else { return }
        layersConfigured = true
        rootLayer.masksToBounds = true
        contentLayer.masksToBounds = false

        trackLayer.cornerRadius = 0.75
        trackMaskLayer.colors = [NSColor.clear.cgColor, NSColor.black.cgColor]

        glowTailLayer.locations = [0, 0.45, 0.82, 1]
        glowTailLayer.startPoint = CGPoint(x: 0, y: 0.5)
        glowTailLayer.endPoint = CGPoint(x: 1, y: 0.5)
        glowTailLayer.cornerRadius = 2.5
        if let blur = Self.gaussianBlur(radius: 4) {
            glowTailLayer.filters = [blur]
        }

        sharpTailLayer.locations = [0, 0.45, 0.82, 1]
        sharpTailLayer.startPoint = CGPoint(x: 0, y: 0.5)
        sharpTailLayer.endPoint = CGPoint(x: 1, y: 0.5)
        sharpTailLayer.cornerRadius = 0.75

        headDotLayer.cornerRadius = 2.5
        headDotHighlightLayer.frame = CGRect(x: 0, y: 0, width: 5, height: 5)
        headDotHighlightLayer.cornerRadius = 2.5
        headDotHighlightLayer.backgroundColor = NSColor.white.withAlphaComponent(0.35).cgColor
        headDotLayer.addSublayer(headDotHighlightLayer)
        if let blur = Self.gaussianBlur(radius: 2.5) {
            headDotLayer.filters = [blur]
        }

        contentLayer.addSublayer(trackLayer)
        contentLayer.addSublayer(glowTailLayer)
        contentLayer.addSublayer(sharpTailLayer)
        contentLayer.addSublayer(headDotLayer)
        rootLayer.addSublayer(contentLayer)
        applyBackingScale()
        applyResolvedColors()
    }

    private func applyBackingScale() {
        let scale = max(1, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let targetLayers: [CALayer?] = [
            layer, contentLayer, trackLayer, trackMaskLayer,
            glowTailLayer, sharpTailLayer, headDotLayer, headDotHighlightLayer,
        ]
        for targetLayer in targetLayers.compactMap({ $0 }) {
            targetLayer.contentsScale = scale
        }
    }

    private func applyResolvedColors() {
        configureLayersIfNeeded()
        let appearanceName: NSAppearance.Name = switch (colorScheme, colorSchemeContrast) {
        case (.dark, .increased):
            .accessibilityHighContrastDarkAqua
        case (.dark, _):
            .darkAqua
        case (_, .increased):
            .accessibilityHighContrastAqua
        case (_, _):
            .aqua
        }
        let appearance = NSAppearance(named: appearanceName) ?? effectiveAppearance
        var resolved = NSColor.controlAccentColor.cgColor
        appearance.performAsCurrentDrawingAppearance {
            resolved = accentColor.cgColor
        }
        let zero = resolved.copy(alpha: 0) ?? resolved
        let low = resolved.copy(alpha: resolved.alpha * 0.18) ?? resolved
        let high = resolved.copy(alpha: resolved.alpha * 0.7) ?? resolved
        let stops = [zero, low, high, resolved]

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        trackLayer.backgroundColor = resolved.copy(alpha: resolved.alpha * 0.65)
        glowTailLayer.colors = stops
        sharpTailLayer.colors = stops
        headDotLayer.backgroundColor = resolved
    }

    private func shouldAnimate(at now: Double) -> Bool {
        guard window != nil, !isSuppressed, !reduceMotion else { return false }
        if lastInput?.isLoading == true {
            return true
        }
        if let stopAt, animation.hasProgress, now < stopAt {
            return true
        }
        return false
    }

    private func syncTimer(at now: Double) {
        if shouldAnimate(at: now) {
            guard tickTimer == nil else { return }
            let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] timer in
                let keepRunning = MainActor.assumeIsolated {
                    guard let self else {
                        return false
                    }
                    self.tick()
                    return true
                }
                if !keepRunning {
                    timer.invalidate()
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            tickTimer = timer
        } else {
            stopAnimation()
        }
    }

    private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        renderFrame(at: now)
        if !shouldAnimate(at: now) {
            stopAnimation()
        }
    }

    private func renderFrame(at now: Double) {
        configureLayersIfNeeded()
        guard let rootLayer = layer else { return }
        let frame = animation.frame(at: now, reduceMotion: reduceMotion)
        let width = bounds.width
        let height = bounds.height

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        rootLayer.masksToBounds = true
        contentLayer.frame = bounds
        contentLayer.opacity = Float(frame.opacity)

        guard width > 0, height > 0 else {
            trackLayer.frame = .zero
            glowTailLayer.frame = .zero
            sharpTailLayer.frame = .zero
            headDotLayer.frame = .zero
            return
        }

        let tail = min(240, max(60, width * 0.45))
        let head = width * frame.progress + frame.exit * (tail + 16)
        let trackWidth = max(0, width * frame.progress)

        trackLayer.frame = CGRect(x: 0, y: height - 1.5, width: trackWidth, height: 1.5)
        if frame.exit > 0 {
            trackMaskLayer.frame = CGRect(origin: .zero, size: trackLayer.bounds.size)
            trackMaskLayer.startPoint = CGPoint(x: frame.exit * 1.2 - 0.2, y: 0.5)
            trackMaskLayer.endPoint = CGPoint(x: frame.exit * 1.2, y: 0.5)
            trackLayer.mask = trackMaskLayer
        } else {
            trackLayer.mask = nil
        }

        glowTailLayer.frame = CGRect(x: head - tail, y: height - 5, width: tail, height: 5)
        glowTailLayer.opacity = Float(frame.glow)

        sharpTailLayer.frame = CGRect(x: head - tail, y: height - 1.5, width: tail, height: 1.5)
        sharpTailLayer.opacity = Float(frame.glow)

        headDotLayer.frame = CGRect(x: head - 2.5, y: height - 3.25, width: 5, height: 5)
        headDotLayer.opacity = Float(frame.glow)
    }

    private nonisolated static func gaussianBlur(radius: CGFloat) -> CIFilter? {
        guard let filter = CIFilter(name: "CIGaussianBlur") else { return nil }
        filter.setDefaults()
        filter.setValue(radius, forKey: kCIInputRadiusKey)
        return filter
    }
}
