// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import SwiftUI

enum OnboardingTourScene: Int, CaseIterable, Identifiable {
    case tabs
    case sleeping
    case shared
    case vault
    case mcp

    var id: Int {
        rawValue
    }

    var next: OnboardingTourScene {
        let all = Self.allCases
        return all[(rawValue + 1) % all.count]
    }

    var pillTitle: LocalizedStringResource {
        switch self {
        case .tabs:
            "Tabs"
        case .sleeping:
            "Unloading"
        case .shared:
            "Shared"
        case .vault:
            "Vault"
        case .mcp:
            "MCP"
        }
    }

    var caption: LocalizedStringResource {
        switch self {
        case .tabs:
            "Pin everyday pages at the top of each Space while regular tabs stay organized below."
        case .sleeping:
            "Inactive tabs sleep to free memory while keeping their place and link, and wake on a click."
        case .shared:
            "Share a Space across your Macs over opt-in iCloud sync while each Mac keeps its own active tab and local cookies."
        case .vault:
            "Switch between WebKit and Chromium per site while WSurf’s encrypted vault autofills across both."
        case .mcp:
            "Connect Claude Code, Codex, Cursor or any MCP agent to tabs you share while private tabs and your Vault stay protected."
        }
    }
}

private struct PlaybackAdvanceKey: Equatable {
    let scene: OnboardingTourScene
    let isPlaying: Bool
    let reduceMotion: Bool
}

private struct BeatsKey: Equatable {
    let scene: OnboardingTourScene
    let reduceMotion: Bool
}

extension OnboardingUI {
    struct TourScreen: View {
        let coordinator: AppCoordinator
        let model: OnboardingModel
        let clock: ShimmerClock

        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        @State private var activeScene: OnboardingTourScene = .tabs
        @State private var isPlaying = true
        @State private var phase = 0

        private var displayedPhase: Int {
            reduceMotion ? 2 : phase
        }

        var body: some View {
            Screen(scrollable: true) {
                Heading(
                    title: "See how WSurf works",
                    caption: "A quick look at tabs, memory, sharing, your encrypted vault and AI agents."
                )

                TourStage(scene: activeScene, phase: displayedPhase)
                    .frame(width: OnboardingUI.columnWidth, height: 248)
                    .padding(.top, 22)

                controlsRow
                    .frame(width: OnboardingUI.columnWidth)
                    .padding(.top, 12)

                Text(activeScene.caption)
                    .font(Theme.Font.row)
                    .foregroundStyle(.secondary)
                    .frame(width: OnboardingUI.columnWidth)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(minHeight: 38, alignment: .top)
                    .padding(.top, 12)

                Actions(
                    primary: "Continue",
                    primaryAction: {
                        OnboardingUI.advance(model: model, coordinator: coordinator, clock: clock)
                    },
                    secondary: "Back",
                    secondaryAction: { OnboardingUI.back(model: model) }
                )
            }
            .task(id: BeatsKey(scene: activeScene, reduceMotion: reduceMotion)) {
                await playSceneBeats()
            }
            .task(id: PlaybackAdvanceKey(scene: activeScene, isPlaying: isPlaying, reduceMotion: reduceMotion)) {
                await autoAdvanceIfNeeded()
            }
        }

        private var controlsRow: some View {
            HStack(spacing: 6) {
                ForEach(OnboardingTourScene.allCases) { scene in
                    ScenePillButton(
                        title: scene.pillTitle,
                        isSelected: scene == activeScene
                    ) {
                        withAnimation(reduceMotion ? nil : Theme.Motion.settle) {
                            activeScene = scene
                        }
                    }
                }

                Spacer(minLength: 0)

                if !reduceMotion {
                    Button {
                        isPlaying.toggle()
                    } label: {
                        Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .frame(width: 26, height: 24)
                            .settingsSurface(in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(Text(isPlaying ? "Pause tour preview" : "Play tour preview"))
                }
            }
        }

        private func playSceneBeats() async {
            if reduceMotion {
                phase = 2
                return
            }
            phase = 0
            try? await Task.sleep(for: .milliseconds(320))
            guard !Task.isCancelled else { return }
            withAnimation(.spring(duration: 0.72, bounce: 0.14)) {
                phase = 1
            }
            try? await Task.sleep(for: .milliseconds(1650))
            guard !Task.isCancelled else { return }
            withAnimation(.spring(duration: 0.72, bounce: 0.12)) {
                phase = 2
            }
        }

        private func autoAdvanceIfNeeded() async {
            guard isPlaying, !reduceMotion else { return }
            try? await Task.sleep(for: .milliseconds(4600))
            guard !Task.isCancelled else { return }
            withAnimation(Theme.Motion.drift) {
                activeScene = activeScene.next
            }
        }
    }
}

private struct ScenePillButton: View {
    let title: LocalizedStringResource
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(Theme.Font.caption)
                .fontWeight(isSelected ? .semibold : .medium)
                .foregroundStyle(isSelected ? .primary : .secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background {
                    Capsule()
                        .fill(isSelected ? Theme.accent.opacity(0.16) : Theme.Wash.faint)
                }
                .overlay {
                    Capsule()
                        .strokeBorder(
                            isSelected ? Theme.accent.opacity(0.45) : Theme.Wash.hairline,
                            lineWidth: 1
                        )
                }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }
}

private struct TourStage: View {
    let scene: OnboardingTourScene
    let phase: Int

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                .fill(Theme.controlSurface.opacity(0.68))

