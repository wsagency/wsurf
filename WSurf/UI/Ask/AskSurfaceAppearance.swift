// SPDX-FileCopyrightText: 2026 Kavoye
// SPDX-License-Identifier: Apache-2.0 AND BUSL-1.1
// Modified for WSurf by wsagency in 2026; based on Linen by Kavoye.
// Linen portions: Apache-2.0; WSurf modifications: BUSL-1.1. See NOTICE.

import SwiftUI

enum AskSurfaceStatus: Equatable {
    case listening
    case warning
    case agent

    var color: Color {
        switch self {
        case .listening:
            Theme.danger
        case .warning:
            Theme.warning
        case .agent:
            Theme.assistant
        }
    }
}

struct AskSurfaceBackdrop: View {
    let placement: AskSurface.Placement
    let status: AskSurfaceStatus?
    let isThinking: Bool
    let isRunning: Bool

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: placement.cornerRadius, style: .continuous)
                .fill(fillStyle)

            if let status {
                FluidWaves(color: status.color, motion: waveMotion)
                    .opacity(isThinking ? 0.42 : (isRunning || status == .listening ? 0.36 : 0.2))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: placement.cornerRadius, style: .continuous))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var fillStyle: AnyShapeStyle {
        AnyShapeStyle(Color.clear)
    }

    private var waveMotion: FluidWaves.Motion {
        if isThinking {
            return .thinking
        }
        if isRunning || status == .listening {
            return .active
        }
        return .calm
    }
}

struct AskSurfaceBorder: View {
    let cornerRadius: CGFloat
    let isPrivate: Bool
    let status: AskSurfaceStatus?
    let isFocused: Bool

    var body: some View {
        Group {
            if isPrivate {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        status == .listening ? Theme.danger.opacity(0.55) : Color.white.opacity(0.35),
                        style: StrokeStyle(lineWidth: 1, dash: [4, 3])
                    )
            } else {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: 1)
            }
        }
        .allowsHitTesting(false)
    }

    private var borderColor: Color {
        if status == .listening {
            return Theme.danger.opacity(0.55)
        }
        if status == .warning {
            return Theme.warning.opacity(0.45)
        }
        return .clear
    }
}

struct AskSurfaceMaterial: ViewModifier {
    let placement: AskSurface.Placement
    let tint: Color?
    let cornerRadius: CGFloat
    let isPrivate: Bool

    @Environment(\.colorScheme) private var scheme

    /// macOS cross-fades a material's own `.tint` below SwiftUI, so the glass is
    /// held constant and every colour is painted over it instead.
    private var wash: Color {
        if isPrivate {
            return Color(red: 0.12, green: 0.11, blue: 0.15).opacity(0.94)
        }
        guard let tint else { return .clear }
        return tint.opacity(scheme == .dark ? 0.13 : 0.09)
    }

    func body(content: Content) -> some View {
        content
            .background {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(wash)
            }
            .chromeGlass(in: .rect(cornerRadius: cornerRadius, style: .continuous))
    }
}

extension PageSecurity {
    var symbol: String? {
        switch self {
        case .secure:
            "lock.fill"
        case .pending:
            "lock"
        case .insecure:
            "lock.open.fill"
        case .mixed:
            "lock.trianglebadge.exclamationmark.fill"
        case .none:
            nil
        }
    }

    var tint: Color {
        switch self {
        case .secure:
            .green
        case .pending:
            .secondary
        case .insecure:
            .red
        case .mixed:
            .orange
        case .none:
            .secondary
        }
    }

    var label: LocalizedStringResource {
        switch self {
        case .secure:
            "Connection is secure"
        case .pending:
            "Checking the connection"
        case .mixed:
            "Parts of this page aren’t encrypted"
        case .insecure:
            "Connection is not secure"
        case .none:
            "No connection to check"
        }
    }
}

struct AskRestingLine: View {
    let model: AskSurfaceModel
    private var placement: AskSurface.Placement {
        model.placement
    }
    let content: AskRestingContent
    let security: PageSecurity
    @Environment(\.windowColorScheme) private var windowColorScheme

    private func compactAddress(host: String, port: String) -> Text {
        var suffix = AttributedString(port)
        suffix.foregroundColor = urlInk?.opacity(0.6) ?? .secondary
        return Text(AttributedString(host) + suffix)
    }

