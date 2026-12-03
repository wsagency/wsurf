// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1
//
// Illustrated product walkthrough renderer for wsurf.app/media/demos/ and OG card.
// Renders deterministic 16:10 (960x600 @ 2x -> 1920x1200) PNG frames via SwiftUI ImageRenderer,
// plus deterministic 1200x630 OpenGraph card PNG (`og`).
// Usage:
//   motion-demos <hero|spaces|micro> frames <outdir> <fps> <startFrame> <endFrameExclusive>
//   motion-demos <hero|spaces|micro|og> still  <out.png> <timeSeconds>

import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Tandem Day Palette (mint reserved strictly for the assistant, unused here)

enum Brand {
    static let ground = Color(hex: 0xF5F5F7)
    static let windowChrome = Color(hex: 0xF1F1F5)
    static let sidebar = Color(hex: 0xEAEAEE)
    static let surface = Color(hex: 0xFFFFFF)
    static let line = Color(hex: 0xD2D2D7)
    static let lineStrong = Color(hex: 0x86868B)
    static let ink = Color(hex: 0x1D1D1F)
    static let muted = Color(hex: 0x636366)
    static let tertiary = Color(hex: 0x8E8E93)
    static let accent = Color(hex: 0x3B1FD1)
    static let accentHover = Color(hex: 0x2E17A8)
    static let accentWash = Color(hex: 0x3B1FD1).opacity(0.09)
    static let accentSoft = Color(hex: 0x3B1FD1).opacity(0.16)
    static let leadNight = Color(hex: 0x6D55FF)

    // Tandem mint — reserved STRICTLY for assistant / MCP activity and the canonical Tandem mark
    static let mint = Color(hex: 0x14C79A)
    static let mintNight = Color(hex: 0x2FE0B2)
    static let mintText = Color(hex: 0x087258)

    // Standard macOS window control colors (not brand mint)
    static let trafficRed = Color(hex: 0xFF5F57)
    static let trafficYellow = Color(hex: 0xFEBC2E)
    static let trafficGreen = Color(hex: 0x28C840)
    static let trafficInactive = Color(hex: 0xD1D1D6)

    // Neutral material/editorial tones for synthetic demo pages (zero mint/teal)
    static let slate = Color(hex: 0x4A5568)
    static let stone = Color(hex: 0xD9D4CC)
    static let warmWood = Color(hex: 0xC6A987)
    static let aluminum = Color(hex: 0xC4C9D0)
    static let indigoSoft = Color(hex: 0xEBE8FB)
    static let amberInk = Color(hex: 0x9A5412)
    static let amberWash = Color(hex: 0xFBF1E4)
}

extension Color {
    init(hex: UInt32, opacity: Double = 1) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255.0,
            green: Double((hex >> 8) & 0xFF) / 255.0,
            blue: Double(hex & 0xFF) / 255.0,
            opacity: opacity
        )
    }
}

// MARK: - Math & Easing

enum Anim {
    static func clamp(_ x: Double, _ lo: Double = 0, _ hi: Double = 1) -> Double {
        min(max(x, lo), hi)
    }

    static func progress(_ t: Double, start: Double, end: Double) -> Double {
        guard end > start else { return t >= end ? 1 : 0 }
        return clamp((t - start) / (end - start))
    }

    static func lerp(_ a: Double, _ b: Double, _ t: Double) -> Double {
        a + (b - a) * t
    }

    static func lerp(_ a: CGFloat, _ b: CGFloat, _ t: Double) -> CGFloat {
        a + (b - a) * CGFloat(t)
    }

    static func lerp(_ a: CGPoint, _ b: CGPoint, _ t: Double) -> CGPoint {
        CGPoint(x: lerp(a.x, b.x, t), y: lerp(a.y, b.y, t))
    }

    static func easeOutCubic(_ x: Double) -> Double {
        let u = clamp(x)
        return 1 - pow(1 - u, 3)
    }

    static func easeInOutCubic(_ x: Double) -> Double {
        let u = clamp(x)
        return u < 0.5 ? 4 * u * u * u : 1 - pow(-2 * u + 2, 3) / 2
    }

    static func easeOutQuint(_ x: Double) -> Double {
        let u = clamp(x)
        return 1 - pow(1 - u, 5)
    }

    static func easeInOutQuart(_ x: Double) -> Double {
        let u = clamp(x)
        return u < 0.5 ? 8 * u * u * u * u : 1 - pow(-2 * u + 2, 4) / 2
    }

    /// Critically-to-lightly damped spring settling smoothly from 0 -> 1 over normalized t in [0, 1].
    static func gentleSpring(_ x: Double) -> Double {
        let u = clamp(x)
        if u <= 0 { return 0 }
        if u >= 1 { return 1 }
        // Damped sinusoid normalized so f(1) == 1 cleanly
        let raw: (Double) -> Double = { s in
            1.0 - exp(-7.2 * s) * (cos(6.4 * s) + 0.55 * sin(6.4 * s))
        }
        return raw(u) / raw(1.0)
    }

    static func quadBezier(_ p0: CGPoint, _ c: CGPoint, _ p1: CGPoint, _ t: Double) -> CGPoint {
        let u = CGFloat(clamp(t))
        let inv = 1 - u
        return CGPoint(
            x: inv * inv * p0.x + 2 * inv * u * c.x + u * u * p1.x,
            y: inv * inv * p0.y + 2 * inv * u * c.y + u * u * p1.y
        )
    }

    /// WSurf's authentic SidebarRevealPulse opacity (WSurf/UI/Sidebar/SidebarReveal.swift).
    static func sidebarRevealPulse(elapsed: Double) -> Double {
        let duration = 0.85
        guard elapsed >= 0, elapsed < duration else { return 0 }
        let p = elapsed / duration
        return 0.26 * 0.5 * (1 - cos(4 * Double.pi * p))
    }

    /// Click press pulse: peaks at 1 during a quick 0.16s press.
    static func clickPulse(_ t: Double, at peakTime: Double) -> Double {
        let dt = t - peakTime
        guard dt >= -0.06, dt <= 0.16 else { return 0 }
        if dt < 0 {
            return easeOutCubic((dt + 0.06) / 0.06)
        }
        return 1 - easeOutCubic(dt / 0.16)
    }
}

// MARK: - Shared UI Building Blocks (Faithful to WSurf SwiftUI Chrome)

struct StageBackdrop: View {
    var body: some View {
        ZStack {
            Brand.ground
            // Ultra-subtle studio vignetting that blends naturally on #F5F5F7
            RadialGradient(
                colors: [Color.white.opacity(0.55), Color.clear],
                center: UnitPoint(x: 0.5, y: 0.28),
                startRadius: 40,
                endRadius: 520
            )
        }
    }
}

struct TrafficLights: View {
    var active: Bool = true
    var size: CGFloat = 9
    var spacing: CGFloat = 6

    var body: some View {
        HStack(spacing: spacing) {
            Circle().fill(active ? Brand.trafficRed : Brand.trafficInactive).frame(width: size, height: size)
            Circle().fill(active ? Brand.trafficYellow : Brand.trafficInactive).frame(width: size, height: size)
            Circle().fill(active ? Brand.trafficGreen : Brand.trafficInactive).frame(width: size, height: size)
        }
        .overlay {
            HStack(spacing: spacing) {
                Circle().strokeBorder(Color.black.opacity(active ? 0.12 : 0.06), lineWidth: 0.5).frame(width: size, height: size)
                Circle().strokeBorder(Color.black.opacity(active ? 0.12 : 0.06), lineWidth: 0.5).frame(width: size, height: size)
                Circle().strokeBorder(Color.black.opacity(active ? 0.12 : 0.06), lineWidth: 0.5).frame(width: size, height: size)
            }
        }
    }
}

struct MacCursor: View {
    var position: CGPoint
    var opacity: Double = 1
    var pressed: Double = 0
    var ripple: Double = 0

    var body: some View {
        ZStack {
            if ripple > 0.01 {
                Circle()
                    .stroke(Brand.accent.opacity(0.45 * (1 - ripple)), lineWidth: 1.75)
                    .frame(width: 10 + 26 * ripple, height: 10 + 26 * ripple)
                    .position(position)
            }

            CursorArrowShape()
                .fill(Brand.ink)
                .overlay(
                    CursorArrowShape()
                        .stroke(Color.white, style: StrokeStyle(lineWidth: 1.5, lineJoin: .round))
                )
                .frame(width: 15, height: 21)
                .shadow(color: Color.black.opacity(0.24), radius: 2.5, x: 0.5, y: 1.5)
                .scaleEffect(1 - 0.10 * pressed, anchor: .topLeading)
                .position(x: position.x + 7.5, y: position.y + 10.5)
        }
        .opacity(opacity)
    }
}

struct CursorArrowShape: Shape {
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 15.0
        let sy = rect.height / 21.0
        var p = Path()
        p.move(to: CGPoint(x: 0.6 * sx, y: 0.6 * sy))
        p.addLine(to: CGPoint(x: 0.6 * sx, y: 16.4 * sy))
        p.addLine(to: CGPoint(x: 4.4 * sx, y: 12.8 * sy))
        p.addLine(to: CGPoint(x: 7.4 * sx, y: 19.6 * sy))
        p.addLine(to: CGPoint(x: 9.7 * sx, y: 18.6 * sy))
        p.addLine(to: CGPoint(x: 6.7 * sx, y: 11.9 * sy))
        p.addLine(to: CGPoint(x: 12.2 * sx, y: 11.9 * sy))
        p.closeSubpath()
        return p
    }
}

struct MacTooltip: View {
    let text: String
    var shortcut: String? = nil

    var body: some View {
        HStack(spacing: 6) {
            Text(text)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Brand.ink)
            if let shortcut {
                Text(shortcut)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Brand.muted)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.white.opacity(0.97))
                .shadow(color: Color.black.opacity(0.14), radius: 8, y: 3)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(Brand.line, lineWidth: 0.6)
        )
    }
}

/// WSurf Space switcher dot (matches WSurf/UI/Sidebar/Spaces/SidebarSpaceSwitcher.swift).
struct SpaceDotView: View {
    let symbol: String
    let isCurrent: Bool
    var isShared: Bool = false
    var size: CGFloat = 22
    var pulseStrength: Double = 0

    var body: some View {
        ZStack {
            if pulseStrength > 0.01 {
                Circle()
                    .stroke(Brand.accent.opacity(0.55 * (1 - pulseStrength)), lineWidth: 1.5)
                    .frame(width: size + 10 * pulseStrength, height: size + 10 * pulseStrength)
            }

            Circle()
                .fill(isCurrent ? Brand.accent.opacity(0.14) : Color.clear)
                .frame(width: size, height: size)

            Image(systemName: symbol)
                .font(.system(size: size * 0.46, weight: .medium))
                .foregroundStyle(isCurrent ? Brand.accent : Brand.muted)

            if isShared {
                Image(systemName: "icloud.fill")
                    .font(.system(size: size * 0.30, weight: .semibold))
                    .foregroundStyle(isCurrent ? Brand.accent : Brand.muted)
                    .padding(1.2)
                    .background(Brand.sidebar, in: Circle())
                    .offset(x: size * 0.30, y: size * 0.28)
            }
        }
        .frame(width: size, height: size)
    }
}

struct TabSpec: Identifiable {
    let id: String
    let title: String
    let domain: String
    let symbol: String
}

/// Authentic WSurf sidebar tab row (WSurf/UI/Sidebar/SidebarTabRow.swift + SidebarRowInk.swift).
struct WSurfSidebarRow: View {
    let tab: TabSpec
    let isActive: Bool
    var isUnseen: Bool = false
    var isInMicro: Bool = false
    var microBadgeAccent: Double = 0
    var revealPulse: Double = 0
    var isHovered: Bool = false
    var compact: Bool = false

    var body: some View {
        let rowHeight: CGFloat = compact ? 27 : 30
        let corner: CGFloat = compact ? 7.5 : 8.5
        let iconSize: CGFloat = compact ? 11 : 12
        let fontSize: CGFloat = compact ? 10.5 : 11.8

        HStack(spacing: compact ? 6.5 : 7.5) {
            ZStack(alignment: .topTrailing) {
                Image(systemName: tab.symbol)
                    .font(.system(size: iconSize, weight: .medium))
                    .foregroundStyle(isActive ? Brand.ground : Brand.muted)
                    .frame(width: compact ? 15 : 16, height: compact ? 15 : 16)

                if isUnseen && !isActive {
                    Circle()
                        .fill(Brand.accent)
                        .frame(width: 5.5, height: 5.5)
                        .background(Circle().fill(Brand.sidebar).padding(-1.2))
                        .offset(x: 2.5, y: -1)
                }
            }

            Text(tab.title)
                .font(.system(size: fontSize, weight: (isActive || isUnseen) ? .semibold : .regular))
                .foregroundStyle(isActive ? Brand.ground : Brand.ink)
                .lineLimit(1)

            Spacer(minLength: 2)

            if isInMicro {
                Image(systemName: "arrow.up.forward.square")
                    .font(.system(size: compact ? 10 : 11, weight: .semibold))
                    .foregroundStyle(
                        microBadgeAccent > 0.01
                            ? Brand.accent.opacity(0.65 + 0.35 * microBadgeAccent)
                            : Brand.muted
                    )
                    .scaleEffect(1 + 0.14 * microBadgeAccent)
            }
        }
        .padding(.horizontal, compact ? 7.5 : 9)
        .frame(height: rowHeight)
        .background {
            let shape = RoundedRectangle(cornerRadius: corner, style: .continuous)
            if isActive {
                shape.fill(Brand.ink)
            } else if isHovered {
                shape.fill(Color.black.opacity(0.06))
            }
        }
        .overlay {
            if revealPulse > 0.004 {
                let shape = RoundedRectangle(cornerRadius: corner, style: .continuous)
                shape
                    .fill(Brand.accent.opacity(revealPulse))
                    .overlay(
                        shape.strokeBorder(Brand.accent.opacity(min(1, revealPulse * 2.6)), lineWidth: 1.5)
                    )
            }
        }
    }
}

/// Authentic WSurf toolbar AskSurface address pill (WSurf/UI/Ask/AskSurfaceRow.swift).
struct WSurfAddressPill: View {
    let domain: String
    var height: CGFloat = 30
    var compact: Bool = false
    var showsMicroOut: Bool = true
    var showsMicroBack: Bool = false
    var microHover: Double = 0
    var microPressed: Double = 0

    var body: some View {
        let corner: CGFloat = compact ? 8.5 : 10
        ZStack {
            RoundedRectangle(cornerRadius: corner, style: .continuous)
                .fill(Brand.surface)
                .shadow(color: Color.black.opacity(0.045), radius: 2, y: 0.5)
            RoundedRectangle(cornerRadius: corner, style: .continuous)
                .strokeBorder(Color.black.opacity(0.085), lineWidth: 0.6)

            HStack(spacing: compact ? 4 : 6) {
                if !compact {
                    Image(systemName: "mic")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Brand.tertiary)
                        .frame(width: 18, height: 18)
                }

                Spacer(minLength: 4)

                HStack(spacing: 4.5) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: compact ? 8 : 8.5, weight: .medium))
                        .foregroundStyle(Brand.tertiary)

                    if !compact {
                        Text("WK")
                            .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(Brand.muted)
                            .padding(.horizontal, 3.5)
                            .padding(.vertical, 1)
                            .background(Color.black.opacity(0.06), in: RoundedRectangle(cornerRadius: 3, style: .continuous))
                    }

                    Text(domain)
                        .font(.system(size: compact ? 10.5 : 11.5, weight: .regular))
                        .foregroundStyle(Brand.muted)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                HStack(spacing: compact ? 3 : 4) {
                    if !compact {
                        Image(systemName: "pin")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(Brand.tertiary)
                            .frame(width: 18, height: 18)
                    }

                    if showsMicroOut || showsMicroBack {
                        let sym = showsMicroBack ? "arrow.down.backward.square" : "arrow.up.forward.square"
                        ZStack {
                            RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                                .fill(
                                    microPressed > 0.01
                                        ? Brand.accent.opacity(0.22)
                                        : Brand.accent.opacity(0.12 * microHover)
                                )
                                .frame(width: compact ? 20 : 22, height: compact ? 20 : 22)

                            Image(systemName: sym)
                                .font(.system(size: compact ? 10 : 10.5, weight: .semibold))
                                .foregroundStyle(microHover > 0.15 ? Brand.accent : Brand.muted)
                                .scaleEffect(1 - 0.09 * microPressed)
                        }
                        .frame(width: compact ? 20 : 22, height: compact ? 20 : 22)
                    }

                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: compact ? 9 : 9.5, weight: .semibold))
                        .foregroundStyle(Brand.tertiary)
                        .frame(width: compact ? 16 : 18, height: compact ? 16 : 18)
                }
            }
            .padding(.horizontal, compact ? 6 : 7)
        }
        .frame(height: height)
    }
}

// MARK: - Synthetic Neutral Web Pages for Demo A (Shared Space — Field Guide)

struct SitePlanPage: View {
    var buttonHover: Double = 0
    var buttonPress: Double = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("FIELD GUIDE · REV 4")
                        .font(.system(size: 8.5, weight: .bold))
                        .tracking(0.8)
                        .foregroundStyle(Brand.accent)
                    Text("North Pavilion — Site Plan")
                        .font(.system(size: 14.5, weight: .bold))
                        .foregroundStyle(Brand.ink)
                }
                Spacer()
                Text("Phase 2")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(Brand.muted)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Brand.ground, in: Capsule())
            }

            // Clean schematic architectural plan
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color(hex: 0xFAFAFC))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Brand.line.opacity(0.7), lineWidth: 0.7)
                    )

                // Grid + floorplan blueprint geometry
                GeometryReader { g in
                    let w = g.size.width
                    let h = g.size.height
                    Path { p in
                        for i in 1..<7 {
                            let x = w * CGFloat(i) / 7
                            p.move(to: CGPoint(x: x, y: 10))
                            p.addLine(to: CGPoint(x: x, y: h - 10))
                        }
                        for j in 1..<5 {
                            let y = h * CGFloat(j) / 5
                            p.move(to: CGPoint(x: 10, y: y))
                            p.addLine(to: CGPoint(x: w - 10, y: y))
                        }
                    }
                    .stroke(Color.black.opacity(0.045), lineWidth: 0.7)

                    // Outer building perimeter
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .strokeBorder(Brand.ink.opacity(0.72), lineWidth: 1.5)
                        .frame(width: w * 0.68, height: h * 0.56)
                        .position(x: w * 0.48, y: h * 0.50)

                    // Highlighted studio wing
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(Brand.accent.opacity(0.08))
                        .overlay(
                            RoundedRectangle(cornerRadius: 3, style: .continuous)
                                .strokeBorder(Brand.accent.opacity(0.65), lineWidth: 1.2)
                        )
                        .frame(width: w * 0.30, height: h * 0.56)
                        .position(x: w * 0.67, y: h * 0.50)

                    // Interior partition + courtyard label
                    Text("WEST GALLERY")
                        .font(.system(size: 7.5, weight: .semibold))
                        .tracking(0.5)
                        .foregroundStyle(Brand.muted)
                        .position(x: w * 0.33, y: h * 0.50)

                    Text("STUDIO WING")
                        .font(.system(size: 7.5, weight: .bold))
                        .tracking(0.5)
                        .foregroundStyle(Brand.accent)
                        .position(x: w * 0.67, y: h * 0.50)

                    // Dimension ticks
                    Text("24.0 m")
                        .font(.system(size: 8, weight: .medium, design: .monospaced))
                        .foregroundStyle(Brand.tertiary)
                        .position(x: w * 0.48, y: h * 0.14)
                }
            }
            .frame(height: 158)

            // Summary metrics
            HStack(spacing: 8) {
                MetricTile(label: "Footprint", value: "312 m²")
                MetricTile(label: "Setback", value: "4.5 m")
                MetricTile(label: "Status", value: "Review")
            }

            Spacer(minLength: 4)

            // Interactive link card that Mac A's cursor clicks to open Build Schedule
            HStack(spacing: 8) {
                Image(systemName: "calendar")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(buttonHover > 0.2 ? Color.white : Brand.accent)
                    .frame(width: 24, height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(buttonHover > 0.2 ? Brand.accent : Brand.accentWash)
                    )

                VStack(alignment: .leading, spacing: 1) {
                    Text("Open Build Schedule")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Brand.ink)
                    Text("build.fieldguide.example")
                        .font(.system(size: 9.5, weight: .regular))
                        .foregroundStyle(Brand.muted)
                        .lineLimit(1)
                }

                Spacer()

                Image(systemName: "arrow.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Brand.accent)
                    .offset(x: CGFloat(2 * buttonHover))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                    .fill(buttonHover > 0.1 ? Brand.accent.opacity(0.08 + 0.06 * buttonPress) : Brand.ground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                    .strokeBorder(
                        buttonHover > 0.1 ? Brand.accent.opacity(0.55) : Brand.line.opacity(0.8),
                        lineWidth: buttonHover > 0.1 ? 1.1 : 0.7
                    )
            )
            .scaleEffect(1 - 0.025 * buttonPress)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Brand.surface)
    }
}

