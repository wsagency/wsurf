// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import Foundation

public nonisolated enum CredentialExchangePartState: Equatable, Sendable {
    case new
    case updated
    case unchanged
}

public nonisolated enum CredentialExchangeSummaryState: Equatable, Sendable {
    case new
    case updated
    case unchanged
}

public nonisolated struct CredentialExchangeReport: Equatable, Sendable {
    public let vaultID: UUID
    public let revision: UInt64
    public let deltas: [UUID: CredentialExchangeDelta]

    public init(vaultID: UUID, revision: UInt64, deltas: [UUID: CredentialExchangeDelta]) {
        self.vaultID = vaultID
        self.revision = revision
        self.deltas = deltas
    }
}

/// Compares a stored `CredentialAccount` against its last observed exchange bases (`passwordBase`, `totpBase`,
/// `passkey.base`, `secureItemsBase`, `importTrace`), revision history, and WSurf export hand-off digests
/// (`lastExportHandoffHash`) so exports can tell newly created or locally modified parts apart from items
/// already held by Apple Passwords.
public nonisolated struct CredentialExchangeDelta: Equatable, Sendable {
    public let login: CredentialExchangePartState?
    public let totp: CredentialExchangePartState?
    public let passkeys: [UUID: CredentialExchangePartState]
    public let notes: CredentialExchangePartState?
    public let secureItems: CredentialExchangePartState?
    public let metadataUpdated: Bool

    public static let empty = CredentialExchangeDelta()

    public init() {
        login = nil
        totp = nil
        passkeys = [:]
        notes = nil
        secureItems = nil
        metadataUpdated = false
    }

    public var hasNewOrUpdated: Bool {
        metadataUpdated || allPartStates.contains { $0 == .new || $0 == .updated }
    }

    public var hasObservedExchange: Bool {
        metadataUpdated || allPartStates.contains { $0 == .unchanged || $0 == .updated }
    }

    public var overallState: CredentialExchangeSummaryState {
        guard hasNewOrUpdated else {
            return .unchanged
        }
        if metadataUpdated || allPartStates.contains(where: { $0 == .updated || $0 == .unchanged }) {
            return .updated
        }
        return .new
    }

    private var allPartStates: [CredentialExchangePartState] {
        [login, totp, notes, secureItems].compactMap { $0 } + Array(passkeys.values)
    }

    public init(
        account: CredentialAccount,
        importMemoryKey: ImportMemoryKey? = nil,
        revisions: [RevisionItem] = []
    ) {
        let traces = Self.allTraces(for: account)
        let hasOrigin = Self.hasExchangeOrigin(account, traces: traces)
        let metadataChangedLocally = Self.isMetadataLocallyUpdated(account, hasExchangeOrigin: hasOrigin, revisions: revisions)

        let loginState = Self.classifyLogin(
            account,
            traces: traces,
            metadataUpdated: metadataChangedLocally,
            importMemoryKey: importMemoryKey,
            revisions: revisions
        )
        let totpState = Self.classifyTOTP(account, revisions: revisions)
        let passkeyStates = Self.classifyPasskeys(account.passkeys, revisions: revisions)
        let notesState = Self.classifyNotes(
            account,
            traces: traces,
            importMemoryKey: importMemoryKey,
            revisions: revisions
        )
        let itemsState = Self.classifySecureItems(account, revisions: revisions)

        login = loginState
        totp = totpState
        passkeys = passkeyStates
        notes = notesState
        secureItems = itemsState
        let hasExportablePart = loginState != nil || totpState != nil || !passkeyStates.isEmpty || notesState != nil || itemsState != nil
        metadataUpdated = loginState == nil && metadataChangedLocally && hasExportablePart
    }

    private static func allTraces(for account: CredentialAccount) -> [ImportTrace] {
        [account.importTrace].compactMap { $0 } + (account.mergedFrom ?? []).compactMap(\.trace)
    }

    private static func hasCXFOrigin(_ account: CredentialAccount) -> Bool {
        account.exchangeItemID != nil
            || account.passwordBase != nil
            || account.totpBase != nil
            || account.secureItemsBase != nil
            || account.passkeys.contains(where: { $0.base != nil })
            || account.mergedFrom?.isEmpty == false
    }

    private static func hasExchangeOrigin(_ account: CredentialAccount, traces: [ImportTrace]) -> Bool {
        hasCXFOrigin(account) || !traces.isEmpty
    }

    private static func latestRevisionDate(
        in revisions: [RevisionItem],
        subject: RecordSubject,
        isImport: Bool
    ) -> Date? {
        revisions
            .filter {
                $0.subject == subject
                    && (isImport ? $0.cause == CredentialChangeCause.import : $0.cause != CredentialChangeCause.import)
            }
            .map(\.recordedAt)
            .max()
    }

    private static func handoffSupersedesImport(
        events: CredentialEvents?,
        subject: RecordSubject,
        revisions: [RevisionItem]
    ) -> Bool {
        guard let events, events.lastExportHandoffHash != nil else {
            return false
        }
        guard let handoffAt = events.lastExportHandoffAt,
              let importedAt = latestRevisionDate(in: revisions, subject: subject, isImport: true) else {
            return true
        }
        return handoffAt >= importedAt
    }

    private static func isMetadataLocallyUpdated(
        _ account: CredentialAccount,
        hasExchangeOrigin: Bool,
        revisions: [RevisionItem]
    ) -> Bool {
        if handoffSupersedesImport(events: account.metadataEvents, subject: .metadata, revisions: revisions),
           let metadataHandoffHash = account.metadataEvents?.lastExportHandoffHash {
            let metadataHash = try? CredentialContent.hash(.metadata(account))
            return metadataHash == nil || metadataHash != metadataHandoffHash
        }
        if account.metadataEvents?.lastExportHandoffHash == nil,
           let handoffAt = account.passwordEvents?.lastExportHandoffAt,
           handoffSupersedesImport(events: account.passwordEvents, subject: .password, revisions: revisions) {
            return isPreMetadataHandoffLocallyUpdated(account, handoffAt: handoffAt, revisions: revisions)
        }
        guard hasExchangeOrigin,
              let localMetaAt = latestRevisionDate(in: revisions, subject: .metadata, isImport: false) else {
            return false
        }
        if let importedMetaAt = latestRevisionDate(in: revisions, subject: .metadata, isImport: true) {
            return localMetaAt > importedMetaAt
        }
        return true
    }

    private static func isPreMetadataHandoffLocallyUpdated(
        _ account: CredentialAccount,
        handoffAt: Date,
        revisions: [RevisionItem]
    ) -> Bool {
        if let localMetaAt = latestRevisionDate(in: revisions, subject: .metadata, isImport: false) {
            return localMetaAt > handoffAt
        }
        guard let modifiedAt = account.modifiedAt, modifiedAt > handoffAt else {
            return false
        }
        let latestOtherNonMeta = revisions
            .filter { $0.subject != .metadata && $0.cause != CredentialChangeCause.import }
            .map(\.recordedAt)
            .max()
        if let latestOtherNonMeta, latestOtherNonMeta >= modifiedAt {
            return false
        }
        return true
    }

    private static func classifyLogin(
        _ account: CredentialAccount,
        traces: [ImportTrace],
        metadataUpdated: Bool,
        importMemoryKey: ImportMemoryKey?,
        revisions: [RevisionItem]
    ) -> CredentialExchangePartState? {
        guard account.password != nil || account.basicAuthenticationMetadata != nil || !account.username.isEmpty else {
            return nil
        }
        if handoffSupersedesImport(events: account.passwordEvents, subject: .password, revisions: revisions),
           let handoffHash = account.passwordEvents?.lastExportHandoffHash {
            let hash = try? CredentialContent.hash(.password(account))
            return (hash != nil && hash == handoffHash && !metadataUpdated) ? .unchanged : .updated
        }
        let baseHashes = [account.passwordBase?.contentHash].compactMap { $0 }
            + (account.mergedFrom ?? []).compactMap(\.passwordBase?.contentHash)
        if !baseHashes.isEmpty {
            let hash = try? CredentialContent.hash(.password(account))
            return (hash != nil && baseHashes.contains(hash!) && !metadataUpdated) ? .unchanged : .updated
        }
        if !traces.isEmpty {
            return classifyCSVLogin(
                account,
                traces: traces,
                metadataUpdated: metadataUpdated,
                importMemoryKey: importMemoryKey
            )
        }
        return .new
    }

    private static func classifyCSVLogin(
        _ account: CredentialAccount,
        traces: [ImportTrace],
        metadataUpdated: Bool,
        importMemoryKey: ImportMemoryKey?
    ) -> CredentialExchangePartState {
        guard let importMemoryKey else {
            return (account.modifiedAt == nil && !metadataUpdated) ? .unchanged : .updated
        }
        let rememberedLogins = Set(traces.flatMap(\.logins))
        let currentLogins = Set(account.origins.map { importMemoryKey.login(origin: $0, username: account.username) })
        let loginsMatch = !currentLogins.isEmpty && currentLogins == rememberedLogins
        let passwordMatches: Bool
        if let password = account.password {
            let digest = importMemoryKey.password(password)
            passwordMatches = traces.compactMap(\.password).contains(digest)
        } else {
            passwordMatches = traces.contains { $0.password == nil }
        }
        return (loginsMatch && passwordMatches && !metadataUpdated) ? .unchanged : .updated
    }

    private static func classifyTOTP(
        _ account: CredentialAccount,
        revisions: [RevisionItem]
    ) -> CredentialExchangePartState? {
        guard account.totp != nil else {
            return nil
        }
        if handoffSupersedesImport(events: account.totpEvents, subject: .totp, revisions: revisions),
           let handoffHash = account.totpEvents?.lastExportHandoffHash {
            let hash = try? CredentialContent.hash(.totp(account))
            return hash == handoffHash ? .unchanged : .updated
        }
        let baseHashes = [account.totpBase?.contentHash].compactMap { $0 }
            + (account.mergedFrom ?? []).compactMap(\.totpBase?.contentHash)
        if !baseHashes.isEmpty {
            let hash = try? CredentialContent.hash(.totp(account))
            return (hash != nil && baseHashes.contains(hash!)) ? .unchanged : .updated
        }
        return .new
    }

    private static func classifyPasskeys(
        _ passkeys: [WebsitePasskey],
        revisions: [RevisionItem]
    ) -> [UUID: CredentialExchangePartState] {
        var states: [UUID: CredentialExchangePartState] = [:]
        for passkey in passkeys {
            if passkey.base == nil, passkey.events?.lastExportHandoffHash == nil {
                states[passkey.id] = .new
                continue
            }
            let hash = try? CredentialContent.hash(.passkey(passkey))
            if handoffSupersedesImport(events: passkey.events, subject: .passkey, revisions: revisions),
               let handoffHash = passkey.events?.lastExportHandoffHash {
                states[passkey.id] = hash == handoffHash ? .unchanged : .updated
            } else if let baseHash = passkey.base?.contentHash {
                states[passkey.id] = hash == baseHash ? .unchanged : .updated
            } else {
                states[passkey.id] = .new
            }
        }
        return states
    }

    private static func classifyNotes(
        _ account: CredentialAccount,
        traces: [ImportTrace],
        importMemoryKey: ImportMemoryKey?,
        revisions: [RevisionItem]
    ) -> CredentialExchangePartState? {
        guard let notes = account.notes, !notes.isEmpty else {
            return nil
        }
        if handoffSupersedesImport(events: account.notesEvents, subject: .note, revisions: revisions),
           let handoffHash = account.notesEvents?.lastExportHandoffHash {
            let hash = try? CredentialContent.hash(.note(account))
            return hash == handoffHash ? .unchanged : .updated
        }
        if !traces.isEmpty {
            let rememberedNotes = Set(traces.compactMap(\.note))
            if !rememberedNotes.isEmpty {
                if notes.count == 1, let importMemoryKey {
                    return rememberedNotes.contains(importMemoryKey.note(notes[0].text)) ? .unchanged : .updated
                }
                return .updated
            }
            return .new
        }
        if hasCXFOrigin(account) {
            let localNoteAt = latestRevisionDate(in: revisions, subject: .note, isImport: false)
            let importedNoteAt = latestRevisionDate(in: revisions, subject: .note, isImport: true)
            if let localNoteAt, importedNoteAt == nil || localNoteAt > importedNoteAt! {
                return .updated
            }
            guard let modifiedAt = account.modifiedAt else {
                return .unchanged
            }
            let otherRevisions = revisions
                .filter { $0.subject != .note && $0.cause != CredentialChangeCause.import }
                .map(\.recordedAt)
            let localPasskeys = account.passkeys
                .filter { $0.base == nil }
                .compactMap(\.createdAt)
            if let latestOtherLocal = (otherRevisions + localPasskeys).max(), latestOtherLocal >= modifiedAt {
                return .unchanged
            }
            return .new
        }
        return .new
    }

    private static func classifySecureItems(
        _ account: CredentialAccount,
        revisions: [RevisionItem]
    ) -> CredentialExchangePartState? {
        guard let items = account.secureItems, !items.isEmpty else {
            return nil
        }
        if handoffSupersedesImport(events: account.secureItemsEvents, subject: .secureItem, revisions: revisions),
           let handoffHash = account.secureItemsEvents?.lastExportHandoffHash {
            let hash = try? CredentialContent.hash(.secureItems(account))
            return hash == handoffHash ? .unchanged : .updated
        }
        if let baseHash = account.secureItemsBase?.contentHash {
            let hash = try? CredentialContent.hash(.secureItems(account))
            return hash == baseHash ? .unchanged : .updated
        }
        return .new
    }
}
