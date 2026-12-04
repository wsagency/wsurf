// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import AppKit
import SwiftUI

/// What a row draws with for its `SidebarRowStyle`: the text color, the inverse fill of a current row, and the
/// environment that row's content draws in. The colors come from `SidebarRowStyle.colors`.
struct SidebarRowInk {
    /// How the content of a row on an inverse fill sees its surroundings. The fill is the row's own ground, so
    /// icons, hover washes and `.secondary` text follow it instead of the sidebar.
    struct Inverse {
        let fill: Color
        let scheme: ColorScheme
        let isLight: Bool
        let wash: ChromeWash
    }

    let style: SidebarRowStyle
    /// Title and icon color of a row that is not inverse.
    let resting: Color
    let colors: SidebarRowStyle.Colors?
    /// The sidebar behind the row. It rings the new-tab dot so the dot does not run into the icon.
    var ground: Color = .clear

    var inverse: Inverse? {
        guard style.emphasis == .current, let colors else { return nil }
        return Inverse(
            fill: Color(nsColor: colors.fill),
            scheme: colors.fillIsLight ? .light : .dark,
            isLight: colors.fillIsLight,
            wash: .of(colors.fill, isLight: colors.fillIsLight)
        )
    }

    /// Title and icon color: the sidebar ground on an inverse row, the sidebar's text color otherwise.
    var text: Color {
        guard style.emphasis == .current, let colors else { return resting }
        return Color(nsColor: colors.content)
    }

    /// The new-tab dot: the accent where it shows against the sidebar, ink otherwise.
    var mark: Color? {
        colors?.mark(style.mark).map { Color(nsColor: $0) }
    }

    /// The tint and the favicon style of a row's icon. A row inside a folder that tints its icons draws them in that
    /// color, as a monochrome, however the theme draws favicons. A current row keeps its own ink: the folder's color
    /// would not read on its inverse fill.
    func iconStyle(folderTint: Color?, colorsFavicon: Bool, isDeferred: Bool) -> (tint: Color, colorsFavicon: Bool) {
        guard let folderTint, inverse == nil else { return (text, colorsFavicon) }
        return (isDeferred ? folderTint.opacity(ThemeVariant.unloadedOpacity) : folderTint, false)
    }

    /// A heavier title says a tab is new without relying on color.
    var titleFont: Font {
        let settings = BrowserSettings.application
        return style.mark == .none ? settings.sidebarFont : settings.sidebarEmphasizedFont
    }

    /// The badge of a collapsed folder that holds the current tab: the same two colors, on a small shape.
    var badge: (fill: Color, text: Color)? {
        guard style.marksCurrentTab, let colors else { return nil }
        return (Color(nsColor: colors.fill), Color(nsColor: colors.content))
    }
}

extension EnvironmentValues {
    /// The color of the nearest folder around a row that tints its icons, or nil when none does.
    @Entry var sidebarIconTint: Color?
}

/// The sidebar's `chromeWash`, held so that a row observes it only when the row draws on it. Reading `wash` observes it;
/// holding the ground does not. A resting row draws only its ink, so while a theme slider moves the sidebar's color
/// it stays as it is instead of evaluating its body at every step; a marked or current row reads the wash and follows.
final class SidebarGround: Observable {
    private let registrar = ObservationRegistrar()
    private var stored: ChromeWash

    init(_ wash: ChromeWash = .neutral) {
        stored = wash
    }

    var wash: ChromeWash {
        registrar.access(self, keyPath: \.wash)
        return stored
    }

    /// Tells the rows that read the wash, and only when it really changes.
    func update(_ wash: ChromeWash) {
        guard wash != stored else { return }
        registrar.withMutation(of: self, keyPath: \.wash) { stored = wash }
    }
}

extension EnvironmentValues {
    /// nil outside a sidebar: a row there draws on `ChromeWash.neutral`, as it did on the default `chromeWash`.
    @Entry var sidebarGround: SidebarGround?
}