struct MetricTile: View {
    let label: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 8.5, weight: .medium))
                .foregroundStyle(Brand.tertiary)
            Text(value)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Brand.ink)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Brand.ground.opacity(0.75), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}

struct MaterialSpecPage: View {
    private let materials: [(String, String, String, Color)] = [
        ("Limestone Cladding", "Honed 24 mm · Exterior", "M-01", Brand.stone),
        ("White Oak Flooring", "Matte oil · Quarter-sawn", "M-04", Brand.warmWood),
        ("Brushed Aluminum", "Clear anodized mullion", "M-07", Brand.aluminum),
        ("Acoustic Plaster", "Fine mineral finish", "M-11", Color(hex: 0xE6E6EA)),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("SPECIFICATIONS")
                        .font(.system(size: 8.5, weight: .bold))
                        .tracking(0.8)
                        .foregroundStyle(Brand.muted)
                    Text("Material Spec")
                        .font(.system(size: 14.5, weight: .bold))
                        .foregroundStyle(Brand.ink)
                }
                Spacer()
                Text("4 samples")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(Brand.muted)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Brand.ground, in: Capsule())
            }

            VStack(spacing: 7) {
                ForEach(Array(materials.enumerated()), id: \.offset) { _, item in
                    HStack(spacing: 10) {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(item.3)
                            .frame(width: 28, height: 28)
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(Color.black.opacity(0.08), lineWidth: 0.6)
                            )

                        VStack(alignment: .leading, spacing: 1.5) {
                            Text(item.0)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Brand.ink)
                            Text(item.1)
                                .font(.system(size: 9, weight: .regular))
                                .foregroundStyle(Brand.muted)
                        }

                        Spacer()

                        Text(item.2)
                            .font(.system(size: 9, weight: .semibold, design: .monospaced))
                            .foregroundStyle(Brand.muted)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2.5)
                            .background(Brand.ground, in: RoundedRectangle(cornerRadius: 4.5, style: .continuous))
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 7.5)
                    .background(Color(hex: 0xFAFAFC), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Brand.line.opacity(0.65), lineWidth: 0.6)
                    )
                }
            }

            Spacer(minLength: 4)

            HStack {
                Text("Note: Verify finish sample under north daylight before sign-off.")
                    .font(.system(size: 9.5, weight: .regular))
                    .foregroundStyle(Brand.muted)
            }
            .padding(9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Brand.ground.opacity(0.7), in: RoundedRectangle(cornerRadius: 7.5, style: .continuous))
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Brand.surface)
    }
}

struct BuildSchedulePage: View {
    private let items: [(String, String, CGFloat, CGFloat, Bool)] = [
        ("Site Prep", "Wk 1–2", 0.00, 0.30, false),
        ("Foundation", "Wk 2–4", 0.22, 0.34, false),
        ("Timber Framing", "Wk 4–7", 0.44, 0.38, true),
        ("Glazing & Roof", "Wk 6–8", 0.68, 0.32, false),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("SCHEDULE · Q3")
                        .font(.system(size: 8.5, weight: .bold))
                        .tracking(0.8)
                        .foregroundStyle(Brand.accent)
                    Text("Build Schedule")
                        .font(.system(size: 14.5, weight: .bold))
                        .foregroundStyle(Brand.ink)
                }
                Spacer()
                Text("8 weeks")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(Brand.accent)
                    .padding(.horizontal, 7.5)
                    .padding(.vertical, 3)
                    .background(Brand.accentWash, in: Capsule())
            }

            // Timeline grid
            VStack(spacing: 10) {
                HStack {
                    ForEach(["Wk 1", "Wk 3", "Wk 5", "Wk 7"], id: \.self) { wk in
                        Text(wk)
                            .font(.system(size: 8.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(Brand.tertiary)
                        if wk != "Wk 7" { Spacer() }
                    }
                }
                .padding(.horizontal, 2)

                ForEach(Array(items.enumerated()), id: \.offset) { _, row in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(row.0)
                                .font(.system(size: 10.5, weight: row.4 ? .semibold : .medium))
                                .foregroundStyle(Brand.ink)
                            Spacer()
                            Text(row.1)
                                .font(.system(size: 9, weight: .medium, design: .monospaced))
                                .foregroundStyle(Brand.muted)
                        }

                        GeometryReader { g in
                            ZStack(alignment: .leading) {
                                Capsule()
                                    .fill(Brand.ground)
                                    .frame(height: 8)
                                Capsule()
                                    .fill(row.4 ? Brand.accent : Brand.ink.opacity(0.68))
                                    .frame(width: g.size.width * row.3, height: 8)
                                    .offset(x: g.size.width * row.2)
                            }
                        }
                        .frame(height: 8)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 7.5)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(row.4 ? Brand.accentWash : Color(hex: 0xFAFAFC))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(row.4 ? Brand.accent.opacity(0.28) : Brand.line.opacity(0.6), lineWidth: 0.6)
                    )
                }
            }

            Spacer(minLength: 4)

            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Brand.accent)
                Text("Framing crew booked · Inspect footings Friday")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(Brand.muted)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Brand.surface)
    }
}

// MARK: - Demo A: Spaces Walkthrough (8.00s, 16:10, Two Macs + Shared Space A -> B)

struct SpacesDemoView: View {
    let t: Double

    static let duration: Double = 8.0

    private let baseTabs: [TabSpec] = [
        TabSpec(id: "plan", title: "Site Plan", domain: "plan.fieldguide.example", symbol: "map"),
        TabSpec(id: "spec", title: "Material Spec", domain: "spec.fieldguide.example", symbol: "square.stack.3d.up"),
        TabSpec(id: "notes", title: "Lighting Notes", domain: "notes.fieldguide.example", symbol: "sun.max"),
    ]
    private let newTab = TabSpec(id: "sched", title: "Build Schedule", domain: "build.fieldguide.example", symbol: "calendar")

    // Window geometry in 960x600 coordinate space
    private let winW: CGFloat = 432
    private let winH: CGFloat = 474
    private let winY: CGFloat = 94
    private let leftX: CGFloat = 28
    private let rightX: CGFloat = 500
    private let sidebarW: CGFloat = 148

    var body: some View {
        // Loop end gentle dissolve back to starting state (7.30s -> 7.82s), leaving clean settled end frames matching t=0
        let loopReset = Anim.easeInOutCubic(Anim.progress(t, start: 7.30, end: 7.82))

        // Phase 1: Cursor A moves to "Open Build Schedule" card on Mac A (0.85s -> 1.65s), clicks at 1.80s
        let curAMove = Anim.easeInOutCubic(Anim.progress(t, start: 0.75, end: 1.60))
        let btnAHover = Anim.easeOutCubic(Anim.progress(t, start: 1.38, end: 1.62)) * (1 - Anim.progress(t, start: 1.92, end: 2.08))
        let clickA = Anim.clickPulse(t, at: 1.80)
        let rippleA = Anim.progress(t, start: 1.80, end: 2.22)

        // Phase 2: Tab 4 opens on Mac A (1.92s -> 2.38s)
        let tabAOpenRaw = Anim.gentleSpring(Anim.progress(t, start: 1.92, end: 2.40))
        let tabAOpen = tabAOpenRaw * (1 - loopReset)
        let pageASwitchRaw = Anim.easeOutCubic(Anim.progress(t, start: 1.98, end: 2.34))
        let pageASwitch = pageASwitchRaw * (1 - loopReset)

        // Phase 3: Shared Space delivery A -> B (2.55s -> 4.05s) — deliberate, calm cadence (no speed/benchmark claim)
        let flight = Anim.easeInOutCubic(Anim.progress(t, start: 2.55, end: 4.05))
        let flightVis = Anim.easeOutCubic(Anim.progress(t, start: 2.50, end: 2.74))
            * (1 - Anim.easeOutCubic(Anim.progress(t, start: 3.92, end: 4.18)))
        let sendPulseA = Anim.progress(t, start: 2.52, end: 3.15)
        let slotBPrep = Anim.easeOutCubic(Anim.progress(t, start: 3.15, end: 3.65))
            * (1 - Anim.easeOutCubic(Anim.progress(t, start: 3.95, end: 4.20)))

        // Phase 4: Tab 4 lands on Mac B (3.95s -> 4.40s) with WSurf SidebarRevealPulse + unseen dot
        let tabBOpenRaw = Anim.gentleSpring(Anim.progress(t, start: 3.95, end: 4.42))
        let tabBOpen = tabBOpenRaw * (1 - loopReset)
        let revealPulseB = Anim.sidebarRevealPulse(elapsed: t - 4.08) * (1 - loopReset)
        let recvPulseB = Anim.progress(t, start: 3.98, end: 4.65)

        // Phase 5: Cursor B clicks newly arrived "Build Schedule" on Mac B (4.80s -> 5.42s), clicks at 5.56s
        let curBMove = Anim.easeInOutCubic(Anim.progress(t, start: 4.80, end: 5.40))
        let curBVis = Anim.easeOutCubic(Anim.progress(t, start: 4.72, end: 4.98))
            * (1 - Anim.easeOutCubic(Anim.progress(t, start: 5.95, end: 6.24)))
        let rowBHover = Anim.easeOutCubic(Anim.progress(t, start: 5.25, end: 5.45))
            * (1 - Anim.progress(t, start: 5.68, end: 5.88))
        let clickB = Anim.clickPulse(t, at: 5.56)
        let rippleB = Anim.progress(t, start: 5.56, end: 5.96)

        let tabBSelectedRaw = Anim.easeOutCubic(Anim.progress(t, start: 5.62, end: 5.92))
        let tabBSelected = tabBSelectedRaw * (1 - loopReset)

        // Cursor A visibility (fades softly away once delivery is underway)
        let curAVis = Anim.easeOutCubic(Anim.progress(t, start: 0.45, end: 0.78))
            * (1 - Anim.easeOutCubic(Anim.progress(t, start: 2.30, end: 2.68)))

        // Coordinates for cursor A (targeting "Open Build Schedule" card inside Mac A)
        let curAStart = CGPoint(x: leftX + 276, y: winY + 255)
        let curACtrl = CGPoint(x: leftX + 344, y: winY + 335)
        let curAEnd = CGPoint(x: leftX + 292, y: winY + 422)
        let curAPos = Anim.quadBezier(curAStart, curACtrl, curAEnd, curAMove)

        // Coordinates for cursor B (targeting exact vertical center of Row 4 "Build Schedule" in Mac B's sidebar)
        // Top header 38 + section label ~16 + 3 rows * (27 + 4) + half row 13.5 = 160.5
        let row4Y: CGFloat = winY + 161
        let curBStart = CGPoint(x: rightX + 244, y: winY + 272)
        let curBCtrl = CGPoint(x: rightX + 148, y: winY + 215)
        let curBEnd = CGPoint(x: rightX + 78, y: row4Y)
        let curBPos = Anim.quadBezier(curBStart, curBCtrl, curBEnd, curBMove)

        // Delivery arc coordinates from Mac A's Row 4 to Mac B's Row 4, arcing right over the center channel
        let arcStart = CGPoint(x: leftX + sidebarW - 6, y: row4Y)
        let arcEnd = CGPoint(x: rightX + 10, y: row4Y)
        let arcControl = CGPoint(x: 472, y: row4Y - 98)
        let chipPos = Anim.quadBezier(arcStart, arcControl, arcEnd, flight)

        ZStack(alignment: .topLeading) {
            StageBackdrop()

            // Top Shared Space header & Mac device labels
            HStack(spacing: 6) {
                ZStack(alignment: .bottomTrailing) {
                    Image(systemName: "briefcase.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Brand.accent)
                    Image(systemName: "icloud.fill")
                        .font(.system(size: 6.5, weight: .bold))
                        .foregroundStyle(Brand.accent)
                        .padding(1)
                        .background(Brand.surface, in: Circle())
                        .offset(x: 4, y: 2.5)
                }
                .padding(.trailing, 3)

                Text("Shared Space")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Brand.muted)
                Text("—")
                    .font(.system(size: 11.5, weight: .regular))
                    .foregroundStyle(Brand.lineStrong)
                Text("Field Guide")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Brand.ink)
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 6.5)
            .background(Brand.surface, in: Capsule())
            .overlay(Capsule().strokeBorder(Brand.line.opacity(0.9), lineWidth: 0.7))
            .shadow(color: Color.black.opacity(0.05), radius: 8, y: 2)
            .frame(maxWidth: .infinity)
            .position(x: 480, y: 34)

            // Device labels above each Mac
            DeviceCaption(symbol: "laptopcomputer", name: "Studio MacBook", isActive: tabBSelected < 0.5)
                .position(x: leftX + winW / 2, y: 74)
            DeviceCaption(symbol: "desktopcomputer", name: "Desk Mac", isActive: tabBOpen > 0.3 || tabBSelected > 0.3)
                .position(x: rightX + winW / 2, y: 74)

            // Mac A Window
            SpacesMacWindow(
                width: winW,
                height: winH,
                sidebarWidth: sidebarW,
                baseTabs: baseTabs,
                newTab: newTab,
                newTabProgress: tabAOpen,
                activeTabID: pageASwitch > 0.4 ? newTab.id : "plan",
                newTabUnseen: false,
                newTabRevealPulse: 0,
                newTabSlotHint: 0,
                newTabHovered: false,
                spacePulse: sendPulseA,
                isFront: curBVis < 0.3,
                pageContent: {
                    ZStack {
                        SitePlanPage(buttonHover: btnAHover, buttonPress: clickA)
                            .opacity(1 - pageASwitch)
                        BuildSchedulePage()
                            .opacity(pageASwitch)
                    }
                },
                domain: pageASwitch > 0.4 ? newTab.domain : baseTabs[0].domain
            )
            .position(x: leftX + winW / 2, y: winY + winH / 2)

            // Mac B Window
            SpacesMacWindow(
                width: winW,
                height: winH,
                sidebarWidth: sidebarW,
                baseTabs: baseTabs,
                newTab: newTab,
                newTabProgress: tabBOpen,
                activeTabID: tabBSelected > 0.4 ? newTab.id : "spec",
                newTabUnseen: tabBOpen > 0.5 && tabBSelected < 0.4,
                newTabRevealPulse: revealPulseB,
                newTabSlotHint: slotBPrep,
                newTabHovered: rowBHover > 0.2,
                spacePulse: recvPulseB,
                isFront: curBVis >= 0.3 || tabBOpen > 0.5,
                pageContent: {
                    ZStack {
                        MaterialSpecPage()
                            .opacity(1 - tabBSelected)
                        BuildSchedulePage()
                            .opacity(tabBSelected)
                    }
                },
                domain: tabBSelected > 0.4 ? newTab.domain : baseTabs[1].domain
            )
            .position(x: rightX + winW / 2, y: winY + winH / 2)

            // Editorial A -> B delivery trajectory & floating tab token
            if flightVis > 0.005 {
                // Soft dashed guide curve
                QuadArcShape(p0: arcStart, c: arcControl, p1: arcEnd)
                    .stroke(
                        Brand.accent.opacity(0.24 * flightVis),
                        style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [4, 4.5])
                    )

                // Active leading curve segment trailing the flying chip
                QuadArcShape(p0: arcStart, c: arcControl, p1: arcEnd)
                    .trim(from: max(0, CGFloat(flight) - 0.36), to: CGFloat(flight))
                    .stroke(
                        LinearGradient(
                            colors: [Brand.accent.opacity(0), Brand.accent.opacity(0.85 * flightVis)],
                            startPoint: .leading,
                            endPoint: .trailing
                        ),
                        style: StrokeStyle(lineWidth: 2.2, lineCap: .round)
                    )

                // Origin dot on Mac A
                Circle()
                    .fill(Brand.accent.opacity(0.85 * flightVis))
                    .frame(width: 6, height: 6)
                    .position(arcStart)

                // Target ring on Mac B
                Circle()
                    .stroke(Brand.accent.opacity(0.65 * flightVis), lineWidth: 1.5)
                    .frame(width: 8, height: 8)
                    .position(arcEnd)

                // Floating tab chip moving A -> B
                HStack(spacing: 6) {
                    Image(systemName: "calendar")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Brand.accent)
                    Text("Build Schedule")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Brand.ink)
                    Image(systemName: "arrow.right")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(Brand.accent.opacity(0.75))
                    Image(systemName: "icloud.fill")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Brand.accent)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                        .fill(Brand.surface)
                        .shadow(color: Brand.accent.opacity(0.18), radius: 14, y: 5)
                        .shadow(color: Color.black.opacity(0.10), radius: 4, y: 1.5)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                        .strokeBorder(Brand.accent.opacity(0.45), lineWidth: 1)
                )
                .scaleEffect(0.92 + 0.08 * sin(Double.pi * flight))
                .opacity(flightVis)
                .position(chipPos)
            }

            // Pointer on Mac A
            if curAVis > 0.005 {
                MacCursor(position: curAPos, opacity: curAVis, pressed: clickA, ripple: rippleA)
            }

            // Pointer on Mac B
            if curBVis > 0.005 {
                MacCursor(position: curBPos, opacity: curBVis, pressed: clickB, ripple: rippleB)
            }
        }
        .frame(width: 960, height: 600)
        .clipped()
    }
}

struct QuadArcShape: Shape {
    let p0: CGPoint
    let c: CGPoint
    let p1: CGPoint

    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: p0)
        p.addQuadCurve(to: p1, control: c)
        return p
    }
}

struct DeviceCaption: View {
    let symbol: String
    let name: String
    let isActive: Bool

