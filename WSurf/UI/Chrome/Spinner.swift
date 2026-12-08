// SPDX-FileCopyrightText: 2026 Kavoye
// SPDX-License-Identifier: Apache-2.0 AND BUSL-1.1
// Modified for WSurf by wsagency in 2026; based on Linen by Kavoye.
// Linen portions: Apache-2.0; WSurf modifications: BUSL-1.1. See NOTICE.

import AppKit
import QuartzCore
import SwiftUI

struct Spinner: View {
    var size: CGFloat = 13

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var lineWidth: CGFloat {
        max(1.2, size * 0.12)
    }

    fileprivate static let arc: CGFloat = 0.3

    fileprivate static let period: Double = 1.15

    var body: some View {
        Rectangle()
            .fill(.foreground)
            .frame(width: size, height: size)
            .mask {
                SpinnerLayerRepresentable(
                    size: size,
                    lineWidth: lineWidth,
                    reduceMotion: reduceMotion
                )
                .frame(width: size, height: size)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

private struct SpinnerLayerRepresentable: NSViewRepresentable {
    let size: CGFloat
    let lineWidth: CGFloat
    let reduceMotion: Bool

    func makeNSView(context: Context) -> SpinnerLayerView {
        SpinnerLayerView(size: size, lineWidth: lineWidth, reduceMotion: reduceMotion)
    }

    func updateNSView(_ nsView: SpinnerLayerView, context: Context) {
        nsView.update(size: size, lineWidth: lineWidth, reduceMotion: reduceMotion)
    }

    static func dismantleNSView(_ nsView: SpinnerLayerView, coordinator: ()) {
        nsView.stopAnimations()
    }
}

/// Core Animation spinner masked under SwiftUI `.foreground` so indeterminate loading spins in WindowServer
/// without triggering SwiftUI / AppKit layout passes on every display frame.
@MainActor
final class SpinnerLayerView: NSView {
    private var spinnerSize: CGFloat
    private var strokeWidth: CGFloat
    private var reduceMotion: Bool

    private let trackLayer = CAShapeLayer()
    private let arcLayer = CAShapeLayer()
    private var layersConfigured = false

    init(size: CGFloat = 13, lineWidth: CGFloat = max(1.2, 13 * 0.12), reduceMotion: Bool = false) {
        spinnerSize = size
        strokeWidth = lineWidth
        self.reduceMotion = reduceMotion
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        wantsLayer = true
        configureLayersIfNeeded()
        updateGeometry()
    }

    required init?(coder: NSCoder) {
        nil
    }

    override var isFlipped: Bool {
        true
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: spinnerSize, height: spinnerSize)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func layout() {
        super.layout()
        updateGeometry()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            stopAnimations()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyBackingScale()
        syncAnimation()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        applyBackingScale()
    }

    func stopAnimations() {
        arcLayer.removeAllAnimations()
    }

    func update(size: CGFloat, lineWidth: CGFloat, reduceMotion: Bool) {
        let sizeChanged = spinnerSize != size || strokeWidth != lineWidth
        spinnerSize = size
        strokeWidth = lineWidth
        self.reduceMotion = reduceMotion
        if sizeChanged {
            invalidateIntrinsicContentSize()
            updateGeometry()
        }
        syncAnimation()
    }

    private func configureLayersIfNeeded() {
        guard !layersConfigured, let rootLayer = layer else { return }
        layersConfigured = true

        trackLayer.fillColor = nil
        trackLayer.strokeColor = NSColor.white.withAlphaComponent(0.18).cgColor

        arcLayer.fillColor = nil
        arcLayer.strokeColor = NSColor.white.cgColor
        arcLayer.lineCap = .round
        arcLayer.strokeStart = 0
        arcLayer.strokeEnd = Spinner.arc

        rootLayer.addSublayer(trackLayer)
        rootLayer.addSublayer(arcLayer)
        applyBackingScale()
    }

    private func applyBackingScale() {
        let scale = max(1, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        for targetLayer in [layer, trackLayer, arcLayer].compactMap({ $0 }) {
            targetLayer.contentsScale = scale
        }
    }

    private func updateGeometry() {
        configureLayersIfNeeded()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let side = min(bounds.width, bounds.height)
        guard side > 0 else {
            trackLayer.path = nil
            arcLayer.path = nil
            return
        }
        let inset = strokeWidth / 2
        let ellipseRect = CGRect(
            x: inset,
            y: inset,
            width: max(0, side - strokeWidth),
            height: max(0, side - strokeWidth)
        )
        let circlePath = CGPath(ellipseIn: ellipseRect, transform: nil)
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let layerBounds = CGRect(x: 0, y: 0, width: side, height: side)

        trackLayer.bounds = layerBounds
        trackLayer.position = center
        trackLayer.path = circlePath
        trackLayer.lineWidth = strokeWidth

        arcLayer.bounds = layerBounds
        arcLayer.position = center
        arcLayer.path = circlePath
        arcLayer.lineWidth = strokeWidth
    }

    private func syncAnimation() {
        configureLayersIfNeeded()
        guard window != nil else {
            stopAnimations()
            return
        }
        if reduceMotion {
            arcLayer.removeAnimation(forKey: "spin")
            arcLayer.opacity = 1
            if arcLayer.animation(forKey: "breathe") == nil {
                let breathe = CABasicAnimation(keyPath: "opacity")
                breathe.fromValue = 0.35
                breathe.toValue = 1.0
                breathe.duration = 0.9
                breathe.autoreverses = true
                breathe.repeatCount = .infinity
                breathe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                breathe.isRemovedOnCompletion = false
                arcLayer.add(breathe, forKey: "breathe")
            }
        } else {
            arcLayer.removeAnimation(forKey: "breathe")
            arcLayer.opacity = 1
            if arcLayer.animation(forKey: "spin") == nil {
                let spin = CABasicAnimation(keyPath: "transform.rotation.z")
                spin.fromValue = 0
                spin.toValue = Double.pi * 2
                spin.duration = Spinner.period
                spin.repeatCount = .infinity
                spin.isRemovedOnCompletion = false
                arcLayer.add(spin, forKey: "spin")
            }
        }
    }
}