private struct SidebarGroundProvider: ViewModifier {
    let wash: ChromeWash
    @State private var ground = SidebarGround()

    func body(content: Content) -> some View {
        // Before the rows below evaluate, in the same update, so a row on the ground never lags a frame behind it.
        ground.update(wash)
        return content
            .environment(\.chromeWash, wash)
            .environment(\.sidebarGround, ground)
    }
}

extension View {
    /// Sets `chromeWash` for a sidebar's rows, and the `sidebarGround` their `SidebarRowInkSource` reads it through.
    func sidebarWash(_ wash: ChromeWash) -> some View {
        modifier(SidebarGroundProvider(wash: wash))
    }
}

/// What a row reads from its surroundings to draw a `SidebarRowStyle`. Every kind of row keeps one, so none of
/// them reads the environment on its own. The wash comes through `sidebarGround`, so set it with `sidebarWash(_:)`.
struct SidebarRowInkSource: DynamicProperty {
    @Environment(\.windowColorScheme) private var windowScheme
    @Environment(\.sidebarIsFloating) private var isFloating
    @Environment(\.colorScheme) private var scheme
    @Environment(\.sidebarGround) private var ground
    @Environment(\.colorSchemeContrast) private var contrast

    var increasedContrast: Bool {
        contrast == .increased
    }

    func ink(for style: SidebarRowStyle, isDeferred: Bool = false) -> SidebarRowInk {
        let settings = BrowserSettings.application
        let resting = settings.sidebarTextColor(isDeferred: isDeferred, scheme: windowScheme, isFloating: isFloating)
        guard style.emphasis == .current || style.marksCurrentTab || style.mark != .none else {
            return SidebarRowInk(style: style, resting: resting, colors: nil)
        }
        let groundColor = (ground?.wash ?? .neutral).groundColor
        return SidebarRowInk(
            style: style,
            resting: resting,
            colors: SidebarRowStyle.colors(
                text: SidebarRowStyle.srgb(settings.sidebarTextColor(scheme: windowScheme, isFloating: isFloating), scheme: windowScheme),
                ground: groundColor,
                accent: SidebarRowStyle.srgb(Theme.accent, scheme: scheme)
            ),
            ground: Color(nsColor: groundColor)
        )
    }
}

/// The dot on a new tab, ringed in the sidebar color. Its middle is on the icon's trailing edge, 2 pt below the top
/// of the icon, so the ring reaches 2 pt above it and stays inside the row at the shortest height.
private struct SidebarNewMark: View {
    let color: Color
    let ring: Color

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 6, height: 6)
            .background { Circle().fill(ring).padding(-1) }
            .offset(x: 3, y: -1)
            .accessibilityHidden(true)
    }
}

/// Holds one title so that the middle of its capitals is the middle of the layout. An alignment guide would move the
/// title, but the row would still center the bounds of everything in it, and those are lopsided once the title is
/// moved. Here the bounds are balanced around the middle of the capitals, so the row centers that.
private struct SidebarTitleLayout: Layout {
    /// How far above the baseline the middle of the capitals is. `nil` keeps the title centered on its own box.
    let midline: CGFloat?

    private func measure(_ subview: LayoutSubview, in proposal: ProposedViewSize) -> (size: CGSize, middle: CGFloat) {
        let dimensions = subview.dimensions(in: proposal)
        let middle = midline.map { dimensions[.firstTextBaseline] - $0 } ?? dimensions.height / 2
        return (CGSize(width: dimensions.width, height: dimensions.height), middle)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        let (size, middle) = measure(subview, in: proposal)
        return CGSize(width: size.width, height: 2 * max(middle, size.height - middle))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let subview = subviews.first else { return }
        let (size, middle) = measure(subview, in: proposal)
        subview.place(
            at: CGPoint(x: bounds.minX, y: bounds.midY - middle),
            proposal: ProposedViewSize(width: bounds.width, height: size.height)
        )
    }
}