    var body: some View {
        HStack(spacing: 5.5) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(isActive ? Brand.ink : Brand.muted)
            Text(name)
                .font(.system(size: 11.5, weight: isActive ? .semibold : .medium))
                .foregroundStyle(isActive ? Brand.ink : Brand.muted)
        }
    }
}

struct SpacesMacWindow<PageContent: View>: View {
    let width: CGFloat
    let height: CGFloat
    let sidebarWidth: CGFloat
    let baseTabs: [TabSpec]
    let newTab: TabSpec
    let newTabProgress: Double
    let activeTabID: String
    let newTabUnseen: Bool
    let newTabRevealPulse: Double
    let newTabSlotHint: Double
    let newTabHovered: Bool
    let spacePulse: Double
    let isFront: Bool
    @ViewBuilder let pageContent: () -> PageContent
    let domain: String

    var body: some View {
        HStack(spacing: 0) {
            // Sidebar
            VStack(alignment: .leading, spacing: 0) {
                // Top controls
                HStack(spacing: 0) {
                    TrafficLights(active: isFront, size: 8.5, spacing: 5.5)
                    Spacer(minLength: 6)
                    HStack(spacing: 4) {
                        Image(systemName: "sidebar.left")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(Brand.muted)
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(Brand.muted)
                        Image(systemName: "folder.badge.plus")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(Brand.muted)
                    }
                }
                .padding(.horizontal, 10)
                .frame(height: 38)

                // Space section micro-label
                HStack(spacing: 4) {
                    Text("FIELD GUIDE")
                        .font(.system(size: 8.5, weight: .bold))
                        .tracking(0.6)
                        .foregroundStyle(Brand.tertiary)
                    Spacer()
                    Image(systemName: "icloud.fill")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(Brand.accent.opacity(0.75))
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 5)

                // Tab rows
                VStack(spacing: 4) {
                    ForEach(baseTabs) { tab in
                        WSurfSidebarRow(tab: tab, isActive: activeTabID == tab.id, compact: true)
                    }

                    // Animated 4th row or subtle drop slot
                    ZStack(alignment: .top) {
                        if newTabSlotHint > 0.01 && newTabProgress < 0.8 {
                            RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                                .fill(Brand.accentWash.opacity(newTabSlotHint))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                                        .strokeBorder(
                                            Brand.accent.opacity(0.42 * newTabSlotHint),
                                            style: StrokeStyle(lineWidth: 1, dash: [3.5, 3])
                                        )
                                )
                                .frame(height: 27)
                        }

                        if newTabProgress > 0.01 {
                            WSurfSidebarRow(
                                tab: newTab,
                                isActive: activeTabID == newTab.id,
                                isUnseen: newTabUnseen,
                                revealPulse: newTabRevealPulse,
                                isHovered: newTabHovered,
                                compact: true
                            )
                            .opacity(min(1, newTabProgress * 1.25))
                            .offset(y: CGFloat(-6 * (1 - newTabProgress)))
                        }
                    }
                    .frame(height: 27)
                }
                .padding(.horizontal, 6)

                Spacer(minLength: 8)

                // Bottom bar (SidebarProfileControl + SidebarSpaceSwitcher + Settings)
                HStack(spacing: 3) {
                    Image(systemName: "person")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Brand.muted)
                        .frame(width: 22, height: 22)

                    Spacer(minLength: 2)

                    HStack(spacing: 2) {
                        SpaceDotView(symbol: "house", isCurrent: false, size: 21)
                        SpaceDotView(symbol: "briefcase", isCurrent: true, isShared: true, size: 21, pulseStrength: spacePulse)
                        SpaceDotView(symbol: "book", isCurrent: false, size: 21)
                    }

                    Spacer(minLength: 2)

                    Image(systemName: "gearshape")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Brand.muted)
                        .frame(width: 22, height: 22)
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 9)
            }
            .frame(width: sidebarWidth)
            .background(Brand.sidebar)

            // Main content column (ContentNavBar + LoomPageCanvas)
            VStack(spacing: 0) {
                HStack(spacing: 4) {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Brand.muted)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Brand.tertiary.opacity(0.6))
                    }
                    .padding(.leading, 4)

                    WSurfAddressPill(domain: domain, height: 26, compact: true)

                    Image(systemName: "sidebar.right")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Brand.muted)
                        .padding(.trailing, 4)
                }
                .padding(.horizontal, 4)
                .frame(height: 38)

                pageContent()
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.black.opacity(0.06), lineWidth: 0.6)
                    )
                    .shadow(color: Color.black.opacity(0.06), radius: 5, y: 1.5)
                    .padding(.leading, 2)
                    .padding(.trailing, 6)
                    .padding(.bottom, 6)
            }
            .background(Brand.windowChrome)
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.black.opacity(0.11), lineWidth: 0.7)
        )
        .shadow(color: Color.black.opacity(isFront ? 0.12 : 0.08), radius: isFront ? 22 : 16, y: isFront ? 10 : 6)
        .shadow(color: Color.black.opacity(0.05), radius: 4, y: 1)
    }
}

// MARK: - Synthetic Neutral Web Pages for Demo B (Micro Window — Out and Back)

/// Responsive Layout Reference page that adapts gracefully from full window to compact Micro Window.
struct LayoutReferencePage: View {
    let isCompact: Bool

    private let specs: [(String, String, String)] = [
        ("Page spacing", "6 pt", "Inset around canvas"),
        ("Toolbar height", "44 pt", "Top & Micro bar"),
        ("Corner radius", "12 pt", "Continuous squircle"),
        ("Row height", "30 pt", "Sidebar standard"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: isCompact ? 9 : 14) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("MEADOW UI · REFERENCE")
                        .font(.system(size: isCompact ? 8 : 9, weight: .bold))
                        .tracking(0.8)
                        .foregroundStyle(Brand.accent)
                    Text("Layout Reference")
                        .font(.system(size: isCompact ? 15 : 20, weight: .bold))
                        .foregroundStyle(Brand.ink)
                }
                Spacer()
                Text("v2.4")
                    .font(.system(size: isCompact ? 9 : 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Brand.accent)
                    .padding(.horizontal, 7.5)
                    .padding(.vertical, 3)
                    .background(Brand.accentWash, in: Capsule())
            }

            // Visual 12-column rhythm preview bar
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("Grid cadence")
                        .font(.system(size: isCompact ? 9.5 : 10.5, weight: .semibold))
                        .foregroundStyle(Brand.muted)
                    Spacer()
                    Text("12 cols · 16 pt gutter")
                        .font(.system(size: isCompact ? 8.5 : 9.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(Brand.tertiary)
                }

                HStack(spacing: isCompact ? 3.5 : 5) {
                    ForEach(0..<12, id: \.self) { i in
                        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                            .fill((i == 0 || i == 1 || i == 10 || i == 11) ? Brand.accent.opacity(0.24) : Brand.accent.opacity(0.11))
                            .frame(height: isCompact ? 26 : 42)
                    }
                }
                .padding(isCompact ? 6 : 8)
                .background(Color(hex: 0xFAFAFC), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Brand.line.opacity(0.65), lineWidth: 0.6)
                )
            }

            // Spec rows (2-column grid when wide, clean stacked list when compact!)
            if isCompact {
                VStack(spacing: 5.5) {
                    ForEach(Array(specs.enumerated()), id: \.offset) { _, row in
                        HStack {
                            Text(row.0)
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(Brand.ink)
                            Spacer()
                            Text(row.1)
                                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(Brand.accent)
                                .padding(.horizontal, 6.5)
                                .padding(.vertical, 2)
                                .background(Brand.accentWash, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(Color(hex: 0xFAFAFC), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(Brand.line.opacity(0.6), lineWidth: 0.6)
                        )
                    }
                }
            } else {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                    ForEach(Array(specs.enumerated()), id: \.offset) { _, row in
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                Text(row.0)
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(Brand.ink)
                                Spacer()
                                Text(row.1)
                                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                                    .foregroundStyle(Brand.accent)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2.5)
                                    .background(Brand.accentWash, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                            }
                            Text(row.2)
                                .font(.system(size: 10.5, weight: .regular))
                                .foregroundStyle(Brand.muted)
                        }
                        .padding(12)
                        .background(Color(hex: 0xFAFAFC), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(Brand.line.opacity(0.7), lineWidth: 0.6)
                        )
                    }
                }

                // Extra editorial note block visible in normal window
                VStack(alignment: .leading, spacing: 6) {
                    Text("Window Chrome Guidance")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Brand.ink)
                    Text("Keep reference pages legible at compact widths so metrics remain readable while floating beside working drafts.")
                        .font(.system(size: 11, weight: .regular))
                        .foregroundStyle(Brand.muted)
                        .lineSpacing(2.5)
                }
                .padding(13)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Brand.ground.opacity(0.72), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }

            Spacer(minLength: 0)
        }
        .padding(isCompact ? 14 : 22)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Brand.surface)
    }
}

/// Working document revealed in the main window while Layout Reference floats in the Micro Window.
struct ProjectBriefPage: View {
    private let tasks: [(String, Bool)] = [
        ("Confirm 6 pt page canvas inset", true),
        ("Check 12-column responsive gutters", true),
        ("Verify compact toolbar rhythm", false),
        ("Publish updated web layout notes", false),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text("AUTUMN STUDIO · WORKING DRAFT")
                    .font(.system(size: 9, weight: .bold))
                    .tracking(0.8)
                    .foregroundStyle(Brand.muted)
                Text("Project Brief")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(Brand.ink)
            }

            Text("Compare spacing and corner values against the reference sheet before finalizing the print and web layouts.")
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(Brand.muted)
                .lineSpacing(3)
                .frame(maxWidth: 340, alignment: .leading)

            VStack(alignment: .leading, spacing: 8) {
                Text("Review Checklist")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Brand.ink)

                ForEach(Array(tasks.enumerated()), id: \.offset) { _, item in
                    HStack(spacing: 9) {
                        Image(systemName: item.1 ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(item.1 ? Brand.accent : Brand.lineStrong)
                        Text(item.0)
                            .font(.system(size: 11.5, weight: item.1 ? .regular : .medium))
                            .foregroundStyle(item.1 ? Brand.muted : Brand.ink)
                            .strikethrough(item.1, color: Brand.tertiary)
                        Spacer()
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 8)
                    .background(Color(hex: 0xFAFAFC), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Brand.line.opacity(0.65), lineWidth: 0.6)
                    )
                }
            }

            Spacer(minLength: 0)
        }
        .padding(22)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Brand.surface)
    }
}

// MARK: - Demo B: Micro Window Walkthrough (8.50s, 16:10, Out and Back, Seamless Loop)

struct MicroDemoView: View {
    let t: Double

    static let duration: Double = 8.5

    private let tabs: [TabSpec] = [
        TabSpec(id: "brief", title: "Project Brief", domain: "brief.meadow.example", symbol: "doc.text"),
        TabSpec(id: "layout", title: "Layout Reference", domain: "docs.meadow.example", symbol: "ruler"),
        TabSpec(id: "spec", title: "Component Spec", domain: "spec.meadow.example", symbol: "square.grid.2x2"),
        TabSpec(id: "notes", title: "Meeting Notes", domain: "notes.meadow.example", symbol: "note.text"),
    ]

    // Main window resting vs yielded geometry
    private let mainW: CGFloat = 728
    private let mainH: CGFloat = 504
    private let sidebarW: CGFloat = 192

    // Micro Window compact geometry (exact 4:3 compact ratio echoing MicroWindowMetrics.defaultSize 560x420)
    private let microW: CGFloat = 356
    private let microH: CGFloat = 282

    var body: some View {
        // Phase 1: Pointer moves to MicroWindowBadge (arrow.up.forward.square) in normal toolbar (0.65s -> 1.40s)
        let moveOutCur = Anim.easeInOutCubic(Anim.progress(t, start: 0.60, end: 1.32))
        let outBadgeHover = Anim.easeOutCubic(Anim.progress(t, start: 1.18, end: 1.38))
            * (1 - Anim.easeOutCubic(Anim.progress(t, start: 1.92, end: 2.08)))
        let outTooltip = Anim.easeOutCubic(Anim.progress(t, start: 1.28, end: 1.46))
            * (1 - Anim.easeOutCubic(Anim.progress(t, start: 1.88, end: 2.02)))
        let clickOut = Anim.clickPulse(t, at: 1.88)
        let rippleOut = Anim.progress(t, start: 1.88, end: 2.30)

        // Phase 2: Page moves OUT to Micro Window (1.96s -> 2.86s)
        let popOut = Anim.gentleSpring(Anim.progress(t, start: 1.96, end: 2.86))
        // Phase 6: Page moves BACK to Main Window (6.52s -> 7.42s)
        let popBack = Anim.gentleSpring(Anim.progress(t, start: 6.52, end: 7.42))

        // Unified "is out in Micro Window" factor (0 -> 1 -> 0)
        let microPresence = Anim.clamp(popOut - popBack)
        let isOut = microPresence > 0.02

        // Main window shifts gently left while Micro Window floats on the right
        let mainCenterX = Anim.lerp(CGFloat(480), CGFloat(398), microPresence)
        let mainCenterY = Anim.lerp(CGFloat(302), CGFloat(308), microPresence)
        let mainOriginX = mainCenterX - mainW / 2
        let mainOriginY = mainCenterY - mainH / 2

        // Main window canvas center (origin & return destination of the flying Micro Window)
        let canvasRectCenter = CGPoint(
            x: mainOriginX + sidebarW + (mainW - sidebarW) / 2,
            y: mainOriginY + 42 + (mainH - 48) / 2
        )
        let microRestCenter = CGPoint(x: 742, y: 294)

        // Smooth morph path between main window canvas and compact floating Micro Window
        let morphT: Double = t < 5.0 ? popOut : (1 - popBack)
        let currentMicroW = Anim.lerp(mainW - sidebarW - 10, microW, morphT)
        let currentMicroH = Anim.lerp(mainH - 50, microH, morphT)
        let microCenter: CGPoint = {
            if t < 5.0 {
                let ctrl = CGPoint(x: (canvasRectCenter.x + microRestCenter.x) / 2 + 24, y: min(canvasRectCenter.y, microRestCenter.y) - 34)
                return Anim.quadBezier(canvasRectCenter, ctrl, microRestCenter, popOut)
            } else {
                let ctrl = CGPoint(x: (canvasRectCenter.x + microRestCenter.x) / 2 + 16, y: min(canvasRectCenter.y, microRestCenter.y) - 26)
                return Anim.quadBezier(microRestCenter, ctrl, canvasRectCenter, popBack)
            }
        }()

        // Main window page switches cleanly underneath to Project Brief once popOut starts
        let mainShowsBrief = Anim.easeOutCubic(Anim.progress(t, start: 2.02, end: 2.38))
            * (1 - Anim.easeOutCubic(Anim.progress(t, start: 7.12, end: 7.42)))
        let rowMarkedInMicro = t >= 2.02 && t < 7.28
        let microBadgeAccent = Anim.easeOutCubic(Anim.progress(t, start: 2.05, end: 2.40))
            * (1 - Anim.easeOutCubic(Anim.progress(t, start: 2.85, end: 3.45)))

        // Phase 3 & 4: MicroBar auto-hides (3.30s -> 3.75s), then slides back down on top-edge hover (4.95s -> 5.40s)
        let barInitialHide = Anim.easeInOutCubic(Anim.progress(t, start: 3.32, end: 3.76))
        let barHoverReveal = Anim.easeOutCubic(Anim.progress(t, start: 4.92, end: 5.36))
        let barHideOnReturn = Anim.easeOutCubic(Anim.progress(t, start: 6.52, end: 6.72))
        let microBarShown = Anim.clamp((1 - barInitialHide + barHoverReveal) * (1 - barHideOnReturn))

        // Phase 5: Pointer reveals MicroBar & hovers Move Back to Main Window (arrow.down.backward.square)
        let curToMicroTop = Anim.easeInOutCubic(Anim.progress(t, start: 4.55, end: 5.08))
        let curToBackBtn = Anim.easeInOutCubic(Anim.progress(t, start: 5.20, end: 5.64))
        let backBadgeHover = Anim.easeOutCubic(Anim.progress(t, start: 5.48, end: 5.70))
            * (1 - Anim.easeOutCubic(Anim.progress(t, start: 6.46, end: 6.62)))
        let backTooltip = Anim.easeOutCubic(Anim.progress(t, start: 5.58, end: 5.76))
            * (1 - Anim.easeOutCubic(Anim.progress(t, start: 6.42, end: 6.56)))
        let clickBack = Anim.clickPulse(t, at: 6.42)
        let rippleBack = Anim.progress(t, start: 6.42, end: 6.84)

        // Exact address bar MicroWindowBadge target coordinates
        // Right column width = mainW - sidebarW = 536; centered pill width = 340 -> pillRight = mainOriginX + sidebarW + 268 + 170
        // Inside pill: padding 7 + slider(18) + spacing 4 + half badge(11) = 40 from pillRight -> +398 from sidebar edge
        let outBtnPos = CGPoint(x: mainOriginX + sidebarW + 398, y: mainOriginY + 21)

        // In Micro Window settled at (742, 294), width=356, height=282 -> top=153, left=564
        // Right side of MicroBar: trailing 6 + floatBtn(24) + gap 5 + pillRight -> inside compact pill: padding 6 + slider(16) + gap 3 + half badge(10) = 35
        // Total from microRight = 6 + 24 + 5 + 35 = 70 -> from microLeft = 356 - 70 = 286
        let microTopY = microRestCenter.y - microH / 2
        let microLeftX = microRestCenter.x - microW / 2
        let microRevealPos = CGPoint(x: microLeftX + 195, y: microTopY + 8)
        let backBtnPos = CGPoint(x: microLeftX + 286, y: microTopY + 17)

        // Compute continuous pointer trajectory across the whole 8.5s walkthrough
        let cursorStart = CGPoint(x: 420, y: 240)
        let cursorPos: CGPoint = {
            if t < 4.55 {
                let ctrl = CGPoint(x: 476, y: 118)
                return Anim.quadBezier(cursorStart, ctrl, outBtnPos, moveOutCur)
            } else if t < 5.20 {
                let ctrl = CGPoint(x: 632, y: 92)
                return Anim.quadBezier(outBtnPos, ctrl, microRevealPos, curToMicroTop)
            } else {
                let ctrl = CGPoint(x: 808, y: 155)
                return Anim.quadBezier(microRevealPos, ctrl, backBtnPos, curToBackBtn)
            }
        }()

        let cursorOpacity: Double = {
            let fadeIn = Anim.easeOutCubic(Anim.progress(t, start: 0.35, end: 0.62))
            let dipMiddle = 1 - Anim.easeOutCubic(Anim.progress(t, start: 2.28, end: 2.60))
                + Anim.easeOutCubic(Anim.progress(t, start: 4.42, end: 4.74))
            let fadeOut = 1 - Anim.easeOutCubic(Anim.progress(t, start: 7.00, end: 7.45))
            return Anim.clamp(fadeIn * dipMiddle * fadeOut)
        }()

        // Subtle curved motion indicator during flight (pop-out & return)
        let flightRibbonAlpha =
            (Anim.easeOutCubic(Anim.progress(t, start: 2.00, end: 2.24)) * (1 - Anim.easeOutCubic(Anim.progress(t, start: 2.68, end: 2.95))))
            + (Anim.easeOutCubic(Anim.progress(t, start: 6.56, end: 6.76)) * (1 - Anim.easeOutCubic(Anim.progress(t, start: 7.18, end: 7.45))))

        ZStack(alignment: .topLeading) {
            StageBackdrop()

            // Normal Main WSurf Browser Window
            MainWSurfWindow(
                width: mainW,
                height: mainH,
                sidebarWidth: sidebarW,
                tabs: tabs,
                activeTabID: mainShowsBrief > 0.3 ? "brief" : "layout",
                inMicroTabID: rowMarkedInMicro ? "layout" : nil,
                microBadgeAccent: microBadgeAccent,
                domain: mainShowsBrief > 0.3 ? tabs[0].domain : tabs[1].domain,
                isFront: microPresence < 0.35,
                microOutHover: outBadgeHover,
                microOutPressed: clickOut,
                pageContent: {
                    ZStack {
                        LayoutReferencePage(isCompact: false)
                            .opacity(1 - mainShowsBrief)
                        ProjectBriefPage()
                            .opacity(mainShowsBrief)
                    }
                }
            )
            .position(x: mainCenterX, y: mainCenterY)

            // Subtle vector arc showing motion path during pop-out / return
            if flightRibbonAlpha > 0.01 {
                let p0 = outBtnPos
                let p1 = CGPoint(x: microRestCenter.x - microW / 2 + 12, y: microRestCenter.y - microH / 2 + 18)
                let ctrl = CGPoint(x: (p0.x + p1.x) / 2 + 18, y: min(p0.y, p1.y) - 34)
                QuadArcShape(p0: p0, c: ctrl, p1: p1)
                    .stroke(
                        Brand.accent.opacity(0.45 * flightRibbonAlpha),
                        style: StrokeStyle(lineWidth: 1.75, lineCap: .round, dash: [4.5, 4.5])
                    )
            }

            // Compact Floating Micro Window (exact MicroWindowView + MicroShell + MicroBar)
            if isOut {
                MicroWindowChrome(
                    width: currentMicroW,
                    height: currentMicroH,
                    barShown: microBarShown,
                    domain: tabs[1].domain,
                    backHover: backBadgeHover,
                    backPressed: clickBack,
                    morphFraction: morphT
                )
                .opacity(Anim.clamp(microPresence * 3.5))
                .position(microCenter)
            }

            // Real WSurf Tooltip: "Move to Micro Window"
            if outTooltip > 0.01 {
                MacTooltip(text: "Move to Micro Window", shortcut: "⇧⌥⌘N")
                    .opacity(outTooltip)
                    .offset(y: CGFloat(4 * (1 - outTooltip)))
                    .position(x: outBtnPos.x - 16, y: outBtnPos.y + 30)
            }

            // Real WSurf Tooltip: "Move Back to Main Window" (positioned cleanly above MicroBar so page content stays unobstructed)
            if backTooltip > 0.01 {
                MacTooltip(text: "Move Back to Main Window", shortcut: "⇧⌥⌘N")
                    .opacity(backTooltip)
                    .offset(y: CGFloat(-4 * (1 - backTooltip)))
                    .position(x: backBtnPos.x - 42, y: microTopY - 18)
            }

            // Pointer
            if cursorOpacity > 0.005 {
                MacCursor(
                    position: cursorPos,
                    opacity: cursorOpacity,
                    pressed: max(clickOut, clickBack),
                    ripple: max(rippleOut, rippleBack)
                )
            }
        }
        .frame(width: 960, height: 600)
        .clipped()
    }
}