    var body: some View {
        HStack(spacing: 5) {
            switch content {
            case .transcript(let live):
                Group {
                    if live.isEmpty {
                        Text("Listening…")
                    } else {
                        Text(verbatim: live)
                    }
                }
                .font(.system(size: placement.textSize, weight: .medium))
                .foregroundStyle(live.isEmpty ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.primary))
                .lineLimit(1)
                .truncationMode(.head)

            case .agent(let message):
                Text(verbatim: message)
                    .font(.system(size: placement.textSize, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(placement.messageLineLimit)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
                    .truncationMode(.tail)
                    .contentTransition(.opacity)
                    .id(message)
                    .transition(.opacity)

            case .notice(let notice):
                Text(verbatim: notice)
                    .font(.system(size: placement.textSize, weight: .medium))
                    .foregroundStyle(security == .insecure ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
                    .transition(.opacity)

            case .status(let status):
                Text(verbatim: status)
                    .font(.system(size: placement.textSize))
                    .foregroundStyle(Theme.warning)
                    .lineLimit(1)
                    .truncationMode(.head)

            case .placeholder(let words):
                Text(verbatim: words)
                    .font(.system(size: placement.textSize))
                    .foregroundStyle(.tertiary)

            case .address(let host, let scheme, let rest):
                if let symbol = security.symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(Theme.controlOverride(in: windowColorScheme) ?? security.tint)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                if let engine = model.addressEngine, let tab = model.browser.activeTab {
                    let origin = model.browser.siteOrigin(for: tab)
                    let next: BrowserEngine = engine == .webKit ? .chromium : .webKit
                    Button {
                        Task { _ = await model.browser.setEngine(next, for: tab) }
                    } label: {
                        Text(verbatim: engine == .webKit ? "WK" : "CR")
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(Theme.controlOverride(in: windowColorScheme) ?? .secondary)
                            .frame(width: 20, height: 14, alignment: .center)
                            .background(.quaternary, in: .rect(cornerRadius: 3))
                            .frame(height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .contextMenu { SiteEngineChoices(browser: model.browser, tab: tab) }
                    .disabled(origin.isEmpty || SitePermissions.webKitOnlyOrigins.contains(origin))
                    .accessibilityLabel(Text("Browser Engine"))
                    .accessibilityValue(Text(engine.label))
                    .help("Switch this tab to \(String(localized: next.label))")
                }
                Button(action: model.focusForEditing) {
                    if scheme.isEmpty {
                        compactAddress(host: host, port: rest)
                            .font(.system(size: placement.textSize))
                            .foregroundStyle(hostStyle)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    } else {
                        FullAddressLine(
                            address: AddressText(scheme: scheme, host: host, rest: rest),
                            fontSize: placement.textSize,
                            hostStyle: urlInk.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.primary),
                            detailStyle: urlInk.map { AnyShapeStyle($0.opacity(0.6)) } ?? AnyShapeStyle(.tertiary)
                        )
                    }
                }
                .buttonStyle(.plain)
                .accessibilityHidden(true)
                .help(Text(verbatim: content.tooltip(engine: model.addressEngine)))
            }
        }
    }
}

extension AskRestingLine {
    /// The theme's own address ink, which only the toolbar wears.
    private var urlInk: Color? {
        placement == .toolbar ? Theme.urlOverride : nil
    }

    private var hostStyle: AnyShapeStyle {
        urlInk.map { AnyShapeStyle($0) } ?? (security == .insecure ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
    }
}

/// The whole address on one line with the website name drawn strongest. When the line is short, the path and query give
/// way first, so the host is never cut while there is room for it.
struct FullAddressLine: View {
    let address: AddressText
    let fontSize: CGFloat
    var hostStyle = AnyShapeStyle(.primary)
    var detailStyle = AnyShapeStyle(.tertiary)
    /// Tests read the host's laid-out width here.
    var onHostWidth: ((CGFloat) -> Void)?

    var body: some View {
        HStack(spacing: 0) {
            Group {
                Text(verbatim: address.scheme)
                    .foregroundStyle(detailStyle)
                Text(verbatim: address.host)
                    .foregroundStyle(hostStyle)
                    .fontWeight(.medium)
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { onHostWidth?($0) }
            }
            .layoutPriority(1)
            Text(verbatim: address.rest)
                .foregroundStyle(detailStyle)
                .truncationMode(.tail)
        }
        .font(.system(size: fontSize))
        .lineLimit(1)
    }
}

struct AskKeyHints: View {
    let typed: String
    let agentOnly: Bool
    let onReturn: () -> Void
    let onCommandReturn: () -> Void

    private var returnVerb: LocalizedStringResource {
        BrowserModel.looksLikeLocation(typed) ? "go" : "search"
    }

    private var agentOnlyReturnVerb: LocalizedStringResource {
        BrowserModel.looksLikeLocation(typed) ? "go" : "ask"
    }

    var body: some View {
        if typed.isEmpty {
            HStack(spacing: 4) {
                Text("hold")
                KeyCaps(caps: ActivationSettings.talk.caps)
                Text("to speak")
            }
            .font(Theme.Font.caption)
            .foregroundStyle(.tertiary)
            .accessibilityHidden(true)
        } else if typed.hasPrefix("@") {
            AskKeyHint(caps: ["↩"], verb: "ask", action: onReturn)
        } else if agentOnly {
            AskKeyHint(caps: ["↩"], verb: agentOnlyReturnVerb, action: onReturn)
        } else {
            HStack(spacing: 1) {
                AskKeyHint(caps: ["↩"], verb: returnVerb, action: onReturn)
                AskKeyHint(caps: ["⌘", "↩"], verb: "ask", action: onCommandReturn)
            }
        }
    }
}

private struct AskKeyHint: View {
    let caps: [String]
    let verb: LocalizedStringResource
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                KeyCaps(caps: caps)
                Text(verb)
                    .font(Theme.Font.caption)
                    .foregroundStyle(hovering ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
            }
            .padding(.horizontal, 4)
            .frame(height: 22)
            .hoverBackground(isActive: hovering, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(Theme.Motion.quick, value: hovering)
        .accessibilityLabel(Text(verb))
    }
}
