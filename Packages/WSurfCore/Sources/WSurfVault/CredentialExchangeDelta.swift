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

/// Compares a stored `CredentialAccount` against its last observed exchange bases (`passwordBase`, `totpBase`,
/// `passkey.base`, `secureItemsBase`, `importTrace`) and WSurf export hand-off digests (`lastExportHandoffHash`)
/// so exports can tell newly created or locally modified credentials apart from items already in Apple Passwords.
public nonisolated struct CredentialExchangeDelta: Equatable, Sendable {
    public let login: CredentialExchangePartState?
    public let totp: CredentialExchangePartState?
    public let passkeys: [UUID: CredentialExchangePartState]
    public let notes: CredentialExchangePartState?
    public let secureItems: CredentialExchangePartState?

    public var hasNewOrUpdated: Bool {
        allPartStates.contains { $0 == .new || $0 == .updated }
    }

    public var hasObservedExchange: Bool {
        allPartStates.contains { $0 == .unchanged || $0 == .updated }
    }

    public var overallState: CredentialExchangeSummaryState {
        guard hasNewOrUpdated else {
            return .unchanged
        }
        if allPartStates.contains(where: { $0 == .updated || $0 == .unchanged }) {
            return .updated
        }
        return .new
    }

    private var allPartStates: [CredentialExchangePartState] {
        [login, totp, notes, secureItems].compactMap { $0 } + Array(passkeys.values)
    }

    public init(account: CredentialAccount, importMemoryKey: ImportMemoryKey? = nil) {
        login = Self.classifyLogin(account, importMemoryKey: importMemoryKey)
        totp = Self.classifyTOTP(account)
        passkeys = Self.classifyPasskeys(account.passkeys)
        notes = Self.classifyNotes(account, importMemoryKey: importMemoryKey)
        secureItems = Self.classifySecureItems(account)
    }

    private static func classifyLogin(
        _ account: CredentialAccount,
        importMemoryKey: ImportMemoryKey?
    ) -> CredentialExchangePartState? {
        guard account.password != nil || account.basicAuthenticationMetadata != nil || !account.username.isEmpty else {
            return nil
        }
        let hash = try? CredentialContent.hash(.password(account))
        let handoffHash = account.passwordEvents?.lastExportHandoffHash
        let metadataUnchanged: Bool
        if let metadataHandoffHash = account.metadataEvents?.lastExportHandoffHash {
            let metadataHash = try? CredentialContent.hash(.metadata(account))
            metadataUnchanged = metadataHash != nil && metadataHash == metadataHandoffHash
        } else {
            let handoffAt = account.passwordEvents?.lastExportHandoffAt
            metadataUnchanged = handoffAt == nil || account.modifiedAt == nil || handoffAt! >= account.modifiedAt!
        }
        let exportedUnchanged = hash != nil && handoffHash == hash && metadataUnchanged

        let baseHashes = [account.passwordBase?.contentHash].compactMap { $0 }
            + (account.mergedFrom ?? []).compactMap(\.passwordBase?.contentHash)
        let originsUnchanged: Bool
        if let importMemoryKey, let trace = account.importTrace {
            originsUnchanged = account.origins.allSatisfy {
                trace.logins.contains(importMemoryKey.login(origin: $0, username: account.username))
            }
        } else {
            originsUnchanged = true
        }
        let importedUnchanged = hash != nil && baseHashes.contains(hash!) && originsUnchanged

        if exportedUnchanged || importedUnchanged {
            return .unchanged
        }
        if !baseHashes.isEmpty || handoffHash != nil {
            return .updated
        }
        return .new
    }

    private static func classifyTOTP(_ account: CredentialAccount) -> CredentialExchangePartState? {
        guard account.totp != nil else {
            return nil
        }
        let hash = try? CredentialContent.hash(.totp(account))
        let baseHashes = [account.totpBase?.contentHash].compactMap { $0 }
            + (account.mergedFrom ?? []).compactMap(\.totpBase?.contentHash)
        let handoffHash = account.totpEvents?.lastExportHandoffHash
        if let hash, handoffHash == hash || baseHashes.contains(hash) {
            return .unchanged
        }
        if !baseHashes.isEmpty || handoffHash != nil {
            return .updated
        }
        return .new
    }

    private static func classifyPasskeys(_ passkeys: [WebsitePasskey]) -> [UUID: CredentialExchangePartState] {
        var states: [UUID: CredentialExchangePartState] = [:]
        for passkey in passkeys {
            let hash = try? CredentialContent.hash(.passkey(passkey))
            let handoffHash = passkey.events?.lastExportHandoffHash
            if let hash, handoffHash == hash || passkey.base?.contentHash == hash {
                states[passkey.id] = .unchanged
            } else if passkey.base != nil || handoffHash != nil {
                states[passkey.id] = .updated
            } else {
                states[passkey.id] = .new
            }
        }
        return states
    }

    private static func classifyNotes(
        _ account: CredentialAccount,
        importMemoryKey: ImportMemoryKey?
    ) -> CredentialExchangePartState? {
        guard let notes = account.notes, !notes.isEmpty else {
            return nil
        }
        let hash = try? CredentialContent.hash(.note(account))
        let handoffHash = account.notesEvents?.lastExportHandoffHash
        if let hash, handoffHash == hash {
            return .unchanged
        }
        if notes.count == 1, let traceNote = account.importTrace?.note, let importMemoryKey {
            return importMemoryKey.note(notes[0].text) == traceNote ? .unchanged : .updated
        }
        if account.importTrace?.note != nil || handoffHash != nil {
            return .updated
        }
        return .new
    }

    private static func classifySecureItems(_ account: CredentialAccount) -> CredentialExchangePartState? {
        guard let items = account.secureItems, !items.isEmpty else {
            return nil
        }
        let hash = try? CredentialContent.hash(.secureItems(account))
        let handoffHash = account.secureItemsEvents?.lastExportHandoffHash
        if let hash, handoffHash == hash || account.secureItemsBase?.contentHash == hash {
            return .unchanged
        }
        if account.secureItemsBase != nil || handoffHash != nil {
            return .updated
        }
        return .new
    }
}