struct MainWSurfWindow<PageContent: View>: View {
    let width: CGFloat
    let height: CGFloat
    let sidebarWidth: CGFloat
    let tabs: [TabSpec]
    let activeTabID: String
    let inMicroTabID: String?
    let microBadgeAccent: Double
    let domain: String
    let isFront: Bool
    let microOutHover: Double
    let microOutPressed: Double
    @ViewBuilder let pageContent: () -> PageContent

    var body: some View {
        HStack(spacing: 0) {
            // Sidebar
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 0) {
                    TrafficLights(active: isFront, size: 9.5, spacing: 6)
                    Spacer(minLength: 8)
                    HStack(spacing: 6) {
                        Image(systemName: "sidebar.left")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Brand.muted)
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Brand.muted)
                        Image(systemName: "folder.badge.plus")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Brand.muted)
                    }
                }
                .padding(.horizontal, 12)
                .frame(height: 42)

                Text("WORKSPACE")
                    .font(.system(size: 9, weight: .bold))
                    .tracking(0.6)
                    .foregroundStyle(Brand.tertiary)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 6)

                VStack(spacing: 4) {
                    ForEach(tabs) { tab in
                        WSurfSidebarRow(
                            tab: tab,
                            isActive: activeTabID == tab.id,
                            isInMicro: inMicroTabID == tab.id,
                            microBadgeAccent: inMicroTabID == tab.id ? microBadgeAccent : 0,
                            compact: false
                        )
                    }
                }
                .padding(.horizontal, 8)

                Spacer(minLength: 8)

                // Bottom bar
                HStack(spacing: 4) {
                    Image(systemName: "person")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Brand.muted)
                        .frame(width: 24, height: 24)

                    Spacer(minLength: 4)

                    HStack(spacing: 3) {
                        SpaceDotView(symbol: "briefcase", isCurrent: true, size: 22)
                        SpaceDotView(symbol: "book", isCurrent: false, size: 22)
                    }

                    Spacer(minLength: 4)

                    Image(systemName: "arrow.down")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Brand.muted)
                        .frame(width: 22, height: 22)
                    Image(systemName: "gearshape")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Brand.muted)
                        .frame(width: 22, height: 22)
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
            }
            .frame(width: sidebarWidth)
            .background(Brand.sidebar)

            // Toolbar + Page Canvas
            VStack(spacing: 0) {
                ZStack {
                    HStack(spacing: 0) {
                        HStack(spacing: 8) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Brand.muted)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Brand.tertiary.opacity(0.55))
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(Brand.muted)
                        }
                        .padding(.leading, 12)

                        Spacer()

                        Image(systemName: "sidebar.right")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Brand.muted)
                            .padding(.trailing, 12)
                    }

                    WSurfAddressPill(
                        domain: domain,
                        height: 30,
                        compact: false,
                        showsMicroOut: true,
                        showsMicroBack: false,
                        microHover: microOutHover,
                        microPressed: microOutPressed
                    )
                    .frame(width: 340)
                }
                .frame(height: 42)

                pageContent()
                    .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .strokeBorder(Color.black.opacity(0.065), lineWidth: 0.6)
                    )
                    .shadow(color: Color.black.opacity(0.06), radius: 5, y: 1.5)
                    .padding(.leading, 2)
                    .padding(.trailing, 6)
                    .padding(.bottom, 6)
            }
            .background(Brand.windowChrome)
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .strokeBorder(Color.black.opacity(0.11), lineWidth: 0.7)
        )
        .shadow(color: Color.black.opacity(isFront ? 0.13 : 0.08), radius: isFront ? 24 : 16, y: isFront ? 10 : 6)
        .shadow(color: Color.black.opacity(0.05), radius: 4, y: 1)
    }
}

/// Authentic WSurf Micro Window (WSurf/UI/Shell/Micro/MicroWindowView.swift + MicroShell.swift + MicroBar.swift).
struct MicroWindowChrome: View {
    let width: CGFloat
    let height: CGFloat
    let barShown: Double
    let domain: String
    let backHover: Double
    let backPressed: Double
    let morphFraction: Double

    private let barH: CGFloat = 36

    var body: some View {
        ZStack(alignment: .top) {
            // Full-bleed single page, no sidebar or tab bar
            LayoutReferencePage(isCompact: morphFraction > 0.45)
                .padding(.top, CGFloat(barShown) * 24)

            // Sliding MicroBar (slides down from y = -44 to y = 0 on pointer at top)
            HStack(spacing: 5) {
                TrafficLights(active: true, size: 8.5, spacing: 5.5)
                    .padding(.leading, 8)

                HStack(spacing: 4) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(Brand.muted)
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Brand.muted)
                }

                WSurfAddressPill(
                    domain: domain,
                    height: 25,
                    compact: true,
                    showsMicroOut: false,
                    showsMicroBack: true,
                    microHover: backHover,
                    microPressed: backPressed
                )

                // Float on Top button (MicroBar.swift:45 — square.3.layers.3d.top.filled)
                ZStack {
                    RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                        .fill(Brand.accentWash)
                        .frame(width: 24, height: 22)
                    Image(systemName: "square.3.layers.3d.top.filled")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Brand.accent)
                }
                .padding(.trailing, 6)
            }
            .frame(height: barH)
            .background(Color(hex: 0xF4F4F8))
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(Color.black.opacity(0.09))
                    .frame(height: 0.6)
            }
            .offset(y: Anim.lerp(-barH - 6, 0, barShown))
            .opacity(Anim.clamp(barShown * 1.4))
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.black.opacity(0.13), lineWidth: 0.75)
        )
        .shadow(color: Color.black.opacity(0.22 * morphFraction + 0.04), radius: 26 * morphFraction + 6, y: 12 * morphFraction + 2)
        .shadow(color: Brand.accent.opacity(0.06 * morphFraction), radius: 12, y: 4)
    }
}

// MARK: - Canonical Tandem Mark & Dock Finish Assets

/// Exact canonical Tandem mark geometry from wsurf.app/design-system/assets/Mark/mark-tight.svg
/// (viewBox: 96.82 142.77 815.36 727.96). Zero external files required.
struct TandemLeadShape: Shape {
    func path(in rect: CGRect) -> Path {
        let minX: CGFloat = 96.82
        let minY: CGFloat = 142.77
        let vbW: CGFloat = 815.36
        let vbH: CGFloat = 727.96
        let scale = min(rect.width / vbW, rect.height / vbH)
        let ox = rect.minX + (rect.width - vbW * scale) * 0.5
        let oy = rect.minY + (rect.height - vbH * scale) * 0.5
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: ox + (x - minX) * scale, y: oy + (y - minY) * scale)
        }
        var p = Path()
        p.move(to: pt(459.01, 843.44))
        p.addArc(center: pt(461.57, 833.77), radius: 10.0 * scale,
                 startAngle: .degrees(104.81), endAngle: .degrees(-141.23), clockwise: false)
        p.addArc(center: pt(279.67, 687.87), radius: 223.18 * scale,
                 startAngle: .degrees(38.73), endAngle: .degrees(-106.73), clockwise: true)
        p.addArc(center: pt(212.54, 464.56), radius: 10.0 * scale,
                 startAngle: .degrees(73.28), endAngle: .degrees(-172.86), clockwise: false)
        p.addArc(center: pt(548.20, 506.75), radius: 348.30 * scale,
                 startAngle: .degrees(-172.84), endAngle: .degrees(104.84), clockwise: false)
        p.closeSubpath()
        return p
    }
}

struct TandemFollowerShape: Shape {
    func path(in rect: CGRect) -> Path {
        let minX: CGFloat = 96.82
        let minY: CGFloat = 142.77
        let vbW: CGFloat = 815.36
        let vbH: CGFloat = 727.96
        let scale = min(rect.width / vbW, rect.height / vbH)
        let ox = rect.minX + (rect.width - vbW * scale) * 0.5
        let oy = rect.minY + (rect.height - vbH * scale) * 0.5
        let cx = ox + (279.68 - minX) * scale
        let cy = oy + (687.87 - minY) * scale
        let r = 167.18 * scale
        var p = Path()
        p.addEllipse(in: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
        return p
    }
}

struct TandemMarkView: View {
    var leadColor: Color = Brand.accent
    var followerColor: Color = Brand.mint

    var body: some View {
        ZStack {
            TandemLeadShape().fill(leadColor)
            TandemFollowerShape().fill(followerColor)
        }
        .aspectRatio(815.36 / 727.96, contentMode: .fit)
    }
}

@MainActor
enum DockFinishArtwork {
    struct Finish: Identifiable {
        let id: String
        let label: String
        let file: String
        let bgTop: UInt32
        let bgBot: UInt32
        let lead: UInt32
        let follower: UInt32
        let border: UInt32
    }

    static let all: [Finish] = [
        Finish(id: "anodized", label: "Anodized", file: "metal.png", bgTop: 0x263252, bgBot: 0x161E34, lead: 0x7A72FF, follower: 0x2FD9AA, border: 0x6A7AA6),
        Finish(id: "steel", label: "Steel", file: "steel.png", bgTop: 0xE2E6EC, bgBot: 0xC8CFD9, lead: 0x4A5B72, follower: 0x7F90A4, border: 0x8F9AA8),
        Finish(id: "copper", label: "Copper", file: "copper.png", bgTop: 0x3D3238, bgBot: 0x292125, lead: 0xE29B76, follower: 0xCBB195, border: 0xB38368),
        Finish(id: "light", label: "Light", file: "light.png", bgTop: 0xFFFFFF, bgBot: 0xF1F1F5, lead: 0x3B1FD1, follower: 0x14C79A, border: 0xDCDCE3),
        Finish(id: "dark", label: "Dark", file: "dark.png", bgTop: 0x222227, bgBot: 0x121216, lead: 0x6D55FF, follower: 0x2FE0B2, border: 0x383842),
        Finish(id: "mono", label: "Mono", file: "mono.png", bgTop: 0x242428, bgBot: 0x141418, lead: 0xF2F2F5, follower: 0xF2F2F5, border: 0x45454E),
    ]

    private static var cache: [String: NSImage] = [:]
    private static var loaded = false

    static func image(for file: String) -> NSImage? {
        if !loaded {
            loaded = true
            let candidates: [URL] = {
                var urls: [URL] = []
                let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                urls.append(cwd.appendingPathComponent("wsurf.app/design-system/assets/Dock"))
                let exe = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
                urls.append(exe.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                    .appendingPathComponent("wsurf.app/design-system/assets/Dock"))
                return urls
            }()
            for dir in candidates where FileManager.default.fileExists(atPath: dir.path) {
                for f in all {
                    let path = dir.appendingPathComponent(f.file).path
                    if let img = NSImage(contentsOfFile: path) {
                        cache[f.file] = img
                    }
                }
                if !cache.isEmpty { break }
            }
        }
        return cache[file]
    }
}

struct DockFinishTile: View {
    let finish: DockFinishArtwork.Finish
    var size: CGFloat = 28

    var body: some View {
        if let nsImg = DockFinishArtwork.image(for: finish.file) {
            Image(nsImage: nsImg)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: size, height: size)
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color(hex: finish.bgTop), Color(hex: finish.bgBot)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                TandemMarkView(leadColor: Color(hex: finish.lead), followerColor: Color(hex: finish.follower))
                    .frame(width: size * 0.66, height: size * 0.60)
            }
            .frame(width: size, height: size)
            .overlay(
                RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                    .strokeBorder(Color(hex: finish.border).opacity(0.6), lineWidth: 0.7)
            )
        }
    }
}

// MARK: - Hero Demo Palettes (Exact WSurf ThemeCatalog.swift sRGB values)

struct RGBColor {
    let r: Double
    let g: Double
    let b: Double

    init(_ hex: UInt32) {
        self.r = Double((hex >> 16) & 0xFF) / 255.0
        self.g = Double((hex >> 8) & 0xFF) / 255.0
        self.b = Double(hex & 0xFF) / 255.0
    }

    init(r: Double, g: Double, b: Double) {
        self.r = r; self.g = g; self.b = b
    }

    var color: Color { Color(.sRGB, red: r, green: g, blue: b, opacity: 1) }

    func opacity(_ a: Double) -> Color {
        Color(.sRGB, red: r, green: g, blue: b, opacity: a)
    }

    static func lerp(_ a: RGBColor, _ b: RGBColor, _ t: Double) -> RGBColor {
        let u = Anim.clamp(t)
        return RGBColor(
            r: a.r + (b.r - a.r) * u,
            g: a.g + (b.g - a.g) * u,
            b: a.b + (b.b - a.b) * u
        )
    }
}

struct HeroThemePalette {
    let name: String
    let window: RGBColor
    let sidebar: RGBColor
    let surface: RGBColor
    let pageBg: RGBColor
    let cardBg: RGBColor
    let line: RGBColor
    let ink: RGBColor
    let muted: RGBColor
    let tertiary: RGBColor
    let accent: RGBColor
    let activeRowBg: RGBColor
    let activeRowInk: RGBColor
    let isDark: Double

    static let wsurfDay = HeroThemePalette(
        name: "WSurf Day",
        window: RGBColor(0xF7F7FA), sidebar: RGBColor(0xEFEEF6), surface: RGBColor(0xFFFFFF),
        pageBg: RGBColor(0xFFFFFF), cardBg: RGBColor(0xF7F7FA), line: RGBColor(0xD4D4DC),
        ink: RGBColor(0x1D1D1F), muted: RGBColor(0x636366), tertiary: RGBColor(0x8E8E93),
        accent: RGBColor(0x3B1FD1), activeRowBg: RGBColor(0x1D1D1F), activeRowInk: RGBColor(0xF5F5F7),
        isDark: 0
    )

    static let nordDark = HeroThemePalette(
        name: "Nord Dark",
        window: RGBColor(0x3B4252), sidebar: RGBColor(0x2E3440), surface: RGBColor(0x434C5E),
        pageBg: RGBColor(0x292E39), cardBg: RGBColor(0x353C4A), line: RGBColor(0x4C566A),
        ink: RGBColor(0xECEFF4), muted: RGBColor(0xB8C2D4), tertiary: RGBColor(0x8894A8),
        accent: RGBColor(0x88C0D0), activeRowBg: RGBColor(0x4C566A), activeRowInk: RGBColor(0xECEFF4),
        isDark: 1
    )

    static let catppuccin = HeroThemePalette(
        name: "Catppuccin",
        window: RGBColor(0x1E1E2E), sidebar: RGBColor(0x181825), surface: RGBColor(0x313244),
        pageBg: RGBColor(0x1A1A28), cardBg: RGBColor(0x262638), line: RGBColor(0x45475A),
        ink: RGBColor(0xCDD6F4), muted: RGBColor(0xA6ADC8), tertiary: RGBColor(0x7F849C),
        accent: RGBColor(0xCBA6F7), activeRowBg: RGBColor(0x313244), activeRowInk: RGBColor(0xCDD6F4),
        isDark: 1
    )

    static let rosePine = HeroThemePalette(
        name: "Rosé Pine",
        window: RGBColor(0x1F1D2E), sidebar: RGBColor(0x191724), surface: RGBColor(0x26233A),
        pageBg: RGBColor(0x1B1928), cardBg: RGBColor(0x26233A), line: RGBColor(0x403D52),
        ink: RGBColor(0xE0DEF4), muted: RGBColor(0xABA7C4), tertiary: RGBColor(0x7D7998),
        accent: RGBColor(0xC4A7E7), activeRowBg: RGBColor(0x2E2A45), activeRowInk: RGBColor(0xE0DEF4),
        isDark: 1
    )

    static let dracula = HeroThemePalette(
        name: "Dracula",
        window: RGBColor(0x282A36), sidebar: RGBColor(0x21222C), surface: RGBColor(0x44475A),
        pageBg: RGBColor(0x1E2029), cardBg: RGBColor(0x2F3242), line: RGBColor(0x44475A),
        ink: RGBColor(0xF8F8F2), muted: RGBColor(0xB8BED4), tertiary: RGBColor(0x8289A8),
        accent: RGBColor(0xBD93F9), activeRowBg: RGBColor(0x44475A), activeRowInk: RGBColor(0xF8F8F2),
        isDark: 1
    )