extension View {
    /// Centers a title on the middle of its capitals instead of on its line box, whose middle follows the font's
    /// ascent and descent and changes with the font. Put it on the title in a row, so the icon beside it, which is
    /// centered on the row, meets the capitals' middle at every font and icon size.
    /// A column that grows a second line keeps the center of both lines (`applies: false`).
    func sidebarTitleCentered(_ applies: Bool = true, scale: CGFloat = 1) -> some View {
        SidebarTitleLayout(
            midline: applies ? BrowserSettings.application.sidebarTitle(scale: scale).midline : nil
        ) { self }
    }

    /// The new-tab dot on the top trailing edge of an icon. A row that is not new is left as it is.
    func sidebarNewMark(_ ink: SidebarRowInk) -> some View {
        overlay(alignment: .topTrailing) {
            if let mark = ink.mark {
                SidebarNewMark(color: mark, ring: ink.ground)
            }
        }
    }

    /// Tells VoiceOver that a row is selected and what it holds. Put it on the element that carries the row's
    /// name: its title, or its icon in the icons-only sidebar.
    func sidebarRowAccessibility(
        _ style: SidebarRowStyle,
        isPlayingAudio: Bool = false,
        isMuted: Bool = false
    ) -> some View {
        accessibilityAddTraits(style.isSelected ? .isSelected : [])
            .accessibilityValue(
                SidebarAudioAccessibility.accessibilityValue(
                    status: style.spokenStatus,
                    isPlayingAudio: isPlayingAudio,
                    isMuted: isMuted
                )
            )
    }

    /// The icon of a row that has no title on screen: it names the row and carries its state.
    @ViewBuilder
    func sidebarRowName(
        _ name: String,
        style: SidebarRowStyle,
        isIconOnly: Bool,
        isPlayingAudio: Bool = false,
        isMuted: Bool = false
    ) -> some View {
        if isIconOnly {
            accessibilityLabel(Text(verbatim: name))
                .sidebarRowAccessibility(style, isPlayingAudio: isPlayingAudio, isMuted: isMuted)
        } else {
            self
        }
    }

    /// Fills `shape` with the inverse fill of a current row and draws the content in the environment of that
    /// fill. A row that is not current is left as it is.
    func sidebarInverse<S: Shape>(_ ink: SidebarRowInk, in shape: S) -> some View {
        modifier(SidebarInverseRow(inverse: ink.inverse, shape: shape))
    }
}

/// Spoken audio state appended to sidebar tab, split, and favorite VoiceOver values.
enum SidebarAudioAccessibility {
    static func spokenLabel(isPlayingAudio: Bool, isMuted: Bool) -> LocalizedStringResource? {
        if isMuted {
            return "Audio muted"
        }
        if isPlayingAudio {
            return "Playing audio"
        }
        return nil
    }

    static func accessibilityValue(
        status: String?,
        isPlayingAudio: Bool,
        isMuted: Bool
    ) -> String {
        var parts: [String] = []
        if let status, !status.isEmpty {
            parts.append(status)
        }
        if let audio = spokenLabel(isPlayingAudio: isPlayingAudio, isMuted: isMuted) {
            parts.append(String(localized: audio))
        }
        return parts.joined(separator: ", ")
    }
}

private struct SidebarInverseRow<S: Shape>: ViewModifier {
    let inverse: SidebarRowInk.Inverse?
    let shape: S

    @Environment(\.colorScheme) private var scheme
    @Environment(\.chromeIsLight) private var isLight
    @Environment(\.chromeWash) private var wash

    func body(content: Content) -> some View {
        content
            .environment(\.colorScheme, inverse?.scheme ?? scheme)
            .environment(\.chromeIsLight, inverse?.isLight ?? isLight)
            .environment(\.chromeWash, inverse?.wash ?? wash)
            .environment(\.ignoresControlOverride, inverse != nil)
            .background {
                if let inverse {
                    shape.fill(inverse.fill)
                }
            }
    }
}
