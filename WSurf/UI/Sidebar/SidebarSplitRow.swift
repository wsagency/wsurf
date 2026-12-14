// SPDX-FileCopyrightText: 2026 Kavoye
// SPDX-License-Identifier: Apache-2.0 AND BUSL-1.1
// Modified for WSurf by wsagency in 2026; based on Linen by Kavoye.
// Linen portions: Apache-2.0; WSurf modifications: BUSL-1.1. See NOTICE.

import AppKit
import SwiftUI

nonisolated enum SplitRowInteraction: Equatable {
    case wholeRow
    case perPane

    static func mode(isOnScreen: Bool) -> SplitRowInteraction {
        isOnScreen ? .perPane : .wholeRow
    }

    static func activationTarget(clicked: UUID, leader: UUID, mode: SplitRowInteraction) -> UUID {
        mode == .wholeRow ? leader : clicked
    }
}

struct SidebarSplitRow: View {
    let leading: BrowserTab
    let split: TabSplit
    let depth: Int
    let context: SidebarRowContext

    private var browser: BrowserModel {
        context.browser
    }
    private var coordinator: AppCoordinator {
        context.coordinator
    }
    private var item: SidebarItem {
        .tab(leading.id)
    }

    private var lineHeight: CGFloat {
        SidebarMetrics.rowHeight(settings: BrowserSettings.application)
    }

    private var isLifted: Bool {
        context.isLifted(item)
    }
    @Environment(\.sidebarStyle) private var sidebarStyle

    @State private var hoveringRow = false
    @State private var rowFrame = SidebarRowFrame()

    private var interaction: SplitRowInteraction {
        .mode(isOnScreen: isOnScreen)
    }

    private var isSelected: Bool {
        split.tabs.contains { context.isSelected(.tab($0)) }
    }

    private var isOnScreen: Bool {
        browser.isVisibleInSplit(leading)
    }

    private var style: SidebarRowStyle {
        browser.rowStyle(ofSplitLedBy: leading, isMarked: isSelected, paletteOpen: coordinator.isNewTabPaletteOpen)
    }

    private var radius: CGFloat {
        depth == 0 ? Theme.Radius.row : FolderSection.rowRadius(depth: depth - 1)
    }

    private var shape: TabSplit {
        sidebarStyle == .icons ? split.stackedSidebarShape : split.sidebarShape
    }

    private var lineCount: Int {
        shape.sidebarLineCount
    }

    private var height: CGFloat {
        lineCount > 1
            ? lineHeight * CGFloat(lineCount) + SidebarMetrics.rowVerticalSpacing(settings: BrowserSettings.application) * CGFloat(lineCount - 1)
            : lineHeight
    }

    private var carried: [SidebarItem] {
        browser.withSplitMembers([item])
    }