    static func lerp(_ a: HeroThemePalette, _ b: HeroThemePalette, _ t: Double) -> HeroThemePalette {
        let u = Anim.clamp(t)
        return HeroThemePalette(
            name: u < 0.5 ? a.name : b.name,
            window: .lerp(a.window, b.window, u),
            sidebar: .lerp(a.sidebar, b.sidebar, u),
            surface: .lerp(a.surface, b.surface, u),
            pageBg: .lerp(a.pageBg, b.pageBg, u),
            cardBg: .lerp(a.cardBg, b.cardBg, u),
            line: .lerp(a.line, b.line, u),
            ink: .lerp(a.ink, b.ink, u),
            muted: .lerp(a.muted, b.muted, u),
            tertiary: .lerp(a.tertiary, b.tertiary, u),
            accent: .lerp(a.accent, b.accent, u),
            activeRowBg: .lerp(a.activeRowBg, b.activeRowBg, u),
            activeRowInk: .lerp(a.activeRowInk, b.activeRowInk, u),
            isDark: Anim.lerp(a.isDark, b.isDark, u)
        )
    }
}

// MARK: - Hero Flagship Demo (16.00s @ 60fps = 960 frames, 4 Acts, Seamless Loop)

struct HeroDemoView: View {
    let t: Double
    static let duration: Double = 16.0

    private let heroTabs: [TabSpec] = [
        TabSpec(id: "studio", title: "Studio Overview", domain: "studio.fieldguide.example", symbol: "square.grid.2x2"),
        TabSpec(id: "tokens", title: "Design Tokens", domain: "tokens.meadow.example", symbol: "swatchpalette"),
        TabSpec(id: "notes", title: "Release Notes", domain: "notes.fieldguide.example", symbol: "doc.text"),
        TabSpec(id: "render", title: "Render Queue", domain: "app.meadow.example", symbol: "cpu"),
    ]

    private let syncBaseTabs: [TabSpec] = [
        TabSpec(id: "plan", title: "Site Plan", domain: "plan.fieldguide.example", symbol: "map"),
        TabSpec(id: "spec", title: "Material Spec", domain: "spec.fieldguide.example", symbol: "square.stack.3d.up"),
        TabSpec(id: "notes", title: "Lighting Notes", domain: "notes.fieldguide.example", symbol: "sun.max"),
    ]
    private let syncNewTab = TabSpec(id: "portal", title: "Client Portal", domain: "portal.fieldguide.example", symbol: "lock.rectangle")

    private func paletteAt(_ t: Double) -> HeroThemePalette {
        if t < 0.70 { return .wsurfDay }
        if t < 1.05 { return .lerp(.wsurfDay, .nordDark, Anim.easeInOutCubic(Anim.progress(t, start: 0.70, end: 1.05))) }
        if t < 1.70 { return .nordDark }
        if t < 2.05 { return .lerp(.nordDark, .catppuccin, Anim.easeInOutCubic(Anim.progress(t, start: 1.70, end: 2.05))) }
        if t < 2.75 { return .catppuccin }
        if t < 3.10 { return .lerp(.catppuccin, .rosePine, Anim.easeInOutCubic(Anim.progress(t, start: 2.75, end: 3.10))) }
        if t < 3.75 { return .rosePine }
        if t < 4.10 { return .lerp(.rosePine, .dracula, Anim.easeInOutCubic(Anim.progress(t, start: 3.75, end: 4.10))) }
        if t < 4.82 { return .dracula }
        if t < 5.22 { return .lerp(.dracula, .wsurfDay, Anim.easeInOutCubic(Anim.progress(t, start: 4.82, end: 5.22))) }
        return .wsurfDay
    }

    private func chapterInfo(_ t: Double) -> (index: Int, title: String, detail: String, isAssistant: Bool) {
        if t < 5.20 {
            let p = paletteAt(t)
            let mode: String
            if t < 2.15 {
                mode = "Standard Sidebar"
            } else if t < 3.85 {
                mode = "Minimal ⇧⌘M"
            } else if t < 4.95 {
                mode = "Micro ⌥⇧⌘N"
            } else {
                mode = "Standard Sidebar"
            }
            return (0, "Themes & Window Modes", "\(p.name) · \(mode)", false)
        } else if t < 8.80 {
            let detail: String
            if t < 6.28 {
                detail = "WK · WebKit Engine"
            } else if t < 7.50 {
                detail = "CR · Chromium Engine"
            } else {
                detail = "CR · Sleep inactive tabs · Free Memory"
            }
            return (1, "Dual Engines & Quiet Memory", detail, false)
        } else if t < 12.20 {
            let detail = t < 10.55 ? "Shared Space · Opt-in E2EE iCloud" : "Encrypted Vault · Host Match & Touch ID"
            return (2, "iCloud Sync & Encrypted Vault", detail, false)
        } else {
            let takenOver = t >= 14.28
            if t >= 15.55 {
                return (0, "Themes & Window Modes", "WSurf Day · Standard Sidebar", false)
            }
            return (
                3,
                "Native MCP v2 & Take Over",
                takenOver ? "Human Control · Reclaimed" : "Agent Micro Window · Blind Vault Fill",
                !takenOver
            )
        }
    }

    var body: some View {
        let palette = paletteAt(t)
        let chapter = chapterInfo(t)

        // Act visibility weights (clean smooth transitions with zero awkward mud)
        let act12Out = Anim.easeInOutCubic(Anim.progress(t, start: 8.55, end: 8.90))
        let act3In = Anim.easeInOutCubic(Anim.progress(t, start: 8.78, end: 9.15))
        let act3Out = Anim.easeInOutCubic(Anim.progress(t, start: 11.92, end: 12.28))
        let act3Vis = Anim.clamp(act3In * (1 - act3Out))

        let act4In = Anim.easeInOutCubic(Anim.progress(t, start: 12.15, end: 12.52))
        let primaryWinVis = Anim.clamp((1 - act12Out) + act4In)

        // Act 1 Window Mode morphing: Standard (0..2.10) -> Minimal (2.10..3.78) -> Micro (3.78..4.84) -> Standard (4.84..5.25)
        let toMinimal = Anim.easeInOutCubic(Anim.progress(t, start: 2.10, end: 2.55))
            * (1 - Anim.easeInOutCubic(Anim.progress(t, start: 3.78, end: 4.18)))
        let toMicro = Anim.easeInOutCubic(Anim.progress(t, start: 3.78, end: 4.24))
            * (1 - Anim.easeInOutCubic(Anim.progress(t, start: 4.82, end: 5.24)))

        // Dock finish pill visibility & active finish index in Act 1
        let dockPillIn = Anim.easeOutCubic(Anim.progress(t, start: 0.18, end: 0.50))
        let dockPillOut = Anim.easeInOutCubic(Anim.progress(t, start: 4.85, end: 5.18))
        let dockPillVis = Anim.clamp(dockPillIn * (1 - dockPillOut))
        let dockFinishIdx: Int = {
            if t < 1.05 { return 0 }
            if t < 1.80 { return 1 }
            if t < 2.55 { return 2 }
            if t < 3.30 { return 3 }
            if t < 4.05 { return 4 }
            return 5
        }()

        // Act 2 timings: WK -> CR toggle & Free Memory sleeping tabs
        let act2Engaged = Anim.easeInOutCubic(Anim.progress(t, start: 5.18, end: 5.52)) * (1 - act12Out)
        let act2CurIn = Anim.easeOutCubic(Anim.progress(t, start: 5.42, end: 5.72))
            * (1 - Anim.easeOutCubic(Anim.progress(t, start: 8.10, end: 8.42)))
        let act2ToWK = Anim.easeInOutCubic(Anim.progress(t, start: 5.55, end: 6.12))
        let wkHover = Anim.easeOutCubic(Anim.progress(t, start: 5.95, end: 6.14))
            * (1 - Anim.easeOutCubic(Anim.progress(t, start: 6.40, end: 6.58)))
        let wkClick = Anim.clickPulse(t, at: 6.28)
        let wkRipple = Anim.progress(t, start: 6.28, end: 6.72)
        let engineCR = Anim.easeOutCubic(Anim.progress(t, start: 6.30, end: 6.62)) * (1 - act12Out)

        let act2ToMem = Anim.easeInOutCubic(Anim.progress(t, start: 6.72, end: 7.32))
        let memHover = Anim.easeOutCubic(Anim.progress(t, start: 7.16, end: 7.36))
            * (1 - Anim.easeOutCubic(Anim.progress(t, start: 7.64, end: 7.82)))
        let memClick = Anim.clickPulse(t, at: 7.48)
        let memRipple = Anim.progress(t, start: 7.48, end: 7.90)
        let sleepProgress = Anim.easeOutCubic(Anim.progress(t, start: 7.52, end: 7.98)) * (1 - act12Out)

        // Act 4 timings: Agent Micro Window + Take Over + smooth return to Act 1 pose
        let agentPopIn = Anim.gentleSpring(Anim.progress(t, start: 12.28, end: 12.92))
        let agentReturn = Anim.easeInOutCubic(Anim.progress(t, start: 15.10, end: 15.82))
        let agentPresence = Anim.clamp(agentPopIn * (1 - agentReturn))

        let act4CurVis = Anim.easeOutCubic(Anim.progress(t, start: 13.30, end: 13.56))
            * (1 - Anim.easeOutCubic(Anim.progress(t, start: 14.78, end: 15.08)))
        let act4CurMove = Anim.easeInOutCubic(Anim.progress(t, start: 13.38, end: 14.08))
        let takeOverHover = Anim.easeOutCubic(Anim.progress(t, start: 13.94, end: 14.12))
            * (1 - Anim.easeOutCubic(Anim.progress(t, start: 14.34, end: 14.52)))
        let takeOverClick = Anim.clickPulse(t, at: 14.25)
        let takeOverRipple = Anim.progress(t, start: 14.25, end: 14.68)
        let humanTakeOver = Anim.easeOutCubic(Anim.progress(t, start: 14.26, end: 14.56))

        // Main window geometry smoothly responds to Act 1 (Standard/Minimal/Micro), Act 2 (Standard), and Act 4 (yield left -> return center)
        let winW: CGFloat = {
            if t < 5.30 {
                return Anim.lerp(752, 448, toMicro)
            } else if t < 9.0 {
                return Anim.lerp(752, 772, act2Engaged)
            } else {
                return Anim.lerp(752, 704, agentPresence)
            }
        }()
        let winH: CGFloat = {
            if t < 5.30 {
                return Anim.lerp(446, 322, toMicro)
            } else if t < 9.0 {
                return Anim.lerp(446, 470, act2Engaged)
            } else {
                return Anim.lerp(446, 456, agentPresence)
            }
        }()
        let winCenterX: CGFloat = {
            if t >= 12.0 {
                return Anim.lerp(480, 386, agentPresence)
            }
            return 480
        }()
        let winCenterY: CGFloat = {
            if t < 5.30 {
                return Anim.lerp(290, 298, toMicro)
            } else if t < 9.0 {
                return Anim.lerp(290, 310, act2Engaged)
            } else {
                return Anim.lerp(290, 314, agentPresence)
            }
        }()

        let sidebarCollapse = Anim.clamp(toMinimal + toMicro)
        let sidebarW: CGFloat = {
            let base: CGFloat = (t >= 5.2 && t < 9.0) ? 214 : (t >= 12.0 ? Anim.lerp(194, 186, agentPresence) : 194)
            return base * CGFloat(1 - sidebarCollapse)
        }()

        // Exact cursor targets for Act 2
        let act2OriginX = winCenterX - winW / 2
        let act2OriginY = winCenterY - winH / 2
        // Content col center = act2OriginX + 214 + (772 - 214)/2 = 94 + 214 + 279 = 587
        let wkTargetPos = CGPoint(x: act2OriginX + 214 + (winW - 214) / 2 - 53, y: act2OriginY + 21)
        // Free Memory button in sidebar: right side of WORKSPACE header row -> centered cleanly on pill
        let memTargetPos = CGPoint(x: act2OriginX + 165, y: act2OriginY + 114)
        let act2CurPos: CGPoint = {
            if t < 6.72 {
                return Anim.quadBezier(CGPoint(x: 690, y: 245), CGPoint(x: 625, y: 120), wkTargetPos, act2ToWK)
            } else {
                return Anim.quadBezier(wkTargetPos, CGPoint(x: 372, y: 145), memTargetPos, act2ToMem)
            }
        }()

        // Exact cursor target for Act 4 Take Over button
        let agentRestCenter = CGPoint(x: 738, y: 318)
        let agentW: CGFloat = 394
        let agentH: CGFloat = 320
        // Agent window right = 738 + 197 = 935; top = 318 - 160 = 158
        // MicroBar height = 34 (158..192); AgentControlBar height = 34 (192..226), center y = 209
        // Take Over button sits near right edge: x = 935 - 10 - 36 = 889
        let takeOverTargetPos = CGPoint(x: agentRestCenter.x + agentW / 2 - 48, y: agentRestCenter.y - agentH / 2 + 51)
        let act4CurPos = Anim.quadBezier(
            CGPoint(x: 620, y: 392),
            CGPoint(x: 785, y: 320),
            takeOverTargetPos,
            act4CurMove
        )

        ZStack(alignment: .topLeading) {
            // Studio backdrop with ultra-gentle theme ambient glow
            ZStack {
                StageBackdrop()
                RadialGradient(
                    colors: [
                        (chapter.isAssistant ? Brand.mint : palette.accent.color).opacity(0.085),
                        Color.clear,
                    ],
                    center: UnitPoint(x: 0.5, y: 0.52),
                    startRadius: 30,
                    endRadius: 430
                )
            }

            // Top Stage Chapter Pill (always clean & unobtrusive)
            HeroChapterHeader(
                activeIndex: chapter.index,
                title: chapter.title,
                detail: chapter.detail,
                accent: chapter.isAssistant ? Brand.mintText : palette.accent.color,
                isAssistant: chapter.isAssistant
            )
            .position(x: 480, y: 28)

            // Mode callout chip above Micro window during Act 1 (generous studio margin; Minimal uses chapter pill cleanly)
            if toMicro > 0.05 {
                HStack(spacing: 6) {
                    Image(systemName: "macwindow.on.rectangle")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.accent.color)
                    Text("Micro Window")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Brand.ink)
                    Text("⌥⇧⌘N")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Brand.muted)
                    Text("·")
                        .foregroundStyle(Brand.tertiary)
                    Image(systemName: "square.3.layers.3d.top.filled")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(palette.accent.color)
                    Text("Float on Top")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Brand.muted)
                    Text("⌥⌘T")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Brand.muted)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5.5)
                .background(Brand.surface.opacity(0.96), in: Capsule())
                .overlay(Capsule().strokeBorder(Brand.line.opacity(0.9), lineWidth: 0.7))
                .shadow(color: Color.black.opacity(0.06), radius: 8, y: 2)
                .opacity(toMicro)
                .position(x: 480, y: 102)
            }

            // PRIMARY WSurf Window (Acts 1, 2, and 4 background/restored main window)
            if primaryWinVis > 0.01 {
                let showRenderTab = (t >= 5.22 && t < 9.0)
                let activeTabID: String = {
                    if showRenderTab { return "render" }
                    return "studio"
                }()
                let activeDomain = showRenderTab ? "app.meadow.example" : "studio.fieldguide.example"
                let agentWorkingInMain = (t >= 12.25 && t < 15.35) && humanTakeOver < 0.5

                HeroMainWindow(
                    width: winW,
                    height: winH,
                    sidebarWidth: sidebarW,
                    palette: palette,
                    tabs: heroTabs,
                    activeTabID: activeTabID,
                    domain: activeDomain,
                    minimalFraction: toMinimal,
                    microFraction: toMicro,
                    engineCR: engineCR,
                    wkHover: wkHover,
                    wkPressed: wkClick,
                    showFreeMemoryBtn: act2Engaged,
                    memHover: memHover,
                    memPressed: memClick,
                    sleepProgress: sleepProgress,
                    agentOwnedTabID: (t >= 12.35 && t < 15.35) ? "render" : nil,
                    agentIsActive: agentWorkingInMain,
                    isFront: agentPresence < 0.35,
                    showRenderPage: showRenderTab
                )
                .opacity(primaryWinVis)
                .position(x: winCenterX, y: winCenterY)
            }

            // Act 1 Floating Dock Finish Pill
            if dockPillVis > 0.01 {
                HeroDockFinishPill(activeIndex: dockFinishIdx, accent: palette.accent.color)
                    .opacity(dockPillVis)
                    .offset(y: CGFloat(14 * (1 - dockPillVis)))
                    .position(x: 480, y: 556)
            }

            // Act 2 Tooltip on WK -> CR toggle
            if wkHover > 0.05 && t >= 5.4 && t < 6.7 {
                MacTooltip(text: "Switch Engine · Chromium", shortcut: "CR")
                    .opacity(wkHover)
                    .offset(y: CGFloat(4 * (1 - wkHover)))
                    .position(x: wkTargetPos.x + 18, y: wkTargetPos.y + 30)
            }

            // Act 2 Tooltip on Free Memory
            if memHover > 0.05 && t >= 6.8 && t < 8.0 {
                MacTooltip(text: "Sleep inactive tabs", shortcut: nil)
                    .opacity(memHover)
                    .offset(y: CGFloat(4 * (1 - memHover)))
                    .position(x: memTargetPos.x + 14, y: memTargetPos.y - 26)
            }

            // Act 2 Cursor
            if act2CurIn > 0.01 && t >= 5.3 && t < 8.6 {
                MacCursor(
                    position: act2CurPos,
                    opacity: act2CurIn,
                    pressed: max(wkClick, memClick),
                    ripple: max(wkRipple, memRipple)
                )
            }

            // ACT 3: Split-stage Opt-in E2EE iCloud Sync & Encrypted Vault (8.8–12.2s)
            if act3Vis > 0.01 {
                HeroAct3SyncVaultStage(
                    t: t,
                    baseTabs: syncBaseTabs,
                    newTab: syncNewTab
                )
                .opacity(act3Vis)
            }

            // ACT 4: Isolated Agent Micro Window (Tandem Mint #14C79A -> Violet on Take Over)
            if agentPresence > 0.01 && t >= 12.15 {
                let startCenter = CGPoint(x: 560, y: 314)
                let pos = Anim.lerp(startCenter, agentRestCenter, agentPresence)
                HeroAgentMicroWindow(
                    width: agentW,
                    height: agentH,
                    t: t,
                    humanTakeOver: humanTakeOver,
                    takeOverHover: takeOverHover,
                    takeOverPressed: takeOverClick
                )
                .scaleEffect(0.86 + 0.14 * agentPresence)
                .opacity(Anim.clamp(agentPresence * 2.2))
                .position(pos)
            }

            // Act 4 Cursor (glides to Take Over and clicks)
            if act4CurVis > 0.01 && t >= 13.2 {
                MacCursor(
                    position: act4CurPos,
                    opacity: act4CurVis,
                    pressed: takeOverClick,
                    ripple: takeOverRipple
                )
            }
        }
        .frame(width: 960, height: 600)
        .clipped()
    }
}

