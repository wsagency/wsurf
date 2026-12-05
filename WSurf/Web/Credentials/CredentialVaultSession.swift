// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import Foundation
import WSurfVault

/// Everything the settings page holds about one unlocked vault, secrets included, tied to one manager authorization epoch.
/// The model keeps the only instance and drops it the moment that epoch ends.
struct CredentialVaultSession {
    let epoch: UInt64
    var revision: UInt64
    /// The accounts' stamps as of `stampsRevision`; an export binds its selection to them.
    var stamps: [UUID: AccountStamp]
    var stampsRevision: UInt64
    var summaries: [CredentialSummary]
    /// How many websites the user excluded from save suggestions ("Never for This Site"), as of `revision`. Only the count: the
    /// sites themselves are not shown.
    var blockedSiteCount: Int
    var revealedPassword: RevealedPassword?
    var revealedUsername: RevealedUsername?
    var shownTOTP: (accountID: UUID, generator: TOTPGenerator)?
    /// The items of one credential the user chose to show, hidden values included.
    var revealedItems: (accountID: UUID, items: [SecureItem])?
    var draft: CredentialDraft? {
        // History belongs to the draft it was read for: closing the editor, or opening another draft, drops it with its secrets.
        didSet {
            if history?.accountID != draft?.accountID || history?.revision != draft?.revision {
                history = nil
            }
            // Opening, closing or replacing the editor starts a new one, which the user has not authenticated for. An edit does not.
            if draft == nil || oldValue == nil || draft?.accountID != oldValue?.accountID || draft?.revision != oldValue?.revision {
                editor = UUID()
            }
        }
    }
    /// The open editor. A new one starts whenever the editor opens, closes, or moves to another credential or revision.
    private(set) var editor = UUID()
    /// The editor whose stored password and verification code the user authenticated for (Touch ID or the Mac password). It asks
    /// once per editor, and its History shares that answer. Set by `CredentialSettingsModel.markVerified`, and by `beginEditing` when
    /// the card prompt opened the editor.
    var verifiedEditor: UUID?
    /// The open credential's earlier values and versions (secrets included), masked until shown; see `HistoryState`.
    var history: HistoryState?
    var pendingUnlockRemoval: PendingUnlockRemoval?
    /// The last password health report (S4), kept so summaries read again at its revision keep their flags. Flags only.
    private(set) var health: PasswordHealthReport?
    /// The last exchange delta report (`ProfileVaultStore.exchangeDeltaReport`), matched by `revision`.
    private(set) var exchangeReport: CredentialExchangeReport?
    /// Verified counts of the vault and its Trash, as of the last Trash load.
    var counts: (live: HistoryCounts, trash: HistoryCounts)?
    var trash: [TrashItem] = []
    /// The cursor of the next Trash page; only meaningful inside this session.
    var trashNext: Int?
    var restoreBlocked: RestoreBlocked?
    var pendingPurge: PendingPurge?
    var pendingVaultDeletion: PendingVaultDeletion?
    /// Trash entries the user pressed X on: hidden, counted out, and deleted only when the Trash is left (one assertion for the batch).
    /// Session state, so a lock, a quit or a closed page deletes nothing.
    var markedForDeletion: [UUID] = []
    /// The page's last actions that Undo can take back, oldest first; secrets included, so they go with the session.
    var undoSteps: [CredentialUndoStep] = []
    /// The actions Undo took back, newest last, that Redo can repeat. A new action ends them.
    var redoSteps: [CredentialUndoStep] = []
    /// The most actions Undo keeps; the oldest is dropped for a sixth.
    static let undoDepth = 5

    init(epoch: UInt64, snapshot: StoreSnapshot) {
        self.epoch = epoch
        revision = snapshot.revision
        stamps = snapshot.stamps
        stampsRevision = snapshot.revision
        summaries = snapshot.accounts.map(CredentialSummary.init)
        blockedSiteCount = snapshot.blockedPasswordOrigins.count
    }

    /// Whether the open editor may show and copy its password and verification code. A new credential holds only what was typed
    /// in it, so it never asks; a stored one asks once per editor.
    var editorIsVerified: Bool {
        guard let draft else { return false }
        return draft.isNew || verifiedEditor == editor
    }

    /// Ends the marks on `ids` (all of them for `nil`) and the steps that held them.
    mutating func dropMarks(_ ids: Set<UUID>?) {
        guard let ids else {
            markedForDeletion = []
            undoSteps.removeAll { $0.kind == .markForDeletion }
            redoSteps.removeAll { $0.kind == .markForDeletion }
            return
        }
        markedForDeletion.removeAll { ids.contains($0) }
        undoSteps.removeAll { $0.kind == .markForDeletion && !ids.isDisjoint(with: $0.marked) }
        redoSteps.removeAll { $0.kind == .markForDeletion && !ids.isDisjoint(with: $0.marked) }
    }

    /// A new action of the page: it can be undone, and what was undone before it can no longer be redone.
    mutating func record(_ step: CredentialUndoStep) {
        redoSteps = []
        push(step, onto: .undo)
    }