    var body: some View {
        GeometryReader { proxy in
            let layout = SplitLayout(
                grid: shape,
                size: proxy.size,
                gutter: SidebarMetrics.rowVerticalSpacing(settings: BrowserSettings.application)
            )
            ZStack(alignment: .topLeading) {
                ForEach(split.tabs, id: \.self) { id in
                    if let tab = browser.tab(id: id), let rect = layout.slot(of: id) {
                        SplitRowCell(
                            tab: tab,
                            shape: hoverShape(for: rect, in: proxy.size),
                            isNarrow: rect.width < 68,
                            answersAlone: interaction == .perPane,
                            context: context,
                            onTap: tapped
                        )
                        .frame(width: rect.width, height: rect.height)
                        .offset(x: rect.minX, y: rect.minY)
                    }
                }
                ForEach(layout.seams) { seam in
                    seamLine(seam)
                }
            }
        }
        .frame(height: height)
        .sidebarRowSelectionEffect(
            isSelected: style.emphasis != .resting,
            isHovering: interaction == .wholeRow && hoveringRow,
            radius: radius
        )
        .opacity(isLifted ? 0 : 1)
        .contentShape(Rectangle())
        .onHover { over in
            withAnimation(Theme.Motion.quick) { hoveringRow = over }
            if over {
                coordinator.tabPreview.hover(.split(split, panes), anchor: context.windowFrame(of: item))
            } else {
                coordinator.tabPreview.unhover(panes.first?.id ?? leading.id)
            }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(context.space)) } action: {
            rowFrame.measure(item, at: $0, in: context.frames)
            context.followPreview(of: item, id: panes.first?.id ?? leading.id)
        }
        .onAppear { rowFrame.appear(item, in: context.frames) }
        .onDisappear {
            coordinator.tabPreview.unhover(panes.first?.id ?? leading.id)
            rowFrame.forget(item, in: context.frames)
        }
        .contextMenu { menu }
    }

    private func seamLine(_ seam: SplitSeam) -> some View {
        Color.clear
            .frame(width: seam.rect.width, height: seam.rect.height)
            .overlay {
                Rectangle()
                    .fill(Theme.Wash.strong)
                    .frame(
                        width: seam.axis == .sideBySide ? 1 : max(0, seam.rect.width - 14),
                        height: seam.axis == .sideBySide ? min(14, seam.rect.height) : 1
                    )
            }
            .offset(x: seam.rect.minX, y: seam.rect.minY)
    }

    private func hoverShape(for rect: CGRect, in size: CGSize) -> UnevenRoundedRectangle {
        let left = rect.minX < 0.5
        let right = rect.maxX > size.width - 0.5
        let top = rect.minY < 0.5
        let bottom = rect.maxY > size.height - 0.5
        return UnevenRoundedRectangle(
            topLeadingRadius: left && top ? radius : 0,
            bottomLeadingRadius: left && bottom ? radius : 0,
            bottomTrailingRadius: right && bottom ? radius : 0,
            topTrailingRadius: right && top ? radius : 0
        )
    }

    private func tapped(_ tab: BrowserTab) {
        let modifiers = NSEvent.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers.contains(.shift) {
            context.selection.hold(context.activeItem)
            context.selection.extend(to: item, in: browser.sidebarTree) {
                browser.folder(id: $0)?.isExpanded ?? false
            }
        } else if modifiers.contains(.command) {
            context.selection.hold(context.activeItem)
            context.selection.toggle(item)
        } else {
            context.selection.anchor(on: item)
            let target = SplitRowInteraction.activationTarget(
                clicked: tab.id,
                leader: leading.id,
                mode: interaction
            )
            if let opened = browser.tab(id: target) {
                coordinator.openTab(opened)
            }
        }
        context.selection.excludeFavorites(browser.favorites)
    }

    private var panes: [BrowserTab] {
        split.tabs.compactMap { browser.tab(id: $0) }
    }

    @ViewBuilder
    private var menu: some View {
        ExternalControlMenuItems(tabs: panes, coordinator: coordinator)
        SidebarLinkMenuItems(tabs: panes, coordinator: coordinator)
        SidebarFavoriteMenuItems(tabs: panes, browser: browser)

        if let axis = split.axis {
            Button {
                browser.setSplitAxis(axis == .stacked ? .sideBySide : .stacked, containing: leading)
            } label: {
                if axis == .stacked {
                    Label("Place Side by Side", systemImage: "rectangle.split.2x1")
                } else {
                    Label("Stack Pages", systemImage: "rectangle.split.2x1")
                }
            }
        }
        Button {
            browser.dissolveSplit(containing: leading)
        } label: {
            Label("Exit Split", systemImage: "rectangle")
        }
        Divider()

        SidebarFolderMenuItems(items: carried, browser: browser)

        if panes.contains(where: { !$0.isDeferred }) {
            Button {
                FolderContextMenu.unloadTabs(carried, coordinator: coordinator, browser: browser)
            } label: {
                Label("Unload Tabs", systemImage: "arrow.uturn.down")
            }
        }
        Button(role: .destructive) {
            browser.close(panes.map { .tab($0.id) })
        } label: {
            Label("Remove Tabs", systemImage: "xmark")
        }
    }
}

private struct SplitRowCell: View {
    let tab: BrowserTab
    let shape: UnevenRoundedRectangle
    let isNarrow: Bool
    let answersAlone: Bool
    let context: SidebarRowContext
    let onTap: (BrowserTab) -> Void

    @Environment(\.sidebarStyle) private var sidebarStyle
    @Environment(\.sidebarIconTint) private var folderIconTint
    private var inkSource = SidebarRowInkSource()
    @State private var hovering = false
    @State private var controlsWidth: CGFloat = 0
    @State private var windowFrame: CGRect = .zero

    private var browser: BrowserModel {
        context.browser
    }
    private var coordinator: AppCoordinator {
        context.coordinator
    }

    /// Only the pane in focus is current; the other keeps the glass of the row to show that it is on screen too.
    private var style: SidebarRowStyle {
        browser.rowStyle(
            of: tab,
            isMarked: false,
            paletteOpen: coordinator.isNewTabPaletteOpen,
            increasedContrast: inkSource.increasedContrast
        )
    }

    private var ink: SidebarRowInk {
        inkSource.ink(for: style, isDeferred: tab.isDeferred)
    }

