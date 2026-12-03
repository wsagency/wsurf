// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import SwiftUI

/// One credential in the popover, with direct actions for its username, password, website and vault row.
struct PasswordsMenuRow: View {
    let summary: CredentialSummary
    let isSelected: Bool
    let perform: (PasswordsMenuAction) -> Void

    private var offered: [PasswordsMenuAction] {
        PasswordsMenuAction.offered(for: summary)
    }

    var body: some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                Button { performPrimary() } label: {
                    Text(verbatim: summary.menuTitle).lineLimit(1)
                }
                .buttonStyle(.plain)
                HStack(spacing: 4) {
                    if let username = summary.menuUsername {
                        Button { perform(.copyUsername) } label: {
                            Text(verbatim: username).lineLimit(1).truncationMode(.middle)
                        }
                        .buttonStyle(.plain)
                        .help(Text(PasswordsMenuAction.copyUsername.title))
                    }
                    if let host = summary.menuHost {
                        Text(verbatim: host).lineLimit(1).truncationMode(.middle)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if offered.contains(.copyPassword) {
                icon(.copyPassword, symbol: "key")
            }
            if offered.contains(.openWebsite) {
                icon(.openWebsite, symbol: "arrow.up.forward.square")
            }
            icon(.openInPasswords, symbol: "macwindow")
            Menu {
                ForEach(offered, id: \.self) { action in
                    Button(action.title) { perform(action) }
                }
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel(Text("More Actions"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(isSelected ? Color.accentColor.opacity(0.18) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
        // A row is one element for VoiceOver, with the same actions the menu has.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: summary.menuLabel))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { performPrimary() }
        .accessibilityActions {
            ForEach(offered, id: \.self) { action in
                Button(action.title) { perform(action) }
            }
        }
    }

    private func performPrimary() {
        if let primary = PasswordsMenuAction.primary(for: summary) {
            perform(primary)
        }
    }

    private func icon(_ action: PasswordsMenuAction, symbol: String) -> some View {
        Button { perform(action) } label: {
            Image(systemName: symbol)
                .font(.system(size: 12))
                .frame(width: 22, height: 24)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(Text(action.title))
        .accessibilityLabel(Text(action.title))
    }
}

/// What a row draws of a credential. The title and the username are text a website supplied (a prefilled username that was saved), and
/// this popover sits over other apps: bidi, control and line-break characters are removed here (`displaySafe`), as the passkey prompts do.
/// Display only; the stored value, what is copied and what is searched never go through it.
nonisolated extension CredentialSummary {
    var menuTitle: String {
        title.displaySafe
    }

    var menuUsername: String? {
        if usernameIsConcealed { return String(localized: "Username hidden") }
        guard let cleaned = username?.displaySafe, !cleaned.isEmpty else { return nil }
        return cleaned
    }

    var menuHost: String? {
        guard let cleaned = website?.host()?.displaySafe, !cleaned.isEmpty else { return nil }
        return cleaned
    }

    /// The username and the website's host, each cleaned, empty ones left out.
    var menuDetail: String {
        [menuUsername, menuHost].compactMap { $0 }.joined(separator: " · ")
    }

    var menuLabel: String {
        [menuTitle, menuDetail].filter { !$0.isEmpty }.joined(separator: ", ")
    }
}
