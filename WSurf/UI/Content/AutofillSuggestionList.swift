// SPDX-FileCopyrightText: 2026 Kavoye
// SPDX-License-Identifier: Apache-2.0 AND BUSL-1.1
// Modified for WSurf by wsagency in 2026; based on Linen by Kavoye.
// Linen portions: Apache-2.0; WSurf modifications: BUSL-1.1. See NOTICE.

import SwiftUI

enum AutofillSuggestionLayout {
    static let footerHeight: CGFloat = 34
    static let searchRowHeight: CGFloat = 34
    static let rowHeight: CGFloat = 46
    static let rowSpacing: CGFloat = 2
    static let listPadding: CGFloat = 5
    static let chromeHeight = footerHeight + 1
    static let minimumHeight = chromeHeight + rowHeight + listPadding * 2
    static let visibleRowLimit = 5

    /// The panel's height for `count` rows. It never changes while the list is filtered.
    static func height(for count: Int, searchable: Bool = false) -> CGFloat {
        let rows = CGFloat(max(1, min(count, visibleRowLimit)))
        let search = searchable ? searchRowHeight + 1 : 0
        return chromeHeight + search + listPadding * 2 + rows * rowHeight + (rows - 1) * rowSpacing
    }
}

@Observable
final class AutofillSuggestionSelection {
    var state = AutofillSuggestionSearch.State(rowCount: 0)
}

struct AutofillSuggestionList: View {
    let kind: AutofillSaveKind
    let origin: String
    let suggestions: [AutofillSuggestion]
    /// Whether the list has a search row (see `AutofillSuggestionSearch.Index`).
    let searchable: Bool
    let selection: AutofillSuggestionSelection
    let choose: (UUID) -> Void
    let beginSearch: () -> Void
    let manage: () -> Void
    var searchAll: (() -> Void)?
    var initialCount: Int?
    var generate: (() -> Void)?

    private var suggestedCount: Int {
        initialCount ?? suggestions.count
    }

    private var symbol: String {
        switch kind {
        case .password:
            "key"
        case .card:
            "creditcard"
        case .contact:
            "person.crop.rectangle"
        }
    }

    var body: some View {
        let state = selection.state
        VStack(alignment: .leading, spacing: 0) {
            if searchable, searchAll == nil {
                AutofillSuggestionSearchRow(
                    query: state.query, isSearching: state.isSearching, isExplicitSearch: state.isExplicitSearch,
                    count: suggestions.count, begin: beginSearch
                )
                Divider()
            }
            if state.matches.isEmpty, !state.query.isEmpty {
                Text("No matches")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !state.matches.isEmpty || searchAll != nil {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: AutofillSuggestionLayout.rowSpacing) {
                            ForEach(state.matches, id: \.self) { position in
                                AutofillSuggestionRow(
                                    suggestion: suggestions[position], symbol: symbol,
                                    selected: state.keyboard == position,
                                    choose: { choose(suggestions[position].id) }
                                )
                            }
                        }
                        .padding(AutofillSuggestionLayout.listPadding)
                    }
                    .onChange(of: state.keyboard) { _, position in
                        if let position {
                            proxy.scrollTo(position)
                        }
                    }
                }
            }
            if let searchAll {
                Divider()
                AutofillSuggestionSearchRow(
                    query: state.query, isSearching: state.isSearching, isExplicitSearch: state.isExplicitSearch,
                    count: suggestedCount, searchesAll: state.searchesAllLogins || !state.isSearching, begin: searchAll
                )
            }
            Divider()
            HStack(spacing: 8) {
                Button("Autofill Settings…", action: manage).focusable(false)
                Spacer(minLength: 0)
                if let generate {
                    Button("Generate Password…", action: generate).focusable(false)
                }
            }
            .buttonStyle(.plain)
            .font(.system(size: 12))
            .padding(.horizontal, 12)
            .frame(height: AutofillSuggestionLayout.footerHeight)
        }
        .background(.regularMaterial, in: .rect(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.12)) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Autofill suggestions for \(origin)")
        .onChange(of: state.matches.count) { _, count in
            if state.isSearching {
                AccessibilityNotification.Announcement(AutofillSuggestionSearch.announcement(matching: count)).post()
            }
        }
    }
}