    private var showsPinReturn: Bool {
        sidebarStyle == .full && tab.isAwayFromPin && hovering && answersAlone
    }

    private var showsTitle: Bool {
        sidebarStyle == .full && !isNarrow
    }

    private var titleMask: some View {
        let covered = answersAlone && hovering ? controlsWidth : 0
        return HStack(spacing: 0) {
            Rectangle()
            LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                .frame(width: covered > 0 ? 14 : 0)
            Color.clear
                .frame(width: covered)
        }
    }

    var body: some View {
        HStack(spacing: SidebarMetrics.rowIconSpacing) {
            if showsPinReturn {
                SplitRowPinReturn(help: String(localized: "Back to \(pinnedPageName(of: tab))")) {
                    browser.returnToPin(tab)
                }
            } else {
                let icon = ink.iconStyle(
                    folderTint: folderIconTint,
                    colorsFavicon: BrowserSettings.application.chromeShape.colorsFavicons,
                    isDeferred: tab.isDeferred
                )
                TabIcon(tab: tab, tint: icon.tint, colorsFavicon: icon.colorsFavicon)
                    .sidebarNewMark(ink)
                    .sidebarRowName(
                        tab.title,
                        style: style,
                        isIconOnly: !showsTitle,
                        isPlayingAudio: tab.isPlayingAudio,
                        isMuted: tab.isMuted
                    )
                    .overlay(alignment: .topTrailing) {
                        if sidebarStyle == .icons, tab.isPlayingAudio || tab.isMuted {
                            SidebarCompactAudioBadge(isMuted: tab.isMuted) {
                                coordinator.toggleMute(tab: tab)
                            }
                            .offset(x: 7, y: -6)
                        }
                    }
                    .overlay(alignment: .bottomTrailing) {
                        ExternalControlMark(tab: tab, coordinator: coordinator, isCompact: true)
                    }
            }

            if sidebarStyle == .full, tab.isPlayingAudio || tab.isMuted {
                SidebarTabMuteButton(
                    isMuted: tab.isMuted,
                    isInverse: ink.inverse != nil,
                    inverseColor: ink.text
                ) {
                    coordinator.toggleMute(tab: tab)
                }
            }

            if showsTitle {
                Text(verbatim: tab.title)
                    .font(ink.titleFont)
                    .foregroundStyle(ink.text)
                    .lineLimit(1)
                    .sidebarRowAccessibility(style, isPlayingAudio: tab.isPlayingAudio, isMuted: tab.isMuted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .mask(alignment: .leading) { titleMask }
                    .sidebarTitleCentered()
                if !hovering, tab.isDeferred, !tab.loadedOnOtherMacs.isEmpty {
                    LoadedOnMacLabel(tab: tab, color: ink.text)
                }
            }
        }
        .overlay(alignment: .trailing) {
            if sidebarStyle == .full, answersAlone {
                SidebarTabActionButton(tab: tab, coordinator: coordinator)
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: {
                        controlsWidth = $0
                    }
                    .opacity(hovering ? 1 : 0)
                    .allowsHitTesting(hovering)
            }
        }
        .padding(.horizontal, SidebarMetrics.rowContentPadding(style: sidebarStyle))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sidebarInverse(ink, in: shape)
        .sidebarHoverFill(isHovering: answersAlone && hovering && style.emphasis != .current, in: shape)
        .contentShape(Rectangle())
        .help(showsTitle ? Text(verbatim: tab.remoteLoadDescription ?? "") : tab.sidebarTabHelp)
        .onTapGesture { onTap(tab) }
        .onMiddleClick {
            coordinator.tabPreview.dismiss()
            coordinator.unloadTab(tab)
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
            windowFrame = frame
            coordinator.tabPreview.moved(tab.id, anchor: frame)
        }
        .onHover { over in
            withAnimation(Theme.Motion.quick) { hovering = over }
            if over {
                coordinator.tabPreview.hover(tab, anchor: windowFrame)
            } else {
                coordinator.tabPreview.unhover(tab.id)
            }
        }
        .onDisappear { coordinator.tabPreview.unhover(tab.id) }
    }
}

private struct SplitRowPinReturn: View {
    let help: String
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "arrow.uturn.backward")
                .font(Theme.Font.badge)
                .foregroundStyle(hovering ? Color.primary : Color.secondary)
                .frame(width: SidebarMetrics.rowIconSize, height: SidebarMetrics.rowIconSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { over in
            withAnimation(Theme.Motion.quick) { hovering = over }
        }
        .help(Text(verbatim: help))
    }
}