struct HeroChapterHeader: View {
    let activeIndex: Int
    let title: String
    let detail: String
    let accent: Color
    let isAssistant: Bool

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 4.5) {
                ForEach(0..<4, id: \.self) { idx in
                    Capsule()
                        .fill(idx == activeIndex ? (isAssistant ? Brand.mint : Brand.accent) : Brand.line)
                        .frame(width: idx == activeIndex ? 16 : 5.5, height: 5.5)
                }
            }

            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Brand.ink)

            Rectangle()
                .fill(Brand.line)
                .frame(width: 1, height: 11)

            HStack(spacing: 5) {
                Circle()
                    .fill(isAssistant ? Brand.mint : accent)
                    .frame(width: 6, height: 6)
                Text(detail)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(isAssistant ? Brand.mintText : Brand.muted)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(Brand.surface.opacity(0.95), in: Capsule())
        .overlay(
            Capsule().strokeBorder(
                isAssistant ? Brand.mint.opacity(0.45) : Brand.line.opacity(0.9),
                lineWidth: isAssistant ? 1.0 : 0.7
            )
        )
        .shadow(color: Color.black.opacity(0.055), radius: 10, y: 2.5)
    }
}

struct HeroDockFinishPill: View {
    let activeIndex: Int
    let accent: Color

    var body: some View {
        HStack(spacing: 12) {
            Text("DOCK FINISH")
                .font(.system(size: 8.5, weight: .bold))
                .tracking(0.8)
                .foregroundStyle(Brand.tertiary)
                .padding(.leading, 4)

            HStack(spacing: 10) {
                ForEach(Array(DockFinishArtwork.all.enumerated()), id: \.element.id) { idx, finish in
                    let isSelected = idx == activeIndex
                    HStack(spacing: 5.5) {
                        DockFinishTile(finish: finish, size: isSelected ? 28 : 24)
                            .shadow(color: Color.black.opacity(isSelected ? 0.18 : 0.08), radius: isSelected ? 4 : 1.5, y: 1)

                        if isSelected {
                            Text(finish.label)
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(Brand.ink)
                                .padding(.trailing, 3)
                        }
                    }
                    .padding(.horizontal, isSelected ? 6 : 2)
                    .padding(.vertical, 3.5)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(isSelected ? Brand.accentWash : Color.clear)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(isSelected ? Brand.accent.opacity(0.42) : Color.clear, lineWidth: 1)
                    )
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6.5)
        .background(Brand.surface.opacity(0.96), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Brand.line.opacity(0.9), lineWidth: 0.7)
        )
        .shadow(color: Color.black.opacity(0.09), radius: 14, y: 5)
    }
}

struct HeroMainWindow: View {
    let width: CGFloat
    let height: CGFloat
    let sidebarWidth: CGFloat
    let palette: HeroThemePalette
    let tabs: [TabSpec]
    let activeTabID: String
    let domain: String
    let minimalFraction: Double
    let microFraction: Double
    let engineCR: Double
    let wkHover: Double
    let wkPressed: Double
    let showFreeMemoryBtn: Double
    let memHover: Double
    let memPressed: Double
    let sleepProgress: Double
    let agentOwnedTabID: String?
    let agentIsActive: Bool
    let isFront: Bool
    let showRenderPage: Bool

    private let favorites: [(String, String)] = [
        ("Field", "compass.drawing"),
        ("Docs", "book.closed"),
        ("Mail", "envelope"),
    ]

    var body: some View {
        let standardToolbarAlpha = Anim.clamp(1 - (minimalFraction + microFraction) * 1.6)
        let isCompactPage = microFraction > 0.45

        ZStack(alignment: .top) {
            HStack(spacing: 0) {
                // Sidebar (smoothly collapses to 0 in Minimal & Micro modes)
                if sidebarWidth > 2 {
                    VStack(alignment: .leading, spacing: 0) {
                        // Top traffic lights + sidebar icons
                        HStack(spacing: 0) {
                            TrafficLights(active: isFront, size: 9, spacing: 5.5)
                            Spacer(minLength: 6)
                            HStack(spacing: 5.5) {
                                Image(systemName: "sidebar.left")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(palette.muted.color)
                                Image(systemName: "magnifyingglass")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(palette.muted.color)
                                Image(systemName: "folder.badge.plus")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(palette.muted.color)
                            }
                        }
                        .padding(.horizontal, 11)
                        .frame(height: 40)

                        // Pinned Favorites (always stay wide awake even when inactive tabs sleep)
                        HStack {
                            Text("FAVORITES")
                                .font(.system(size: 8.5, weight: .bold))
                                .tracking(0.6)
                                .foregroundStyle(palette.tertiary.color)
                            Spacer()
                            if sleepProgress > 0.2 {
                                Text("Awake")
                                    .font(.system(size: 8, weight: .semibold))
                                    .foregroundStyle(palette.accent.color)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1.5)
                                    .background(palette.accent.opacity(0.12), in: Capsule())
                                    .opacity(sleepProgress)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.bottom, 5)

                        HStack(spacing: 5.5) {
                            ForEach(favorites, id: \.0) { fav in
                                VStack(spacing: 2.5) {
                                    Image(systemName: fav.1)
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(palette.ink.color)
                                    Text(fav.0)
                                        .font(.system(size: 8.5, weight: .medium))
                                        .foregroundStyle(palette.muted.color)
                                        .lineLimit(1)
                                }
                                .frame(maxWidth: .infinity)
                                .frame(height: 36)
                                .background(
                                    palette.surface.opacity(palette.isDark > 0.5 ? 0.65 : 0.88),
                                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(palette.line.opacity(0.55), lineWidth: 0.5)
                                )
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.bottom, 11)

                        // WORKSPACE header + Free Memory action pill
                        HStack(spacing: 4) {
                            Text("WORKSPACE")
                                .font(.system(size: 8.5, weight: .bold))
                                .tracking(0.6)
                                .foregroundStyle(palette.tertiary.color)
                            Spacer(minLength: 2)
                            if showFreeMemoryBtn > 0.05 {
                                HStack(spacing: 3.5) {
                                    Image(systemName: "moon.zzz.fill")
                                        .font(.system(size: 8, weight: .semibold))
                                    Text("Free Memory")
                                        .font(.system(size: 8.5, weight: .semibold))
                                }
                                .foregroundStyle(
                                    (memHover > 0.15 || sleepProgress > 0.3) ? Color.white : palette.accent.color
                                )
                                .padding(.horizontal, 6.5)
                                .padding(.vertical, 3)
                                .background(
                                    Capsule().fill(
                                        (memHover > 0.15 || sleepProgress > 0.3)
                                            ? palette.accent.color
                                            : palette.accent.opacity(0.12)
                                    )
                                )
                                .scaleEffect(1 - 0.06 * memPressed)
                                .opacity(showFreeMemoryBtn)
                            }
                        }
                        .padding(.horizontal, 12)
                        .frame(height: 22)
                        .padding(.bottom, 4)

                        // Tab rows (with Sleeping Tabs state in Act 2 and Mint MCP indicator in Act 4)
                        VStack(spacing: 4) {
                            ForEach(tabs) { tab in
                                let isActive = tab.id == activeTabID
                                let isSleeping = !isActive && sleepProgress > 0.05
                                let isAgentTab = agentOwnedTabID == tab.id
                                HeroThemedSidebarRow(
                                    tab: tab,
                                    palette: palette,
                                    isActive: isActive,
                                    sleepAmount: isSleeping ? sleepProgress : 0,
                                    showCRBadge: isActive && engineCR > 0.5,
                                    agentTagState: isAgentTab ? (agentIsActive ? .agent : .human) : .none
                                )
                            }
                        }
                        .padding(.horizontal, 8)

                        Spacer(minLength: 6)

                        // Truthful Quiet Memory banner (Act 2)
                        if sleepProgress > 0.05 {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 4.5) {
                                    Image(systemName: "moon.stars.fill")
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundStyle(palette.accent.color)
                                    Text("Sleep inactive tabs")
                                        .font(.system(size: 9.5, weight: .semibold))
                                        .foregroundStyle(palette.ink.color)
                                }
                                Text("3 inactive unloaded · Links kept")
                                    .font(.system(size: 8.5, weight: .regular))
                                    .foregroundStyle(palette.muted.color)
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 7)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                palette.surface.opacity(0.92),
                                in: RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                                    .strokeBorder(palette.accent.opacity(0.32), lineWidth: 0.7)
                            )
                            .padding(.horizontal, 8)
                            .padding(.bottom, 8)
                            .opacity(sleepProgress)
                        }

                        // Bottom bar: Profile, Space dots (with Shared Space icloud badge), Downloads, Settings
                        HStack(spacing: 3) {
                            Image(systemName: "person")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(palette.muted.color)
                                .frame(width: 22, height: 22)

                            Spacer(minLength: 2)

                            HStack(spacing: 3) {
                                HeroSpaceDot(symbol: "house", isCurrent: false, isShared: false, palette: palette)
                                HeroSpaceDot(symbol: "briefcase", isCurrent: true, isShared: true, palette: palette)
                                HeroSpaceDot(symbol: "book", isCurrent: false, isShared: false, palette: palette)
                            }

                            Spacer(minLength: 2)

                            Image(systemName: "gearshape")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(palette.muted.color)
                                .frame(width: 22, height: 22)
                        }
                        .padding(.horizontal, 10)
                        .padding(.bottom, 9)
                    }
                    .frame(width: sidebarWidth)
                    .background(palette.sidebar.color)
                    .clipped()
                }

                // Main Content Column
                VStack(spacing: 0) {
                    // Docked Standard Toolbar (collapses cleanly in Minimal & Micro modes)
                    if standardToolbarAlpha > 0.02 {
                        ZStack {
                            HStack(spacing: 0) {
                                HStack(spacing: 7.5) {
                                    Image(systemName: "chevron.left")
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(palette.muted.color)
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(palette.tertiary.opacity(0.55))
                                    Image(systemName: "arrow.clockwise")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(palette.muted.color)
                                }
                                .padding(.leading, 11)

                                Spacer()

                                Image(systemName: "sidebar.right")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(palette.muted.color)
                                    .padding(.trailing, 11)
                            }

                            HeroAddressPill(
                                domain: domain,
                                palette: palette,
                                engineCR: engineCR,
                                wkHover: wkHover,
                                wkPressed: wkPressed,
                                compact: false
                            )
                            .frame(width: 356)
                        }
                        .frame(height: 42 * CGFloat(standardToolbarAlpha))
                        .opacity(standardToolbarAlpha)
                        .clipped()
                    }

                    // Page Canvas
                    ZStack {
                        if showRenderPage {
                            RenderQueuePage(palette: palette, engineCR: engineCR)
                        } else {
                            StudioOverviewPage(
                                palette: palette,
                                isCompact: isCompactPage,
                                topInset: minimalFraction > 0.2 ? 52 : (microFraction > 0.2 ? 36 : 0)
                            )
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: microFraction > 0.3 ? 13 : 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: microFraction > 0.3 ? 13 : 10, style: .continuous)
                            .strokeBorder(
                                (palette.isDark > 0.5 ? Color.white : Color.black).opacity(0.07),
                                lineWidth: 0.6
                            )
                    )
                    .padding(.leading, sidebarWidth > 2 ? 2 : (microFraction > 0.3 ? 0 : 6))
                    .padding(.trailing, microFraction > 0.3 ? 0 : 6)
                    .padding(.top, minimalFraction > 0.3 ? 6 : 0)
                    .padding(.bottom, microFraction > 0.3 ? 0 : 6)
                }
                .background(palette.window.color)
            }

            // Minimal Mode Floating IslandBar (⇧⌘M)
            if minimalFraction > 0.02 {
                HStack(spacing: 6) {
                    TrafficLights(active: true, size: 8.5, spacing: 5)
                        .padding(.leading, 8)

                    Image(systemName: "4.square")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(palette.muted.color)

                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(palette.muted.color)
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(palette.muted.color)
                    }

                    HeroAddressPill(
                        domain: domain,
                        palette: palette,
                        engineCR: 0,
                        wkHover: 0,
                        wkPressed: 0,
                        compact: true
                    )

                    Image(systemName: "sidebar.right")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(palette.muted.color)
                        .padding(.trailing, 8)
                }
                .frame(width: 510, height: 36)
                .background(
                    Capsule().fill(palette.window.opacity(0.92))
                )
                .overlay(
                    Capsule().strokeBorder(
                        (palette.isDark > 0.5 ? Color.white : Color.black).opacity(0.16),
                        lineWidth: 0.75
                    )
                )
                .shadow(color: Color.black.opacity(0.24), radius: 14, y: 5)
                .padding(.top, 14)
                .offset(y: CGFloat(-14 * (1 - minimalFraction)))
                .opacity(minimalFraction)
            }

            // Micro Mode Sliding MicroBar (⌥⇧⌘N + Float on Top ⌥⌘T)
            if microFraction > 0.02 {
                HStack(spacing: 5.5) {
                    TrafficLights(active: true, size: 8.5, spacing: 5)
                        .padding(.leading, 9)

                    Image(systemName: "chevron.left")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(palette.muted.color)

                    HeroAddressPill(
                        domain: domain,
                        palette: palette,
                        engineCR: 0,
                        wkHover: 0,
                        wkPressed: 0,
                        compact: true
                    )

                    ZStack {
                        RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                            .fill(palette.accent.opacity(0.20))
                            .frame(width: 24, height: 22)
                        Image(systemName: "square.3.layers.3d.top.filled")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(palette.accent.color)
                    }
                    .padding(.trailing, 7)
                }
                .frame(height: 36)
                .background(palette.window.opacity(0.95))
                .overlay(alignment: .bottom) {
                    Rectangle().fill(palette.line.opacity(0.5)).frame(height: 0.6)
                }
                .opacity(microFraction)
            }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
        // Subtle macOS glass specular rim highlight
        .overlay(
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(palette.isDark > 0.5 ? 0.24 : 0.75),
                            (palette.isDark > 0.5 ? Color.white : Color.black).opacity(0.11),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.9
                )
        )
        .shadow(color: Color.black.opacity(isFront ? (palette.isDark > 0.5 ? 0.28 : 0.14) : 0.08), radius: isFront ? 26 : 16, y: isFront ? 12 : 6)
        .shadow(color: Color.black.opacity(0.06), radius: 4, y: 1.5)
    }
}

enum HeroAgentTagState { case none, agent, human }

struct HeroThemedSidebarRow: View {
    let tab: TabSpec
    let palette: HeroThemePalette
    let isActive: Bool
    let sleepAmount: Double
    let showCRBadge: Bool
    let agentTagState: HeroAgentTagState

    var body: some View {
        let dimmed = Anim.lerp(1.0, 0.56, sleepAmount)
        HStack(spacing: 7) {
            ZStack(alignment: .topTrailing) {
                Image(systemName: sleepAmount > 0.45 ? "moon.zzz.fill" : tab.symbol)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(
                        isActive ? palette.activeRowInk.color
                            : (sleepAmount > 0.45 ? palette.tertiary.color : palette.muted.color)
                    )
                    .frame(width: 15, height: 15)

                if agentTagState != .none {
                    Circle()
                        .fill(agentTagState == .agent ? Brand.mint : Brand.accent)
                        .frame(width: 6, height: 6)
                        .background(Circle().fill(palette.sidebar.color).padding(-1.2))
                        .offset(x: 2.5, y: -1.5)
                }
            }

            Text(tab.title)
                .font(.system(size: 11.2, weight: isActive ? .semibold : .regular))
                .foregroundStyle(isActive ? palette.activeRowInk.color : palette.ink.color)
                .lineLimit(1)

            Spacer(minLength: 2)

            if showCRBadge {
                Text("CR")
                    .font(.system(size: 8, weight: .bold, design: .monospaced))
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 4.5)
                    .padding(.vertical, 1.5)
                    .background(palette.accent.color, in: RoundedRectangle(cornerRadius: 3.5, style: .continuous))
            } else if sleepAmount > 0.35 {
                Text("Sleeping")
                    .font(.system(size: 7.8, weight: .medium))
                    .foregroundStyle(palette.tertiary.color)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1.5)
                    .background(palette.line.opacity(0.35), in: Capsule())
                    .opacity(sleepAmount)
            } else if agentTagState != .none {
                Image(systemName: "arrow.up.forward.square")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(agentTagState == .agent ? Brand.mintText : Brand.accent)
            }
        }
        .padding(.horizontal, 8.5)
        .frame(height: 29)
        .background {
            if isActive {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(palette.activeRowBg.color)
            }
        }
        .opacity(isActive ? 1.0 : dimmed)
    }
}

struct HeroSpaceDot: View {
    let symbol: String
    let isCurrent: Bool
    let isShared: Bool
    let palette: HeroThemePalette

    var body: some View {
        ZStack {
            Circle()
                .fill(isCurrent ? palette.accent.opacity(0.18) : Color.clear)
                .frame(width: 21, height: 21)
            Image(systemName: symbol)
                .font(.system(size: 9.8, weight: .medium))
                .foregroundStyle(isCurrent ? palette.accent.color : palette.muted.color)
            if isShared {
                Image(systemName: "icloud.fill")
                    .font(.system(size: 6.2, weight: .semibold))
                    .foregroundStyle(isCurrent ? palette.accent.color : palette.muted.color)
                    .padding(1)
                    .background(palette.sidebar.color, in: Circle())
                    .offset(x: 6.5, y: 6)
            }
        }
        .frame(width: 21, height: 21)
    }
}

struct HeroAddressPill: View {
    let domain: String
    let palette: HeroThemePalette
    let engineCR: Double
    let wkHover: Double
    let wkPressed: Double
    let compact: Bool

    var body: some View {
        let isCR = engineCR > 0.45
        let corner: CGFloat = compact ? 8 : 9.5
        ZStack {
            RoundedRectangle(cornerRadius: corner, style: .continuous)
                .fill(palette.surface.color)
                .shadow(color: Color.black.opacity(0.05), radius: 2, y: 0.5)
            RoundedRectangle(cornerRadius: corner, style: .continuous)
                .strokeBorder(palette.line.opacity(0.65), lineWidth: 0.6)

            HStack(spacing: compact ? 4 : 6) {
                if !compact {
                    Image(systemName: "mic")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(palette.tertiary.color)
                        .frame(width: 16, height: 16)
                }

                Spacer(minLength: 4)

                HStack(spacing: 4.5) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 8.2, weight: .medium))
                        .foregroundStyle(palette.tertiary.color)

                    // Engine pill (WK <-> CR)
                    Text(isCR ? "CR" : "WK")
                        .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(
                            (isCR || wkHover > 0.2) ? Color.white : palette.muted.color
                        )
                        .padding(.horizontal, 4.5)
                        .padding(.vertical, 1.8)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(
                                    isCR ? palette.accent.color
                                        : (wkHover > 0.2 ? palette.accent.opacity(0.85) : palette.line.opacity(0.45))
                                )
                        )
                        .scaleEffect(1 - 0.08 * wkPressed + 0.06 * sin(Double.pi * engineCR))

                    Text(domain)
                        .font(.system(size: compact ? 10.2 : 11.2, weight: .regular))
                        .foregroundStyle(palette.muted.color)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                HStack(spacing: 4) {
                    if !compact {
                        Image(systemName: "arrow.up.forward.square")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(palette.muted.color)
                    }
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 9.2, weight: .semibold))
                        .foregroundStyle(palette.tertiary.color)
                }
            }
            .padding(.horizontal, compact ? 6 : 8)
        }
        .frame(height: compact ? 24 : 29)
    }
}