    private mutating func push(_ step: CredentialUndoStep, onto direction: CredentialReplay) {
        switch direction {
        case .undo:
            undoSteps.append(step)
            if undoSteps.count > Self.undoDepth {
                undoSteps.removeFirst(undoSteps.count - Self.undoDepth)
            }
        case .redo:
            redoSteps.append(step)
        }
    }

    /// `step` has been replayed (it is found by its id: the page may have recorded another action meanwhile). Its inverse goes onto the
    /// other stack; `nil` when it cannot be made, and the action is then gone from both. With `rebinding`, the steps behind it in its
    /// stack follow the accounts it rewrote to their new stamps (`CredentialUndoStep.rebound`).
    mutating func completed(_ direction: CredentialReplay, step: CredentialUndoStep, inverse: CredentialUndoStep?, rebinding: Bool) {
        if discard(step, from: direction), let inverse {
            push(inverse, onto: direction == .undo ? .redo : .undo)
        }
        guard rebinding else { return }
        switch direction {
        case .undo:
            undoSteps = undoSteps.map { $0.rebound(behind: step, to: stamps) }
        case .redo:
            redoSteps = redoSteps.map { $0.rebound(behind: step, to: stamps) }
        }
    }

    /// Takes `step` off its stack because it was replayed or can no longer be. `false` when it is not there any more.
    @discardableResult
    mutating func discard(_ step: CredentialUndoStep, from direction: CredentialReplay) -> Bool {
        switch direction {
        case .undo:
            guard let index = undoSteps.lastIndex(where: { $0.id == step.id }) else { return false }
            undoSteps.remove(at: index)
        case .redo:
            guard let index = redoSteps.lastIndex(where: { $0.id == step.id }) else { return false }
            redoSteps.remove(at: index)
        }
        return true
    }

    /// Replays a mark for deletion: Undo shows its entries again, Redo hides them again. No vault write is involved. `false` when
    /// there was nothing to do: the step is gone, or none of its entries is listed any more.
    @discardableResult
    mutating func replayMark(_ step: CredentialUndoStep, _ direction: CredentialReplay) -> Bool {
        guard discard(step, from: direction) else { return false }
        switch direction {
        case .undo:
            markedForDeletion.removeAll { step.marked.contains($0) }
            redoSteps.append(step)
        case .redo:
            let listed = Set(trash.map(\.id)).subtracting(markedForDeletion)
            var again = step
            again.marked = step.marked.filter { listed.contains($0) }
            guard !again.marked.isEmpty else { return false }
            markedForDeletion += again.marked
            push(again, onto: .undo)
        }
        return true
    }

    /// The stamps only while they describe the revision shown; after this page's own write they are unknown, not stale.
    var knownStamps: [UUID: AccountStamp]? {
        stampsRevision == revision ? stamps : nil
    }

    mutating func hideSecrets() {
        revealedPassword = nil
        revealedUsername = nil
        shownTOTP = nil
        revealedItems = nil
        history?.revealsSecrets = false
    }

    mutating func refresh(_ snapshot: StoreSnapshot) {
        if snapshot.revision != revision {
            hideSecrets()
        }
        revision = snapshot.revision
        stamps = snapshot.stamps
        stampsRevision = snapshot.revision
        if exchangeReport?.revision != revision {
            exchangeReport = nil
        }
        summaries = snapshot.accounts.map(CredentialSummary.init)
        blockedSiteCount = snapshot.blockedPasswordOrigins.count
        markHealth()
        markExchangeDelta()
    }

    mutating func applyExchangeReport(_ report: CredentialExchangeReport) {
        guard report.revision == revision else { return }
        exchangeReport = report
        markExchangeDelta()
    }

    private mutating func markExchangeDelta() {
        guard let exchangeReport, exchangeReport.revision == revision else { return }
        summaries = summaries.map { summary in
            var marked = summary
            marked.exchangeDelta = exchangeReport.deltas[summary.id] ?? .empty
            return marked
        }
    }

    /// The revision whose password health the summaries show, `nil` while they show none.
    var healthRevision: UInt64? {
        health?.revision == revision ? revision : nil
    }

    /// Puts `report`'s flags on the summaries when it describes the revision shown; a report of another revision changes nothing.
    mutating func applyHealth(_ report: PasswordHealthReport) {
        guard report.revision == revision else { return }
        health = report
        markHealth()
    }

    /// Drops the report and its flags: the page shows no password health.
    mutating func dropHealth() {
        guard health != nil else { return }
        health = nil
        summaries = summaries.map { summary in
            var unmarked = summary
            unmarked.health = nil
            return unmarked
        }
    }

    private mutating func markHealth() {
        guard let health, health.revision == revision else { return }
        summaries = summaries.map { summary in
            var marked = summary
            marked.health = health.findings[summary.id]
            return marked
        }
    }

    /// After a write this page made: the accounts as written, and no secret still shown. The stamps stay as they were read.
    mutating func committed(_ accounts: [CredentialAccount], revision: UInt64) {
        self.revision = revision
        if exchangeReport?.revision != revision {
            exchangeReport = nil
        }
        summaries = accounts.map(CredentialSummary.init)
        hideSecrets()
    }
}