/// Clicking the row makes the search explicit, including after typing has started a search. The page's field keeps focus,
/// and WSurf intercepts keys for an explicit query without sending them to the page.
private struct AutofillSuggestionSearchRow: View {
    let query: String
    let isSearching: Bool
    let isExplicitSearch: Bool
    let count: Int
    var searchesAll = false
    let begin: () -> Void

    var body: some View {
        if isExplicitSearch {
            row
                .accessibilityElement(children: .ignore)
                .accessibilityAddTraits(.isSearchField)
                .accessibilityLabel(Text(verbatim: prompt))
                .accessibilityValue(query)
        } else {
            Button(action: begin) { row }
                .buttonStyle(.plain).focusable(false)
                .accessibilityLabel(Text(verbatim: prompt))
                .accessibilityValue(query)
                .accessibilityHint("Select, then type to filter the list. What you type is not sent to the page.")
        }
    }

    private var prompt: String {
        if searchesAll {
            String(localized: "Search all passwords…")
        } else {
            AutofillSuggestionSearch.prompt(count: count)
        }
    }

    private var row: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").frame(width: 20).foregroundStyle(.secondary).accessibilityHidden(true)
            if isSearching {
                if !query.isEmpty {
                    Text(verbatim: query).font(.system(size: 13)).lineLimit(1).truncationMode(.head)
                }
                Rectangle().fill(Theme.systemAccent).frame(width: 1.5, height: 15).accessibilityHidden(true)
            }
            if !isSearching || query.isEmpty {
                Text(verbatim: prompt).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: AutofillSuggestionLayout.searchRowHeight)
        .contentShape(.rect)
    }
}

private struct AutofillSuggestionRow: View {
    let suggestion: AutofillSuggestion
    let symbol: String
    let selected: Bool
    let choose: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: choose) {
            HStack(spacing: 10) {
                Image(systemName: symbol).frame(width: 20).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: suggestion.title).font(.system(size: 13, weight: .medium)).lineLimit(1)
                    if !suggestion.detail.isEmpty {
                        Text(verbatim: suggestion.detail).font(.system(size: 11)).lineLimit(1)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 9)
            .frame(height: AutofillSuggestionLayout.rowHeight)
            .contentShape(.rect)
            .background(selected || hovered ? Theme.systemAccent.opacity(0.18) : .clear, in: .rect(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovered = $0 }
    }
}

/// Native confirmation for a login chosen from a different origin, with the receiving frame named separately.
struct CrossOriginFillConfirmation: View {
    let notice: AutofillSuggestions.CrossOriginNotice
    let receivingHost: String
    let lookalike: String?
    let finish: @MainActor (Bool?) -> Void

    static func present(
        notice: AutofillSuggestions.CrossOriginNotice, receivingHost: String, lookalike: String?, in window: NSWindow, page: BrowserPage,
        vaultIDs: Set<UUID>
    ) async -> Bool {
        await CredentialPickerSheet.show(
            size: NSSize(width: 460, height: 285), profileID: page.context.profile.id, page: page, in: window, confirmationVaultIDs: vaultIDs
        ) { finish in
            CrossOriginFillConfirmation(notice: notice, receivingHost: receivingHost, lookalike: lookalike, finish: finish)
        } ?? false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Fill a login from another website?").font(.headline)
                .accessibilityAddTraits(.isHeader)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    LabeledContent("Receiving website") {
                        Text(verbatim: receivingHost)
                            .monospaced()
                            .textSelection(.enabled)
                    }
                    LabeledContent("Saved account") {
                        VStack(alignment: .trailing) {
                            Text(verbatim: notice.account).lineLimit(2)
                            if !notice.detail.isEmpty {
                                Text(verbatim: notice.detail).lineLimit(2).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    LabeledContent("Saved websites") {
                        if notice.savedHosts.isEmpty {
                            Text("No website saved").foregroundStyle(.secondary)
                        } else {
                            Text(verbatim: notice.savedHosts.joined(separator: "\n"))
                                .monospaced()
                                .multilineTextAlignment(.trailing)
                                .textSelection(.enabled)
                        }
                    }
                    if let lookalike {
                        Text("This website looks similar to \(lookalike). Check the receiving address before filling.")
                            .foregroundStyle(.secondary)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { finish(nil) }
                    .keyboardShortcut(.cancelAction)
                Button("Fill Login") { finish(true) }
            }
        }
        .padding(16)
        .frame(width: 460, height: 285)
    }
}