/// Editorial synthetic homepage inside Act 1 & Act 4 main window (adapts cleanly across all 5 themes & 3 window modes).
struct StudioOverviewPage: View {
    let palette: HeroThemePalette
    let isCompact: Bool
    let topInset: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: isCompact ? 9 : 13) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2.5) {
                    Text("FIELD GUIDE · STUDIO")
                        .font(.system(size: isCompact ? 8 : 8.5, weight: .bold))
                        .tracking(0.8)
                        .foregroundStyle(palette.accent.color)
                    Text("Studio Overview")
                        .font(.system(size: isCompact ? 15.5 : 19, weight: .bold))
                        .foregroundStyle(palette.ink.color)
                }
                Spacer()
                Text(palette.name)
                    .font(.system(size: isCompact ? 8.5 : 9.5, weight: .semibold))
                    .foregroundStyle(palette.accent.color)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(palette.accent.opacity(0.14), in: Capsule())
            }

            // Editorial metric cards
            HStack(spacing: isCompact ? 7 : 10) {
                StudioMetricCard(title: "Active Spaces", value: "3", detail: "1 Shared", palette: palette, isCompact: isCompact)
                StudioMetricCard(title: "Theme", value: palette.name, detail: "Native macOS", palette: palette, isCompact: isCompact)
                if !isCompact {
                    StudioMetricCard(title: "Rendering", value: "WK · CR", detail: "Per-tab engine", palette: palette, isCompact: false)
                }
            }

            // Clean architectural schedule / card preview (zero mint)
            VStack(alignment: .leading, spacing: isCompact ? 6 : 8) {
                HStack {
                    Text("Active Workstreams")
                        .font(.system(size: isCompact ? 10 : 11, weight: .semibold))
                        .foregroundStyle(palette.ink.color)
                    Spacer()
                    Text("studio.fieldguide.example")
                        .font(.system(size: 9, weight: .medium, design: .monospaced))
                        .foregroundStyle(palette.tertiary.color)
                }

                ForEach(
                    Array([
                        ("Typography & Token Scale", "Design System", 0.82),
                        ("Pavilion Floorplan Rev 4", "Shared Space", 0.64),
                        ("WebGPU Shader Preview", "Render Queue", 0.48),
                    ].prefix(isCompact ? 2 : 3).enumerated()),
                    id: \.offset
                ) { _, item in
                    VStack(alignment: .leading, spacing: 4.5) {
                        HStack {
                            Text(item.0)
                                .font(.system(size: isCompact ? 10 : 11, weight: .medium))
                                .foregroundStyle(palette.ink.color)
                            Spacer()
                            Text(item.1)
                                .font(.system(size: 9, weight: .medium))
                                .foregroundStyle(palette.muted.color)
                        }
                        GeometryReader { g in
                            ZStack(alignment: .leading) {
                                Capsule().fill(palette.line.opacity(0.45)).frame(height: 5.5)
                                Capsule().fill(palette.accent.color).frame(width: g.size.width * item.2, height: 5.5)
                            }
                        }
                        .frame(height: 5.5)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, isCompact ? 7 : 8.5)
                    .background(palette.cardBg.color, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(palette.line.opacity(0.55), lineWidth: 0.6)
                    )
                }
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, isCompact ? 15 : 22)
        .padding(.top, (isCompact ? 14 : 20) + topInset)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(palette.pageBg.color)
    }
}

struct StudioMetricCard: View {
    let title: String
    let value: String
    let detail: String
    let palette: HeroThemePalette
    let isCompact: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2.5) {
            Text(title)
                .font(.system(size: 8.5, weight: .medium))
                .foregroundStyle(palette.tertiary.color)
            Text(value)
                .font(.system(size: isCompact ? 12 : 13.5, weight: .bold))
                .foregroundStyle(palette.ink.color)
                .lineLimit(1)
            Text(detail)
                .font(.system(size: 8.5, weight: .regular))
                .foregroundStyle(palette.muted.color)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, isCompact ? 7.5 : 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.cardBg.color, in: RoundedRectangle(cornerRadius: 8.5, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                .strokeBorder(palette.line.opacity(0.55), lineWidth: 0.6)
        )
    }
}

/// Act 2 synthetic webpage showcasing WK -> CR dual engine switch (zero mint).
struct RenderQueuePage: View {
    let palette: HeroThemePalette
    let engineCR: Double

    var body: some View {
        let isCR = engineCR > 0.45
        VStack(alignment: .leading, spacing: 13) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2.5) {
                    Text("MEADOW STUDIO · RENDER QUEUE")
                        .font(.system(size: 8.5, weight: .bold))
                        .tracking(0.8)
                        .foregroundStyle(palette.accent.color)
                    Text("Interactive Viewport")
                        .font(.system(size: 19, weight: .bold))
                        .foregroundStyle(palette.ink.color)
                }
                Spacer()
                HStack(spacing: 5) {
                    Text(isCR ? "CR" : "WK")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(isCR ? Color.white : palette.accent.color)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 2)
                        .background(
                            isCR ? palette.accent.color : palette.accent.opacity(0.14),
                            in: RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                        )
                    Text(isCR ? "Chromium Engine" : "WebKit Engine")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(isCR ? palette.accent.color : palette.muted.color)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(palette.cardBg.color, in: Capsule())
                .overlay(Capsule().strokeBorder(isCR ? palette.accent.opacity(0.45) : palette.line.opacity(0.7), lineWidth: 0.8))
            }

            // Clean vector studio viewport diagram
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(hex: 0xF9F9FC))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(isCR ? palette.accent.opacity(0.35) : palette.line.opacity(0.75), lineWidth: 0.8)
                    )

                GeometryReader { g in
                    let w = g.size.width
                    let h = g.size.height
                    Path { p in
                        for i in 1..<9 {
                            let x = w * CGFloat(i) / 9
                            p.move(to: CGPoint(x: x, y: 10))
                            p.addLine(to: CGPoint(x: x, y: h - 10))
                        }
                        for j in 1..<5 {
                            let y = h * CGFloat(j) / 5
                            p.move(to: CGPoint(x: 10, y: y))
                            p.addLine(to: CGPoint(x: w - 10, y: y))
                        }
                    }
                    .stroke(Color.black.opacity(0.045), lineWidth: 0.7)

                    // Wireframe / shaded isometric cards transitioning cleanly when CR activates
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [
                                    palette.accent.opacity(0.08 + 0.14 * engineCR),
                                    Color(hex: 0x6D55FF).opacity(0.04 + 0.10 * engineCR),
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(palette.accent.opacity(0.35 + 0.45 * engineCR), lineWidth: 1.3)
                        )
                        .frame(width: 148, height: 84)
                        .rotationEffect(.degrees(-5 + 5 * engineCR))
                        .position(x: w * 0.36, y: h * 0.50)

                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.white.opacity(0.95))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(palette.line.opacity(0.9), lineWidth: 0.9)
                        )
                        .shadow(color: Color.black.opacity(0.08), radius: 8, y: 3)
                        .overlay(
                            VStack(alignment: .leading, spacing: 4) {
                                Text(isCR ? "Chromium · WebGPU" : "WebKit · Native")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(isCR ? palette.accent.color : palette.ink.color)
                                Text(isCR ? "Per-tab switch complete" : "Click WK pill to switch")
                                    .font(.system(size: 8.8, weight: .regular))
                                    .foregroundStyle(palette.muted.color)
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        )
                        .frame(width: 176, height: 64)
                        .position(x: w * 0.64, y: h * 0.52)
                }
            }
            .frame(height: 150)

            HStack(spacing: 10) {
                StudioMetricCard(title: "Active Engine", value: isCR ? "CR (Chromium)" : "WK (WebKit)", detail: "Switch per tab", palette: palette, isCompact: false)
                StudioMetricCard(title: "Inactive Tabs", value: "Unload idle", detail: "Keep links & history", palette: palette, isCompact: false)
            }

            Spacer(minLength: 0)
        }
        .padding(22)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(palette.pageBg.color)
    }
}

// MARK: - Act 3: Split-Stage Opt-in E2EE iCloud Sync & Encrypted Vault

struct HeroAct3SyncVaultStage: View {
    let t: Double
    let baseTabs: [TabSpec]
    let newTab: TabSpec

    private let winW: CGFloat = 428
    private let winH: CGFloat = 456
    private let winY: CGFloat = 100
    private let leftX: CGFloat = 32
    private let rightX: CGFloat = 500
    private let sidebarW: CGFloat = 144

    var body: some View {
        let tabAOpen = Anim.gentleSpring(Anim.progress(t, start: 8.95, end: 9.35))
        let flight = Anim.easeInOutCubic(Anim.progress(t, start: 9.25, end: 10.20))
        let flightVis = Anim.easeOutCubic(Anim.progress(t, start: 9.20, end: 9.42))
            * (1 - Anim.easeOutCubic(Anim.progress(t, start: 10.08, end: 10.30)))
        let sendPulseA = Anim.progress(t, start: 9.25, end: 9.85)
        let tabBOpen = Anim.gentleSpring(Anim.progress(t, start: 10.12, end: 10.52))
        let revealPulseB = Anim.sidebarRevealPulse(elapsed: t - 10.18)
        let recvPulseB = Anim.progress(t, start: 10.15, end: 10.75)
        let tabBActive = Anim.easeOutCubic(Anim.progress(t, start: 10.42, end: 10.68))

        // Native Encrypted Vault autofill prompt with exact host match + Touch ID
        let vaultPop = Anim.gentleSpring(Anim.progress(t, start: 10.62, end: 11.10))
        let touchVerified = Anim.easeOutCubic(Anim.progress(t, start: 11.42, end: 11.72))

        let row4Y: CGFloat = winY + 161
        let arcStart = CGPoint(x: leftX + sidebarW - 6, y: row4Y)
        let arcEnd = CGPoint(x: rightX + 10, y: row4Y)
        let arcControl = CGPoint(x: 476, y: row4Y - 82)
        let chipPos = Anim.quadBezier(arcStart, arcControl, arcEnd, flight)

        ZStack(alignment: .topLeading) {
            // Device labels + E2EE Shared Space link badge
            DeviceCaption(symbol: "laptopcomputer", name: "MacBook Air", isActive: tabBActive < 0.5)
                .position(x: leftX + winW / 2, y: 74)
            DeviceCaption(symbol: "desktopcomputer", name: "Mac Studio", isActive: tabBOpen > 0.3)
                .position(x: rightX + winW / 2, y: 74)

            HStack(spacing: 4.5) {
                Image(systemName: "lock.icloud.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Brand.accent)
                Text("Shared Space · E2EE")
                    .font(.system(size: 9.8, weight: .semibold))
                    .foregroundStyle(Brand.ink)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(Brand.surface, in: Capsule())
            .overlay(Capsule().strokeBorder(Brand.accent.opacity(0.32), lineWidth: 0.7))
            .position(x: 480, y: 74)

            // Left Window: MacBook Air
            SpacesMacWindow(
                width: winW,
                height: winH,
                sidebarWidth: sidebarW,
                baseTabs: baseTabs,
                newTab: newTab,
                newTabProgress: tabAOpen,
                activeTabID: tabAOpen > 0.4 ? newTab.id : "plan",
                newTabUnseen: false,
                newTabRevealPulse: 0,
                newTabSlotHint: 0,
                newTabHovered: false,
                spacePulse: sendPulseA,
                isFront: tabBActive < 0.5,
                pageContent: {
                    ClientPortalSignInPage(vaultPromptProgress: 0, touchVerified: 0)
                },
                domain: newTab.domain
            )
            .position(x: leftX + winW / 2, y: winY + winH / 2)

            // Right Window: Mac Studio (receives Shared Space tab + shows native Encrypted Vault prompt)
            SpacesMacWindow(
                width: winW,
                height: winH,
                sidebarWidth: sidebarW,
                baseTabs: baseTabs,
                newTab: newTab,
                newTabProgress: tabBOpen,
                activeTabID: tabBActive > 0.4 ? newTab.id : "spec",
                newTabUnseen: tabBOpen > 0.45 && tabBActive < 0.4,
                newTabRevealPulse: revealPulseB,
                newTabSlotHint: flightVis,
                newTabHovered: false,
                spacePulse: recvPulseB,
                isFront: tabBActive >= 0.4,
                pageContent: {
                    ZStack {
                        MaterialSpecPage().opacity(1 - tabBActive)
                        ClientPortalSignInPage(vaultPromptProgress: vaultPop, touchVerified: touchVerified)
                            .opacity(tabBActive)
                    }
                },
                domain: tabBActive > 0.4 ? newTab.domain : baseTabs[1].domain
            )
            .position(x: rightX + winW / 2, y: winY + winH / 2)

            // Violet E2EE iCloud sync arc & flying tab chip
            if flightVis > 0.005 {
                QuadArcShape(p0: arcStart, c: arcControl, p1: arcEnd)
                    .stroke(
                        Brand.accent.opacity(0.26 * flightVis),
                        style: StrokeStyle(lineWidth: 1.6, lineCap: .round, dash: [4, 4])
                    )
                QuadArcShape(p0: arcStart, c: arcControl, p1: arcEnd)
                    .trim(from: max(0, CGFloat(flight) - 0.38), to: CGFloat(flight))
                    .stroke(
                        LinearGradient(
                            colors: [Brand.accent.opacity(0), Brand.accent.opacity(0.9 * flightVis)],
                            startPoint: .leading,
                            endPoint: .trailing
                        ),
                        style: StrokeStyle(lineWidth: 2.3, lineCap: .round)
                    )

                HStack(spacing: 5.5) {
                    Image(systemName: "lock.rectangle")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Brand.accent)
                    Text("Client Portal")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Brand.ink)
                    Image(systemName: "lock.icloud.fill")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(Brand.accent)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5.5)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Brand.surface)
                        .shadow(color: Brand.accent.opacity(0.20), radius: 12, y: 4)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Brand.accent.opacity(0.45), lineWidth: 1)
                )
                .scaleEffect(0.92 + 0.08 * sin(Double.pi * flight))
                .opacity(flightVis)
                .position(chipPos)
            }
        }
        .frame(width: 960, height: 600)
    }
}

/// Synthetic Client Portal sign-in with WSurf's native Encrypted Vault host-verification + Touch ID card.
struct ClientPortalSignInPage: View {
    let vaultPromptProgress: Double
    let touchVerified: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("FIELD GUIDE · CLIENT PORTAL")
                    .font(.system(size: 8, weight: .bold))
                    .tracking(0.8)
                    .foregroundStyle(Brand.accent)
                Text("Sign in")
                    .font(.system(size: 14.5, weight: .bold))
                    .foregroundStyle(Brand.ink)
            }

            // Form fields (masked password — zero exposed secret text)
            VStack(spacing: 6.5) {
                HStack {
                    Image(systemName: "envelope")
                        .font(.system(size: 9.5))
                        .foregroundStyle(Brand.tertiary)
                    Text(verbatim: "alex@fieldguide.example")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Brand.ink)
                    Spacer()
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
                .background(Color(hex: 0xFAFAFC), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(vaultPromptProgress > 0.2 ? Brand.accent.opacity(0.55) : Brand.line, lineWidth: 0.8)
                )

                HStack {
                    Image(systemName: "key.fill")
                        .font(.system(size: 9.5))
                        .foregroundStyle(Brand.tertiary)
                    Text(verbatim: touchVerified > 0.5 ? "••••••••••••" : "Password")
                        .font(.system(size: 10, weight: .regular))
                        .foregroundStyle(touchVerified > 0.5 ? Brand.ink : Brand.tertiary)
                    Spacer()
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
                .background(Color(hex: 0xFAFAFC), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Brand.line, lineWidth: 0.7)
                )

                if vaultPromptProgress < 0.05 {
                    HStack {
                        Spacer()
                        Text("Continue")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Color.white)
                        Spacer()
                    }
                    .padding(.vertical, 7)
                    .background(Brand.ink, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .padding(.top, 2)

                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 5) {
                            Image(systemName: "lock.icloud.fill")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(Brand.accent)
                            Text("Shared Space session")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(Brand.ink)
                        }
                        Text("Tabs sync across your Macs with opt-in E2EE. Cookies remain local to each Mac.")
                            .font(.system(size: 8.8, weight: .regular))
                            .foregroundStyle(Brand.muted)
                            .lineSpacing(2)
                    }
                    .padding(9.5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Brand.ground.opacity(0.72), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .padding(.top, 6)
                }
            }

            // Native Encrypted Vault Autofill Card (exact host verification + Touch ID lock cue)
            if vaultPromptProgress > 0.02 {
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 5.5) {
                        Image(systemName: "lock.shield.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Brand.accent)
                        Text("Encrypted Vault")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Brand.ink)
                        Spacer()
                        Text("Vault")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(Brand.accent)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1.5)
                            .background(Brand.accentWash, in: Capsule())
                    }

                    // Exact host verification rows (per AI.md Passwords guidance)
                    VStack(alignment: .leading, spacing: 3.5) {
                        HStack {
                            Text("Saved site")
                                .font(.system(size: 8.5, weight: .medium))
                                .foregroundStyle(Brand.tertiary)
                            Spacer()
                            Text("portal.fieldguide.example")
                                .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(Brand.ink)
                        }
                        HStack {
                            Text("Current host")
                                .font(.system(size: 8.5, weight: .medium))
                                .foregroundStyle(Brand.tertiary)
                            Spacer()
                            HStack(spacing: 3) {
                                Image(systemName: "checkmark.seal.fill")
                                    .font(.system(size: 8.5))
                                    .foregroundStyle(Brand.accent)
                                Text("Exact match")
                                    .font(.system(size: 8.5, weight: .semibold))
                                    .foregroundStyle(Brand.accent)
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(Brand.ground.opacity(0.85), in: RoundedRectangle(cornerRadius: 6.5, style: .continuous))

                    // Touch ID confirmation pill
                    HStack(spacing: 6) {
                        Image(systemName: touchVerified > 0.5 ? "checkmark.circle.fill" : "touchid")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Color.white)
                        Text(touchVerified > 0.5 ? "Verified · Ready to fill" : "Confirm with Touch ID")
                            .font(.system(size: 9.8, weight: .semibold))
                            .foregroundStyle(Color.white)
                        Spacer()
                        Text("••••••••")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundStyle(Color.white.opacity(0.82))
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6.5)
                    .background(
                        RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                            .fill(touchVerified > 0.5 ? Brand.accentHover : Brand.accent)
                    )
                }
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Brand.surface)
                        .shadow(color: Brand.accent.opacity(0.14), radius: 12, y: 4)
                        .shadow(color: Color.black.opacity(0.08), radius: 3, y: 1)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Brand.accent.opacity(0.38), lineWidth: 0.9)
                )
                .scaleEffect(0.94 + 0.06 * vaultPromptProgress)
                .opacity(vaultPromptProgress)
            }

            Spacer(minLength: 0)
        }
        .padding(15)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Brand.surface)
    }
}

// MARK: - Act 4: Isolated Agent Micro Window (Tandem Mint -> Violet on Take Over)

struct HeroAgentMicroWindow: View {
    let width: CGFloat
    let height: CGFloat
    let t: Double
    let humanTakeOver: Double
    let takeOverHover: Double
    let takeOverPressed: Double

