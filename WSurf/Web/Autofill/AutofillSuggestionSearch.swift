// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import AppKit
import Darwin
import Foundation

/// Quick search over one fill dropdown's suggested rows and optional vault login index. It runs in WSurf: the
/// page never sees the query or the other rows, and nothing here reads a vault or touches the page. The dropdown's key monitor
/// turns each key into a `KeyInput`; `reduce` says what happens to it. Bounded: the rows are indexed once when the dropdown
/// opens, a keystroke is one pass over those keys, and the query is capped.
nonisolated enum AutofillSuggestionSearch {
    /// Further characters are consumed and ignored, so the query and the work per keystroke stay bounded.
    static let queryLimit = 100

    /// The folding that makes a match ignore case and accents. Locale-independent on purpose.
    static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    /// Pluralization follows the app's display language, which can differ from the system's formatting locale.
    private static let displayLocale = Locale(identifier: Bundle.main.preferredLocalizations.first ?? Locale.current.identifier)

    /// What a screen reader hears when the number of matching rows changes. It carries the count only, never the query.
    static func announcement(matching count: Int, bundle: Bundle = .main, locale: Locale = displayLocale) -> String {
        guard count > 0 else { return String(localized: "No matches", bundle: bundle, locale: locale) }
        return String(localized: "\(count) matching credentials", bundle: bundle, locale: locale)
    }

    static func prompt(count: Int, bundle: Bundle = .main, locale: Locale = displayLocale) -> String {
        String(localized: "Search \(count) credentials", bundle: bundle, locale: locale)
    }

    /// The folded text of every row, built once per dropdown. Positions are indexes into the dropdown's row list.
    struct Index: Sendable {
        private struct Key: Sendable {
            let text: String
            let utf8: [UInt8]
            let isPlainUTF8: Bool

            init(_ text: String) {
                self.text = text
                let plain = Index.isPlainUTF8(text)
                isPlainUTF8 = plain
                utf8 = plain ? Array(text.utf8) : []
            }
        }

        let ids: [UUID]
        /// The password dropdown offers search when the person has a choice.
        let isSearchable: Bool
        private let keys: [Key]
        private let suggestedCount: Int
        private let allLoginKeys: [Key]

        init(_ rows: [AutofillSuggestion], searchable: Bool, allLogins: [(row: AutofillSuggestion, key: String)] = []) {
            ids = rows.map(\.id) + allLogins.map { $0.row.id }
            suggestedCount = rows.count
            isSearchable = searchable && rows.count > 1
            keys = isSearchable ? rows.map { Key(AutofillSuggestionSearch.fold($0.title + "\n" + $0.detail)) } : []
            allLoginKeys = allLogins.map { Key($0.key) }
        }

        /// Scalars with no canonical decompositions and no multi-scalar grapheme clusters (CR is excluded so CRLF cannot form).
        private static func isPlainUTF8<S: StringProtocol>(_ text: S) -> Bool {
            text.unicodeScalars.allSatisfy {
                ($0.value >= 0x20 && $0.value <= 0x7E) || $0.value == 0x0A || $0.value == 0x09 || $0.value == 0xB7
            }
        }

        /// The positions whose search keys contain every word of `query`. A blank query shows the original suggestions.
        func matches(_ query: String, allLogins: Bool = false) -> [Int] {
            let words = AutofillSuggestionSearch.fold(query).split(whereSeparator: \.isWhitespace)
            guard !words.isEmpty else { return Array(0..<suggestedCount) }
            let searchKeys = allLogins ? allLoginKeys : keys
            let offset = allLogins ? suggestedCount : 0
            let utf8Words: [[UInt8]]? = words.allSatisfy { Self.isPlainUTF8($0) } ? words.map { Array($0.utf8) } : nil
            var result: [Int] = []
            for position in searchKeys.indices {
                let key = searchKeys[position]
                let matched: Bool
                if key.isPlainUTF8, let utf8Words {
                    matched = key.utf8.withUnsafeBytes { haystack in
                        guard let base = haystack.baseAddress, !haystack.isEmpty else { return false }
                        for needle in utf8Words {
                            let found = needle.withUnsafeBytes { nb in
                                guard let needleBase = nb.baseAddress, !nb.isEmpty else { return false }
                                return memmem(base, haystack.count, needleBase, nb.count) != nil
                            }
                            if !found {
                                return false
                            }
                        }
                        return true
                    }
                } else {
                    matched = words.allSatisfy { key.text.contains($0) }
                }
                if matched {
                    result.append(offset + position)
                }
            }
            return result
        }
    }

    /// What the dropdown shows and where the keyboard is. The view reads it; only `reduce` and the click on the search row change it.
    struct State: Equatable {
        fileprivate(set) var query = ""
        fileprivate(set) var isSearching = false
        private(set) var isExplicitSearch = false
        private(set) var searchesAllLogins = false
        /// The row the arrow keys reached. Always one of `matches`.
        fileprivate(set) var keyboard: Int?
        /// The positions of the rows to draw, in list order.
        fileprivate(set) var matches: [Int]

        init(rowCount: Int) {
            matches = Array(0..<rowCount)
        }

        /// The click on the search row: from now on typed characters are the query. A typed password never gets here by itself.
        mutating func beginSearching() {
            isExplicitSearch = true
            isSearching = true
        }

        mutating func beginSearchingAllLogins(in index: Index) {
            searchesAllLogins = true
            beginSearching()
            setQuery(query, in: index)
        }

        fileprivate mutating func setQuery(_ query: String, in index: Index) {
            self.query = query
            matches = index.matches(query, allLogins: searchesAllLogins)
            keyboard = query.isEmpty ? nil : matches.first
        }
    }

    enum KeyInput: Equatable {
        /// One printable character.
        case character(String)
        case backspace, escape, up, down, enter
        /// Any other key.
        case other
    }

    enum Effect: Equatable {
        /// The key was ours: it does not reach the page.
        case consume
        /// The key is not ours and the dropdown stays: the page gets it.
        case pass
        case dismissAndPass
        /// The typed query matched no row: the dropdown closes and the query goes into the field as text.
        case dismissAndInsert(String)
        case dismiss
        case choose(UUID)
    }

    /// The outcome of one key. Without a search row (five rows or fewer, or a card or contact list) this is exactly the arrows,
    /// Return and Escape of any dropdown, and every other key closes it and reaches the page.
    ///
    /// Typing starts a search by itself only when `typeToSearch` holds (the focused field is a username field). In any other field
    /// a search starts with the click on the search row, so characters typed for a password are never taken as a query. While
    /// searching, characters and Backspace edit the query and never reach the page; Escape clears the query, then closes; the
    /// arrows and Return use only the rows that match. Implicit username search can hand an unmatched query back to the field.
    /// A search started by clicking a search control never hands its query back.
    static func reduce(_ state: State, _ key: KeyInput, index: Index, typeToSearch: Bool) -> (State, Effect) {
        var state = state
        switch key {
        case .up, .down:
            guard !state.matches.isEmpty else { return (state, state.isSearching ? .consume : .pass) }
            let count = state.matches.count
            let current = state.keyboard.flatMap { state.matches.firstIndex(of: $0) }
            let next = current.map { ($0 + (key == .down ? 1 : -1) + count) % count } ?? (key == .down ? 0 : count - 1)
            state.keyboard = state.matches[next]
            return (state, .consume)
        case .enter:
            guard let position = state.keyboard else { return (state, state.isExplicitSearch ? .consume : .dismissAndPass) }
            return (state, .choose(index.ids[position]))
        case .escape:
            guard state.isSearching, !state.query.isEmpty else { return (state, .dismiss) }
            state.setQuery("", in: index)
            return (state, .consume)
        case .backspace:
            guard state.isSearching, !state.query.isEmpty else { return (state, state.isExplicitSearch ? .consume : .dismissAndPass) }
            state.setQuery(String(state.query.dropLast()), in: index)
            return (state, .consume)
        case .character(let text):
            guard state.searchesAllLogins || (index.isSearchable && (state.isSearching || typeToSearch)) else { return (state, .dismissAndPass) }
            state.isSearching = true
            if state.query.count < queryLimit {
                state.setQuery(String((state.query + text).prefix(queryLimit)), in: index)
            }
            // In a username field the typing was meant for the field once it names no saved account.
            if typeToSearch, !state.isExplicitSearch, state.matches.isEmpty {
                return (state, .dismissAndInsert(state.query))
            }
            return (state, .consume)
        case .other:
            return (state, state.isExplicitSearch ? .consume : .dismissAndPass)
        }
    }
}