            sceneView
                .id(scene)
                .transition(.opacity)
        }
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                .strokeBorder(Theme.Wash.hairline, lineWidth: 1)
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private var sceneView: some View {
        switch scene {
        case .tabs:
            TourTabsScene(phase: phase)
        case .sleeping:
            TourSleepingScene(phase: phase)
        case .shared:
            TourSharedScene(phase: phase)
        case .vault:
            TourVaultScene(phase: phase)
        case .mcp:
            TourMCPScene(phase: phase)
        }
    }
}

private struct TourTabsScene: View {
    let phase: Int

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    TourPinnedTile(symbol: "book.closed.fill", label: "Docs", highlighted: phase == 1)
                    TourPinnedTile(symbol: "envelope.fill", label: "Mail", highlighted: false)
                    TourPinnedTile(symbol: "square.grid.2x2.fill", label: "Board", highlighted: false)
                }

                Rectangle()
                    .fill(Theme.Wash.hairline)
                    .frame(height: 1)

                VStack(spacing: 5) {
                    TourTabRow(symbol: "globe", title: "fieldguide.example", active: phase == 0)
                    TourTabRow(symbol: "doc.text", title: "notes.example", active: false)
                    if phase >= 2 {
                        TourTabRow(symbol: "sparkles", title: "meadow.example", active: true)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }

                Spacer(minLength: 0)

                HStack(spacing: 6) {
                    Circle().fill(Theme.accent).frame(width: 6, height: 6)
                    Circle().fill(Theme.Wash.selection).frame(width: 6, height: 6)
                    Circle().fill(Theme.Wash.selection).frame(width: 6, height: 6)
                    Spacer(minLength: 0)
                    Text("Spaces")
                        .font(Theme.Font.micro)
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(12)
            .frame(width: 176)
            .background(Theme.sidebarTint)

            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                        .fill(Theme.Wash.faint)
                        .frame(width: 180, height: 22)
                        .overlay(alignment: .leading) {
                            Text(verbatim: phase >= 2 ? "meadow.example" : phase == 1 ? "docs.example" : "fieldguide.example")
                                .font(Theme.Font.caption)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 8)
                        }
                    Spacer()
                }

                RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                    .fill(Theme.Wash.faint)
                    .overlay(alignment: .topLeading) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(phase == 1 ? "Pinned tab stays ready" : "Organized by Space")
                                .font(Theme.Font.rowTitle)
                            RoundedRectangle(cornerRadius: Theme.Radius.tight, style: .continuous)
                                .fill(Theme.Wash.selection)
                                .frame(width: 210, height: 10)
                            RoundedRectangle(cornerRadius: Theme.Radius.tight, style: .continuous)
                                .fill(Theme.Wash.hover)
                                .frame(width: 160, height: 10)
                        }
                        .padding(14)
                    }
            }
            .padding(14)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct TourPinnedTile: View {
    let symbol: String
    let label: LocalizedStringResource
    let highlighted: Bool

    var body: some View {
        VStack(spacing: 4) {
            Image(systemName: symbol)
                .font(.system(size: 11))
                .foregroundStyle(highlighted ? Theme.accentText : .secondary)
            Text(label)
                .font(Theme.Font.micro)
                .foregroundStyle(highlighted ? .primary : .secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 7)
        .background {
            RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                .fill(highlighted ? Theme.accent.opacity(0.16) : Theme.Wash.faint)
        }
        .overlay {
            RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                .strokeBorder(highlighted ? Theme.accent.opacity(0.45) : Theme.Wash.hairline, lineWidth: 1)
        }
    }
}

private struct TourTabRow: View {
    let symbol: String
    let title: String
    let active: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 10))
                .foregroundStyle(active ? .primary : .secondary)
            Text(verbatim: title)
                .font(Theme.Font.caption)
                .foregroundStyle(active ? .primary : .secondary)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background {
            RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                .fill(active ? Theme.Wash.selection : .clear)
        }
    }
}