    var body: some View {
        let isHuman = humanTakeOver > 0.5
        let ringColor = isHuman ? Brand.accent : Brand.mint
        let chipTextColor = isHuman ? Brand.accent : Brand.mintText
        let chipBg = isHuman ? Brand.accent.opacity(0.13) : Brand.mint.opacity(0.15)
        let spinnerAngle = Angle.degrees(t * 280)

        VStack(spacing: 0) {
            // Top compact MicroBar with Blind Vault Fill guard badge
            HStack(spacing: 5.5) {
                TrafficLights(active: true, size: 8.5, spacing: 5)
                    .padding(.leading, 9)

                HStack(spacing: 4) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 8, weight: .medium))
                        .foregroundStyle(Brand.tertiary)
                    Text("app.meadow.example")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Brand.muted)
                        .lineLimit(1)
                }
                .padding(.horizontal, 8)
                .frame(height: 22)
                .frame(maxWidth: .infinity)
                .background(Brand.surface, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Brand.line.opacity(0.8), lineWidth: 0.5))

                // Blind Vault Fill guard badge
                HStack(spacing: 3.5) {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(isHuman ? Brand.accent : Brand.mintText)
                    Text("Blind Vault Fill")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(isHuman ? Brand.accent : Brand.mintText)
                        .lineLimit(1)
                }
                .padding(.horizontal, 6.5)
                .frame(height: 22)
                .background(
                    (isHuman ? Brand.accent : Brand.mint).opacity(0.13),
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .padding(.trailing, 8)
            }
            .frame(height: 34)
            .background(Color(hex: 0xF4F4F8))

            // Authentic AgentMicroControlBar (status chip + Take Over / Hand Back button)
            HStack(spacing: 6) {
                HStack(spacing: 5) {
                    if !isHuman {
                        Circle()
                            .trim(from: 0.08, to: 0.72)
                            .stroke(Brand.mintText, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                            .frame(width: 9, height: 9)
                            .rotationEffect(spinnerAngle)
                    } else {
                        Image(systemName: "hand.raised.fill")
                            .font(.system(size: 9.5, weight: .semibold))
                    }
                    Text(isHuman ? "Human Control · Reclaimed" : "Claude Code · Development · Reading 2 tabs")
                        .font(.system(size: 9.5, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(chipTextColor)
                .padding(.horizontal, 7.5)
                .frame(height: 22)
                .background(Capsule().fill(chipBg))
                .overlay(Capsule().strokeBorder(ringColor.opacity(0.55), lineWidth: 0.9))

                Spacer(minLength: 4)

                // Take Over -> Hand Back button
                Text(isHuman ? "Hand Back" : "Take Over")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(
                        (isHuman || takeOverHover > 0.15) ? Color.white : Brand.ink
                    )
                    .padding(.horizontal, 9)
                    .frame(height: 22)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(
                                isHuman ? Brand.accent
                                    : (takeOverHover > 0.15 ? Brand.accent : Brand.surface)
                            )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(
                                (isHuman || takeOverHover > 0.15) ? Brand.accent : Brand.line,
                                lineWidth: 0.75
                            )
                    )
                    .scaleEffect(1 - 0.07 * takeOverPressed)
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(isHuman ? Color(hex: 0xF3F1FC) : Color(hex: 0xEAF9F4))
            .overlay(alignment: .top) {
                Rectangle().fill(Brand.line.opacity(0.7)).frame(height: 0.5)
            }
            .overlay(alignment: .bottom) {
                Rectangle().fill(ringColor.opacity(0.32)).frame(height: 0.8)
            }

            // Isolated Agent Session Canvas
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    VStack(alignment: .leading, spacing: 1.5) {
                        Text(isHuman ? "HUMAN SESSION · ISOLATED WINDOW" : "MCP v2 · ISOLATED AGENT WINDOW")
                            .font(.system(size: 8, weight: .bold))
                            .tracking(0.7)
                            .foregroundStyle(chipTextColor)
                        Text("PR Verification Suite")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(Brand.ink)
                    }
                    Spacer()
                    Text(isHuman ? "Unlocked" : "2 tabs")
                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                        .foregroundStyle(chipTextColor)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2.5)
                        .background(chipBg, in: Capsule())
                }

                VStack(spacing: 6) {
                    AgentTaskRow(
                        title: "Verify checkout layout tokens",
                        detail: "tokens.meadow.example",
                        done: true,
                        tint: ringColor,
                        textTint: chipTextColor
                    )
                    AgentTaskRow(
                        title: "Inspect staging build preview",
                        detail: "app.meadow.example",
                        done: isHuman,
                        tint: ringColor,
                        textTint: chipTextColor
                    )
                    AgentTaskRow(
                        title: "Vault sign-in isolated from agent",
                        detail: "Blind Vault Fill · Zero credential leak",
                        done: true,
                        tint: ringColor,
                        textTint: chipTextColor
                    )
                }

                Spacer(minLength: 0)

                HStack(spacing: 5.5) {
                    Image(systemName: isHuman ? "checkmark.shield.fill" : "shield.lefthalf.filled")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(chipTextColor)
                    Text(isHuman ? "You have full control of this window." : "Scoped MCP grant · One click to take over.")
                        .font(.system(size: 9.2, weight: .medium))
                        .foregroundStyle(Brand.muted)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Brand.surface)
        }
        .frame(width: width, height: height)
        .background(Brand.surface)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(ringColor.opacity(0.85), lineWidth: 1.75)
        )
        .shadow(color: ringColor.opacity(0.22), radius: 22, y: 8)
        .shadow(color: Color.black.opacity(0.14), radius: 14, y: 8)
    }
}

struct AgentTaskRow: View {
    let title: String
    let detail: String
    let done: Bool
    let tint: Color
    let textTint: Color

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: done ? "checkmark.circle.fill" : "circle.dotted")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(textTint)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 10.2, weight: .semibold))
                    .foregroundStyle(Brand.ink)
                    .lineLimit(1)
                Text(detail)
                    .font(.system(size: 8.8, weight: .regular))
                    .foregroundStyle(Brand.muted)
                    .lineLimit(1)
            }
            Spacer()
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6.5)
        .background(Color(hex: 0xFAFAFC), in: RoundedRectangle(cornerRadius: 7.5, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                .strokeBorder(tint.opacity(done ? 0.30 : 0.45), lineWidth: 0.7)
        )
    }
}

// MARK: - OpenGraph Card Renderer (1200x630 static PNG, zero external assets)

struct OGCardView: View {
    var body: some View {
        ZStack(alignment: .topLeading) {
            // Deep Tandem Night editorial canvas with balanced lead + mint whisper glows
            Color(hex: 0x111116)

            RadialGradient(
                colors: [Brand.leadNight.opacity(0.26), Color.clear],
                center: UnitPoint(x: 0.18, y: 0.22),
                startRadius: 20,
                endRadius: 560
            )

            RadialGradient(
                colors: [Brand.mintNight.opacity(0.14), Color.clear],
                center: UnitPoint(x: 0.88, y: 0.82),
                startRadius: 20,
                endRadius: 460
            )

            // Crisp architectural frame border
            RoundedRectangle(cornerRadius: 0)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 2)

            HStack(spacing: 38) {
                // Left Brand & Copy Column
                VStack(alignment: .leading, spacing: 0) {
                    // Canonical Tandem Mark + macOS pill
                    HStack(spacing: 14) {
                        TandemMarkView(leadColor: Brand.leadNight, followerColor: Brand.mintNight)
                            .frame(width: 56, height: 50)

                        HStack(spacing: 6) {
                            Image(systemName: "apple.logo")
                                .font(.system(size: 12, weight: .semibold))
                            Text("NATIVE FOR MACOS")
                                .font(.system(size: 11.5, weight: .bold))
                                .tracking(1.1)
                        }
                        .foregroundStyle(Color(hex: 0xC8C6D8))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.white.opacity(0.07), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.12), lineWidth: 0.8))
                    }
                    .padding(.bottom, 30)

                    // Headline: exact required line "WSurf — Fully private. Fully yours."
                    VStack(alignment: .leading, spacing: 6) {
                        Text("WSurf —")
                            .font(.system(size: 46, weight: .bold))
                            .tracking(-0.8)
                            .foregroundStyle(Color(hex: 0xABA0FF))

                        Text("Fully private.\nFully yours.")
                            .font(.system(size: 52, weight: .bold))
                            .tracking(-1.0)
                            .lineSpacing(2)
                            .foregroundStyle(Color(hex: 0xF5F5F7))
                    }
                    .padding(.bottom, 22)

                    // Subtitle
                    Text("Native macOS browser · WebKit + Chromium\niCloud Sync · MCP v2")
                        .font(.system(size: 19, weight: .medium))
                        .lineSpacing(5)
                        .foregroundStyle(Color(hex: 0xB4B4C2))
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.bottom, 32)

                    Spacer(minLength: 0)

                    // Minimalist feature pills
                    HStack(spacing: 10) {
                        OGFeaturePill(label: "WK · CR Engines", dot: Brand.leadNight)
                        OGFeaturePill(label: "E2EE Sync & Vault", dot: Brand.leadNight)
                        OGFeaturePill(label: "MCP v2 · Take Over", dot: Brand.mintNight)
                    }
                }
                .frame(width: 540, alignment: .leading)
                .padding(.vertical, 56)

                // Right Miniature WSurf UI Preview Card + Agent Micro Window overlay
                ZStack(alignment: .bottomTrailing) {
                    // Main WSurf Day Miniature Window
                    HStack(spacing: 0) {
                        // Sidebar
                        VStack(alignment: .leading, spacing: 0) {
                            TrafficLights(active: true, size: 8, spacing: 5)
                                .padding(.horizontal, 11)
                                .padding(.top, 12)
                                .padding(.bottom, 14)

                            Text("SHARED SPACE")
                                .font(.system(size: 7.5, weight: .bold))
                                .tracking(0.7)
                                .foregroundStyle(Color(hex: 0x8E8E93))
                                .padding(.horizontal, 11)
                                .padding(.bottom, 6)

                            VStack(spacing: 4) {
                                OGMiniRow(icon: "square.grid.2x2", title: "Studio Home", active: true, badge: "WK")
                                OGMiniRow(icon: "cpu", title: "Render Queue", active: false, badge: "CR")
                                OGMiniRow(icon: "lock.rectangle", title: "Client Portal", active: false, badge: nil)
                                OGMiniRow(icon: "moon.zzz.fill", title: "Release Notes", active: false, badge: nil, sleeping: true)
                            }
                            .padding(.horizontal, 7)

                            Spacer()

                            HStack(spacing: 5) {
                                Image(systemName: "lock.icloud.fill")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(Brand.accent)
                                Text("E2EE Sync")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(Brand.muted)
                            }
                            .padding(.horizontal, 11)
                            .padding(.bottom, 12)
                        }
                        .frame(width: 154)
                        .background(Color(hex: 0xEFEEF6))

                        // Content column
                        VStack(spacing: 0) {
                            HStack(spacing: 5) {
                                Image(systemName: "lock.fill")
                                    .font(.system(size: 7.5))
                                    .foregroundStyle(Brand.tertiary)
                                Text("WK")
                                    .font(.system(size: 8, weight: .bold, design: .monospaced))
                                    .foregroundStyle(Brand.accent)
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 1)
                                    .background(Brand.accentWash, in: RoundedRectangle(cornerRadius: 3))
                                Text("studio.fieldguide.example")
                                    .font(.system(size: 9.5, weight: .medium))
                                    .foregroundStyle(Brand.muted)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 10)
                            .frame(height: 24)
                            .frame(maxWidth: .infinity)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 7.5, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 7.5, style: .continuous).strokeBorder(Brand.line.opacity(0.75), lineWidth: 0.6))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)

                            VStack(alignment: .leading, spacing: 10) {
                                Text("FIELD GUIDE · REV 4")
                                    .font(.system(size: 8, weight: .bold))
                                    .tracking(0.8)
                                    .foregroundStyle(Brand.accent)
                                Text("Studio Overview")
                                    .font(.system(size: 16, weight: .bold))
                                    .foregroundStyle(Brand.ink)

                                HStack(spacing: 7) {
                                    MetricTile(label: "Engines", value: "WK · CR")
                                    MetricTile(label: "Vault", value: "Touch ID")
                                }

                                VStack(spacing: 6) {
                                    ForEach([("Tokens & Themes", 0.85), ("Window Modes", 0.68), ("Quiet Memory", 0.54)], id: \.0) { item in
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(item.0)
                                                .font(.system(size: 9.5, weight: .semibold))
                                                .foregroundStyle(Brand.ink)
                                            GeometryReader { g in
                                                ZStack(alignment: .leading) {
                                                    Capsule().fill(Brand.ground).frame(height: 5)
                                                    Capsule().fill(Brand.accent).frame(width: g.size.width * item.1, height: 5)
                                                }
                                            }
                                            .frame(height: 5)
                                        }
                                        .padding(8)
                                        .background(Color(hex: 0xFAFAFC), in: RoundedRectangle(cornerRadius: 7))
                                    }
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(14)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                            .background(Color.white)
                            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .padding([.horizontal, .bottom], 7)
                        }
                        .background(Color(hex: 0xF7F7FA))
                    }
                    .frame(width: 472, height: 392)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.22), lineWidth: 1)
                    )
                    .shadow(color: Color.black.opacity(0.45), radius: 32, y: 16)
                    .offset(x: -18, y: -32)

                    // Floating Tandem Mint Agent Micro Window Card
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(Brand.mintNight)
                                .frame(width: 7.5, height: 7.5)
                            Text("Claude Code · Reading 2 tabs")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(Color(hex: 0xE8FFF8))
                            Spacer()
                            Text("Take Over")
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundStyle(Color(hex: 0x111116))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Brand.mintNight, in: Capsule())
                        }
                        HStack(spacing: 6) {
                            Image(systemName: "lock.shield.fill")
                                .font(.system(size: 9.5))
                                .foregroundStyle(Brand.mintNight)
                            Text("Isolated Agent Micro Window · Blind Vault Fill")
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(Color(hex: 0xB8C7C4))
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .frame(width: 312)
                    .background(Color(hex: 0x181B22).opacity(0.96), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                            .strokeBorder(Brand.mintNight.opacity(0.75), lineWidth: 1.4)
                    )
                    .shadow(color: Brand.mintNight.opacity(0.24), radius: 22, y: 8)
                    .shadow(color: Color.black.opacity(0.42), radius: 14, y: 6)
                }
                .frame(width: 500, height: 460)
            }
            .padding(.horizontal, 62)
            .frame(width: 1200, height: 630)
        }
        .frame(width: 1200, height: 630)
        .clipped()
    }
}

struct OGFeaturePill: View {
    let label: String
    let dot: Color

    var body: some View {
        HStack(spacing: 6.5) {
            Circle().fill(dot).frame(width: 6.5, height: 6.5)
            Text(label)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color(hex: 0xE2E2EC))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color.white.opacity(0.065), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.11), lineWidth: 0.8))
    }
}

struct OGMiniRow: View {
    let icon: String
    let title: String
    let active: Bool
    let badge: String?
    var sleeping: Bool = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(active ? Brand.ground : Brand.muted)
                .frame(width: 13)
            Text(title)
                .font(.system(size: 9.8, weight: active ? .semibold : .regular))
                .foregroundStyle(active ? Brand.ground : Brand.ink)
                .lineLimit(1)
            Spacer(minLength: 2)
            if let badge {
                Text(badge)
                    .font(.system(size: 7.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(active ? Brand.ground : Brand.accent)
                    .padding(.horizontal, 3.5)
                    .padding(.vertical, 1)
                    .background(
                        (active ? Color.white.opacity(0.18) : Brand.accentWash),
                        in: RoundedRectangle(cornerRadius: 3)
                    )
            }
        }
        .padding(.horizontal, 7)
        .frame(height: 24)
        .background(active ? Brand.ink : Color.clear, in: RoundedRectangle(cornerRadius: 6.5, style: .continuous))
        .opacity(sleeping ? 0.55 : 1.0)
    }
}

func downsampleCGImage(_ src: CGImage, width: Int, height: Int) -> CGImage {
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
    guard let ctx = CGContext(
        data: nil, width: width, height: height,
        bitsPerComponent: 8, bytesPerRow: 0,
        space: colorSpace, bitmapInfo: bitmapInfo
    ) else {
        return src
    }
    ctx.interpolationQuality = .high
    ctx.draw(src, in: CGRect(x: 0, y: 0, width: width, height: height))
    return ctx.makeImage() ?? src
}

// MARK: - Frame Rendering CLI

@MainActor
func renderCGImage(scene: String, time: Double) -> CGImage {
    if scene == "og" {
        let renderer = ImageRenderer(content: OGCardView().environment(\.colorScheme, .dark))
        renderer.scale = 2.0 // Render at 2400x1260 then high-quality downsample to razor-sharp 1200x630
        renderer.isOpaque = true
        guard let hiRes = renderer.cgImage else {
            fatalError("ImageRenderer produced nil CGImage for og")
        }
        return downsampleCGImage(hiRes, width: 1200, height: 630)
    }

    let content: AnyView
    switch scene {
    case "hero":
        content = AnyView(HeroDemoView(t: time).environment(\.colorScheme, .light))
    case "spaces":
        content = AnyView(SpacesDemoView(t: time).environment(\.colorScheme, .light))
    case "micro":
        content = AnyView(MicroDemoView(t: time).environment(\.colorScheme, .light))
    default:
        fatalError("Unknown scene: \(scene)")
    }
    let renderer = ImageRenderer(content: content)
    renderer.scale = 2.0 // 960x600 @ 2x = 1920x1200 -> Lanczos downscale to crisp 1280x800 (16:10)
    renderer.isOpaque = true
    guard let img = renderer.cgImage else {
        fatalError("ImageRenderer produced nil CGImage at t=\(time)")
    }
    return img
}

func writePNG(_ image: CGImage, to path: String) {
    let url = URL(fileURLWithPath: path) as CFURL
    guard let dest = CGImageDestinationCreateWithURL(url, UTType.png.identifier as CFString, 1, nil) else {
        fatalError("Failed to create PNG destination: \(path)")
    }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else {
        fatalError("Failed to finalize PNG: \(path)")
    }
}

@main
struct MotionDemosCLI {
    @MainActor static func main() {
        let args = CommandLine.arguments
        guard args.count >= 4 else {
            fputs("Usage:\n  motion-demos <hero|spaces|micro> frames <outdir> <fps> <start> <end>\n  motion-demos <hero|spaces|micro|og> still <out.png> <seconds>\n", stderr)
            exit(2)
        }
        let scene = args[1]
        let mode = args[2]
        switch mode {
        case "still":
            guard args.count == 5, let seconds = Double(args[4]) else { exit(2) }
            let outPath = args[3]
            let img = renderCGImage(scene: scene, time: seconds)
            writePNG(img, to: outPath)
        case "frames":
            guard args.count == 7,
                  let fps = Double(args[4]),
                  let start = Int(args[5]),
                  let end = Int(args[6]) else { exit(2) }
            let outDir = args[3]
            try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
            for i in start..<end {
                let time = Double(i) / fps
                let img = renderCGImage(scene: scene, time: time)
                let file = String(format: "%@/f%04d.png", outDir, i)
                writePNG(img, to: file)
            }
        default:
            exit(2)
        }
    }
}