nonisolated extension AutofillSuggestionSearch.KeyInput {
    /// A key-down as the dropdown sees it. Function keys report private-use characters and Tab reports a control character: neither is text.
    init(_ event: NSEvent, acceptsComposedText: Bool = false) {
        switch event.keyCode {
        case 125:
            self = .down
        case 126:
            self = .up
        case 36, 76:
            self = .enter
        case 53:
            self = .escape
        case 51:
            self = .backspace
        default:
            let isText = event.characters.map { text in
                (acceptsComposedText ? !text.isEmpty : text.count == 1) && text.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) && !(0xF700...0xF8FF).contains($0.value) }
            } ?? false
            self = isText ? .character(event.characters ?? "") : .other
        }
    }
}

/// Tracks a physical key from its consumed down through release, even if the dropdown closes in between.
nonisolated struct AutofillSearchKeyHolds {
    private var owners: [UInt16: UUID] = [:]
    var isEmpty: Bool {
        owners.isEmpty
    }

    mutating func hold(_ key: UInt16, presentation: UUID) {
        owners[key] = presentation
    }

    mutating func release(_ key: UInt16) -> Bool {
        owners.removeValue(forKey: key) != nil
    }

    mutating func consumeDown(_ key: UInt16, repeat isRepeat: Bool, presentation: UUID) -> Bool {
        guard isRepeat else {
            _ = release(key)
            return false
        }
        return owners[key].map { $0 != presentation } ?? false
    }

    mutating func reset() {
        owners.removeAll()
    }
}

final class AutofillSuggestionPanel: NSPanel {
    /// When the panel appeared (`passkeyRowIsArmed`).
    let shownAt = ContinuousClock.now

    override var canBecomeKey: Bool {
        false
    }
    override var canBecomeMain: Bool {
        false
    }
}