private struct TourSleepingScene: View {
    let phase: Int

    var body: some View {
        VStack(spacing: 10) {
            TourSleepRow(
                host: "fieldguide.example",
                sleeping: false,
                focused: false
            )
            TourSleepRow(
                host: "meadow.example",
                sleeping: phase >= 1,
                focused: false
            )
            TourSleepRow(
                host: "notes.example",
                sleeping: phase < 2,
                focused: phase >= 2
            )
        }
        .padding(.horizontal, 36)
        .padding(.vertical, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct TourSleepRow: View {
    let host: String
    let sleeping: Bool
    let focused: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: sleeping ? "moon.zzz.fill" : "globe")
                .font(.system(size: 12))
                .foregroundStyle(focused ? Theme.accentText : .secondary)
                .frame(width: 18)

            Text(verbatim: host)
                .font(Theme.Font.row)
                .foregroundStyle(sleeping ? .secondary : .primary)

            Spacer(minLength: 0)

            HStack(spacing: 4) {
                if focused {
                    Image(systemName: "cursorarrow.click.2")
                        .font(.system(size: 10))
                }
                Text(sleeping ? "Sleeping" : "Awake")
                    .font(Theme.Font.caption)
            }
            .foregroundStyle(focused ? Theme.accentText : .secondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background {
                Capsule()
                    .fill(focused ? Theme.accent.opacity(0.16) : Theme.Wash.faint)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .opacity(sleeping ? 0.65 : 1)
        .background {
            RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                .fill(focused ? Theme.Wash.selection : Theme.Wash.faint)
        }
        .overlay {
            RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                .strokeBorder(focused ? Theme.accent.opacity(0.45) : Theme.Wash.hairline, lineWidth: 1)
        }
    }
}

private struct TourSharedScene: View {
    let phase: Int

    var body: some View {
        HStack(spacing: 12) {
            TourMacCard(
                macName: "MacBook",
                activeHost: "fieldguide.example",
                sharedHost: phase >= 1 ? "meadow.example" : nil
            )

            VStack(spacing: 6) {
                Image(systemName: "icloud.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(Theme.accentText)
                    .scaleEffect(phase == 1 ? 1.12 : 1)

                HStack(spacing: 4) {
                    Circle().fill(Theme.accent).frame(width: 4, height: 4)
                    Circle().fill(Theme.accent.opacity(phase >= 1 ? 1 : 0.35)).frame(width: 4, height: 4)
                    Circle().fill(Theme.accent.opacity(phase >= 2 ? 1 : 0.35)).frame(width: 4, height: 4)
                }

                Text("Shared Space")
                    .font(Theme.Font.micro)
                    .foregroundStyle(.secondary)
            }
            .frame(width: 78)

            TourMacCard(
                macName: "Studio",
                activeHost: "notes.example",
                sharedHost: phase >= 2 ? "meadow.example" : nil
            )
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct TourMacCard: View {
    let macName: String
    let activeHost: String
    let sharedHost: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "laptopcomputer")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Text(verbatim: macName)
                    .font(Theme.Font.control)
                Spacer(minLength: 0)
            }

            TourTabRow(symbol: "globe", title: activeHost, active: true)

            if let sharedHost {
                TourTabRow(symbol: "arrow.triangle.2.circlepath", title: sharedHost, active: false)
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
            } else {
                Spacer()
                    .frame(height: 28)
            }

            Spacer(minLength: 0)

            Text("Local cookies")
                .font(Theme.Font.micro)
                .foregroundStyle(.tertiary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                .fill(Theme.sidebarTint)
        }
        .overlay {
            RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                .strokeBorder(Theme.Wash.hairline, lineWidth: 1)
        }
    }
}

private struct TourVaultScene: View {
    let phase: Int

    private var usesChromium: Bool {
        phase >= 1
    }

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 8) {
                Text(verbatim: "fieldguide.example")
                    .font(Theme.Font.caption)
                    .foregroundStyle(.secondary)

                Spacer(minLength: 0)

                HStack(spacing: 4) {
                    TourEngineChip(code: "WK", selected: !usesChromium)
                    TourEngineChip(code: "CR", selected: usesChromium)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background {
                RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                    .fill(Theme.sidebarTint)
            }

            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: "alex@fieldguide.example")
                        .font(Theme.Font.body)
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background {
                            RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                                .fill(Theme.Wash.faint)
                        }

                    Text(verbatim: phase >= 2 ? "••••••••••••" : "••••••••")
                        .font(Theme.Font.mono)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background {
                            RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                                .fill(Theme.Wash.faint)
                        }
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Image(systemName: "lock.shield.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.accentText)
                        Text("Encrypted Vault")
                            .font(Theme.Font.control)
                    }

                    Text(phase >= 2 ? "Signed in on both engines" : "Touch ID unlocks autofill")
                        .font(Theme.Font.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 4) {
                        Image(systemName: phase >= 2 ? "checkmark.circle.fill" : "touchid")
                            .font(.system(size: 10))
                        Text(phase >= 2 ? "Filled" : "Touch ID")
                            .font(Theme.Font.micro)
                    }
                    .foregroundStyle(Theme.accentText)
                    .padding(.top, 2)
                }
                .padding(12)
                .frame(width: 196, alignment: .leading)
                .background {
                    RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                        .fill(Theme.accent.opacity(phase >= 2 ? 0.16 : 0.10))
                }
                .overlay {
                    RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                        .strokeBorder(Theme.accent.opacity(0.38), lineWidth: 1)
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct TourEngineChip: View {
    let code: String
    let selected: Bool

    var body: some View {
        Text(verbatim: code)
            .font(Theme.Font.badge)
            .foregroundStyle(selected ? Theme.accentText : .secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background {
                Capsule()
                    .fill(selected ? Theme.accent.opacity(0.18) : Theme.Wash.faint)
            }
    }
}

private struct TourMCPScene: View {
    let phase: Int

    var body: some View {
        HStack(spacing: 14) {
            agentCard
            connectionBridge
            tabsCard
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var agentCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "terminal")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(phase >= 1 ? Theme.assistantText : .secondary)
                Text(verbatim: "Claude Code")
                    .font(Theme.Font.control)
            }

            HStack(spacing: 5) {
                Circle()
                    .fill(phase >= 1 ? Theme.assistant : Theme.Wash.strong)
                    .frame(width: 6, height: 6)
                Text(phase >= 1 ? "Connected via MCP" : "Ready to pair")
                    .font(Theme.Font.caption)
                    .foregroundStyle(phase >= 1 ? Theme.assistantText : .secondary)
                    .lineLimit(2)
            }

            if phase >= 2 {
                HStack(spacing: 5) {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 9))
                    Text("Acting in shared tab")
                        .font(Theme.Font.micro)
                }
                .foregroundStyle(Theme.assistantText)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Theme.assistant.opacity(0.16), in: Capsule())
                .transition(.opacity)
            }
        }
        .padding(12)
        .frame(width: 170, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                .fill(phase >= 1 ? Theme.assistant.opacity(0.12) : Theme.Wash.faint)
        }
        .overlay {
            RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                .strokeBorder(phase >= 1 ? Theme.assistant.opacity(0.45) : Theme.Wash.hairline, lineWidth: 1)
        }
    }

    private var connectionBridge: some View {
        HStack(spacing: 3) {
            ForEach(0..<3, id: \.self) { index in
                Circle()
                    .fill(phase >= 1 ? Theme.assistant : Theme.Wash.strong)
                    .frame(width: 4, height: 4)
                    .opacity(phase >= 2 || (phase == 1 && index <= 1) ? 1 : 0.35)
            }
            Image(systemName: "cable.connector.horizontal")
                .font(.system(size: 12))
                .foregroundStyle(phase >= 1 ? Theme.assistantText : .secondary)
            ForEach(0..<3, id: \.self) { index in
                Circle()
                    .fill(phase >= 1 ? Theme.assistant : Theme.Wash.strong)
                    .frame(width: 4, height: 4)
                    .opacity(phase >= 2 || (phase == 1 && index >= 1) ? 1 : 0.35)
            }
        }
    }

    private var tabsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle()
                    .fill(phase >= 1 ? Theme.assistant : Theme.Wash.strong)
                    .frame(width: 7, height: 7)
                Text("Shared Tab")
                    .font(Theme.Font.row)
                Spacer(minLength: 0)
                Text(phase >= 2 ? "Shared" : "Approved")
                    .font(Theme.Font.micro)
                    .foregroundStyle(phase >= 1 ? Theme.assistantText : .secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        phase >= 1 ? Theme.assistant.opacity(0.16) : Theme.Wash.faint,
                        in: Capsule()
                    )
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background {
                RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                    .fill(phase >= 1 ? Theme.assistant.opacity(0.10) : Theme.Wash.faint)
            }
            .overlay {
                RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                    .strokeBorder(phase >= 1 ? Theme.assistant.opacity(0.35) : Theme.Wash.hairline, lineWidth: 1)
            }

            HStack(spacing: 6) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Text("Private & Vault")
                    .font(Theme.Font.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Text("Protected")
                    .font(Theme.Font.micro)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background {
                RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                    .fill(Theme.Wash.faint)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                .fill(Theme.controlSurface.opacity(0.65))
        }
        .overlay {
            RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                .strokeBorder(Theme.Wash.hairline, lineWidth: 1)
        }
    }
}
