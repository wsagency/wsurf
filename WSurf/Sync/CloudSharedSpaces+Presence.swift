// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import Foundation
import WSurfCore

/// One replaceable, encrypted snapshot per Mac. Kept out of the editable catalogs so waking a tab
/// cannot change another Mac's session, conflict with a rename, or break an older catalog reader.
final class SharedTabPresence: SyncZoneHandler {
    static let zone = "shared-tab-presence"
    static let lifetime: TimeInterval = 300

    struct Row: Hashable, Codable {
        let profile: UUID
        let id: UUID
        let pin: Bool
    }

    struct Snapshot: Codable, Equatable {
        var name: String?
        var loaded: Set<Row> = []
    }

    private weak var host: CloudSharedSpaces?
    private weak var engine: (any SyncEngine)?
    private let clock: any Clock<Duration>
    private let resolveID: () -> String?
    private let macName: () -> String?
    private var ownID: SyncRecordID?
    private var owner: String?
    private var fields: Data?
    private var sent = Snapshot()
    private var peers: [String: (snapshot: Snapshot, date: Date)] = [:]
    private var scheduled: Task<Void, Never>?
    private var heartbeat: Task<Void, Never>?
    private var expiry: Task<Void, Never>?
    private var terminating = false
    private var revision = 0
    var now: () -> Date = Date.init

    init(host: CloudSharedSpaces, name: (() -> String?)? = nil, clock: any Clock<Duration> = ContinuousClock(), installID: @escaping () -> String?) {
        self.clock = clock
        macName = name ?? host.computerName
        self.host = host
        resolveID = installID
    }

    func attach(_ engine: any SyncEngine) {
        self.engine = engine
    }

    func owns(zone: String) -> Bool {
        zone == Self.zone
    }

    func allowsZoneCreation(_ zone: String) -> Bool {
        owns(zone: zone) && owner != nil && owner == host?.presenceOwner && !terminating
    }

    func acceptsUploadAccount(_ user: String) -> Bool {
        if let owner, owner != user {
            reset()
        }
        // The catalog controls enrollment. A paused badge must never block other sync categories.
        return true
    }

    func reset(retry: Bool = false) {
        revision += 1
        owner = nil
        fields = nil
        sent = Snapshot()
        peers.removeAll()
        scheduled?.cancel()
        scheduled = nil
        heartbeat?.cancel()
        heartbeat = nil
        expiry?.cancel()
        expiry = nil
        host?.clearPresence()
        if retry, host?.presenceOwner != nil {
            scheduleHeartbeat()
        }
    }

    func noteChange() {
        guard !terminating, scheduled == nil, engine != nil, owner != nil || host?.needsEngine == true else { return }
        scheduled = Task { [weak self, clock] in
            do { try await clock.sleep(for: .seconds(1)) } catch { return }
            self?.scheduled = nil
            await self?.refresh()
        }
    }

    func setTerminating(_ value: Bool) {
        terminating = value
        if value {
            heartbeat?.cancel()
            heartbeat = nil
            scheduled?.cancel()
            scheduled = nil
            update()
        } else {
            noteChange()
        }
    }

    func refresh(force: Bool = false) async {
        guard let host, let user = host.presenceOwner, let engine, !terminating else {
            update()
            return
        }
        if ownID == nil, let id = resolveID(), UUID(uuidString: id) != nil {
            ownID = .init(zone: Self.zone, name: id)
        }
        guard ownID != nil else { return }
        let first = owner != user
        if first {
            reset()
            owner = user
        }
        if first || force || heartbeat == nil {
            // The engine may have advanced its cursor before the profile joined. Never read a zone in handle().
            let start = revision
            let read = try? await engine.fetchAll(zone: Self.zone)
            guard await verified(user), host.presenceOwner == user else {
                if owner == user {
                    reset(retry: true)
                }
                return
            }
            if let read, start == revision {
                peers.removeAll()
                read.records.forEach(receive)
            }
        }
        update(force: force)
    }

    private func verified(_ user: String) async -> Bool {
        guard let identity = engine as? any SyncAccountIdentity,
              let current = try? await identity.currentAccountUser() else { return false }
        return current == user && owner == user && host?.catalog.trustedUser == user
    }

    private func scheduleHeartbeat() {
        guard heartbeat == nil, !terminating else { return }
        heartbeat = Task { [weak self, clock] in
            do { try await clock.sleep(for: .seconds(120)) } catch { return }
            self?.heartbeat = nil
            await self?.refresh(force: true)
        }
    }

    private func current() -> Snapshot {
        guard !terminating, let host, let owner, host.presenceOwner == owner else { return Snapshot() }
        let time = now()
        peers = peers.filter { (-60..<Self.lifetime).contains(time.timeIntervalSince($0.value.date)) }
        expiry?.cancel()
        if let earliest = peers.values.map(\.date).min() {
            let remaining = Self.lifetime - time.timeIntervalSince(earliest)
            expiry = Task { [weak self, clock] in
                do { try await clock.sleep(for: .seconds(remaining)) } catch { return }
                self?.update()
            }
        }
        var remote: [Row: [String]] = [:]
        for id in peers.keys.sorted() {
            guard let snapshot = peers[id]?.snapshot, let name = snapshot.name else { continue }
            for row in snapshot.loaded {
                remote[row, default: []].append(name)
            }
        }
        let loaded = host.loadedSharedRows(showing: remote, presence: self)
        guard !loaded.isEmpty else { return Snapshot() }
        let name = ProfilePublicationSource(macName: macName()).macName ?? "Mac"
        return Snapshot(name: name, loaded: loaded)
    }

    func update(force: Bool = false) {
        guard let owner, let host, let ownID, host.catalog.trustedUser == owner, host.catalog.state.user == owner else {
            if owner != nil {
                reset()
            }
            return
        }
        let snapshot = current()
        if host.presenceOwner == nil || terminating {
            host.clearPresence()
            heartbeat?.cancel()
            heartbeat = nil
            peers.removeAll()
        } else {
            scheduleHeartbeat()
        }
        guard snapshot != sent || (force && !snapshot.loaded.isEmpty) else { return }
        if fields == nil, !snapshot.loaded.isEmpty {
            engine?.add([.saveZone(Self.zone)])
        }
        engine?.add([.saveRecord(ownID)])
    }

    func record(for id: SyncRecordID) -> SyncRecord? {
        guard id == ownID, let owner, owner == host?.catalog.trustedUser, owner == host?.catalog.state.user else { return nil }
        // Consent and the set of materialised pages may both have changed since enqueue.
        let snapshot = current()
        guard !snapshot.loaded.isEmpty || fields != nil,
              let payload = try? JSONEncoder().encode(snapshot), payload.count < SessionCodec.maxPayloadBytes else { return nil }
        return .init(id: id, type: .deviceSession, schema: 1, payload: payload, systemFields: fields)
    }

    private func receive(_ record: SyncRecord) {
        guard owns(zone: record.id.zone), UUID(uuidString: record.id.name) != nil else { return }
        let id = record.id.name
        peers[id] = nil
        guard record.type == .deviceSession, record.schema == 1, record.payload.count < SessionCodec.maxPayloadBytes,
              var snapshot = try? JSONDecoder().decode(Snapshot.self, from: record.payload) else { return }
        if record.id == ownID {
            fields = record.systemFields
            sent = snapshot
        } else if let date = record.modifiedAt, !snapshot.loaded.isEmpty {
            snapshot.name = ProfilePublicationSource(macName: snapshot.name).macName
            peers[id] = (snapshot, date)
        }
    }

    func handle(_ event: SyncEvent) async {
        switch event {
        case .account, .zonesDeleted:
            reset()
            noteChange()
            return
        case .fetched, .sent:
            break
        default:
            return
        }
        guard let owner else { return }
        guard await verified(owner) else {
            if self.owner == owner {
                reset(retry: true)
            }
            return
        }
        revision += 1
        switch event {
        case .fetched(let records, let deleted):
            records.forEach(receive)
            for id in deleted {
                peers[id.name] = nil
                if id == ownID {
                    fields = nil
                    sent = Snapshot()
                }
            }
        case .sent(let saved, _, let failed):
            saved.forEach(receive)
            for error in failed where error.id == ownID {
                switch error.failure {
                case .serverRecordChanged(let server):
                    receive(server)
                case .zoneNotFound, .unknownItem:
                    fields = nil
                    sent = Snapshot()
                default:
                    return // Retry on the next heartbeat, without spinning on quota failures.
                }
            }
        default:
            return
        }
        update()
    }
}

extension CloudSharedSpaces {
    var presenceOwner: String? {
        guard storageReadable, catalog.storageAvailable, let account = catalog.trustedUser, account == catalog.state.user,
              links.keys.contains(where: { presenceLink($0, owner: account) != nil }) else { return nil }
        return account
    }

    private func presenceLink(_ id: UUID, owner: String) -> SharedProfileLinks? {
        guard let profile = profiles[id], !profile.isPrivate, let link = links[id], let group = link.profile,
              isLive(id), permitsSharedInstance?(group, owner) != false else { return nil }
        let spaces = !link.spaces.isEmpty && catalog.ready.contains(.spaces) && isEnabled(.spaces, for: profile)
        let pins = !link.pins.isEmpty && catalog.ready.contains(.pins) && isEnabled(.pins, for: profile)
        return spaces || pins ? link : nil
    }

    func clearPresence() {
        for window in windows() {
            for tab in window.tabs where tab.presence != nil {
                tab.presence = nil
                tab.remoteMacNames = []
            }
        }
    }

    func loadedSharedRows(showing remote: [SharedTabPresence.Row: [String]], presence: SharedTabPresence) -> Set<SharedTabPresence.Row> {
        var loaded: Set<SharedTabPresence.Row> = []
        guard let owner = catalog.trustedUser else { return loaded }
        for window in windows() where !window.opensPrivately && window.windowKind == .standard && window.sessionClosedAt == nil {
            let profile = window.context.profile
            let link = presenceLink(profile.id, owner: owner)
            let pins = link != nil && catalog.ready.contains(.pins) && isEnabled(.pins, for: profile)
            let spaces = link != nil && catalog.ready.contains(.spaces) && isEnabled(.spaces, for: profile)
            var slots: [UUID: SharedProfileLinks.Slot] = [:]
            if spaces, let link {
                for (id, slot) in link.slots where slot.closedAfterRevision == nil && slot.pinID == nil {
                    if slot.window == window.windowID {
                        slots[id] = slot
                    }
                    if window.sharesSpaceTabs {
                        slots[slot.spaceTabID ?? id] = slot
                    }
                }
            }
            for tab in window.tabs {
                let row = link.flatMap { presenceRow(tab, link: $0, slots: slots, pins: pins, window: window) }
                tab.presence = row == nil ? nil : presence
                let names = row.flatMap { remote[$0] } ?? []
                if tab.remoteMacNames != names {
                    tab.remoteMacNames = names
                }
                if let row, tab.isMaterialised, !tab.isDeferred {
                    loaded.insert(row)
                }
            }
        }
        return loaded
    }

    private func presenceRow(
        _ tab: BrowserTab, link: SharedProfileLinks, slots: [UUID: SharedProfileLinks.Slot], pins: Bool, window: BrowserModel
    ) -> SharedTabPresence.Row? {
        guard !tab.isClosed, !tab.isPrivate, !tab.staysInItsWindow, tab.microTabID == nil, tab.extensionBaseURL == nil,
              !tab.isProvisionalDownloadPopup, let group = link.profile else { return nil }
        if let pin = tab.pinID {
            guard pins, let id = link.pins[pin], let item = catalog.item(id, in: .pins), item.kind == .pin,
                  !item.removed, item.profileID == group, item.url == (tab.pinnedURL?.absoluteString ?? tab.urlString), !tab.isAwayFromPin else { return nil }
            return .init(profile: group, id: id, pin: true)
        }
        guard !window.unplacedSpaceRows.contains(.tab(tab.id)), let local = tab.spaceID, window.knownSpaceIDs.contains(local),
              let space = link.spaces[local], let container = catalog.item(space, in: .spaces), !container.removed,
              container.kind == .space, container.profileID == group,
              let slot = slots[tab.id] ?? tab.spaceTabID.flatMap({ slots[$0] }),
              let item = catalog.item(slot.cloudID, in: .spaces), !item.removed, item.profileID == group,
              item.kind == .tab, item.spaceID == space, item.url == tab.urlString else { return nil }
        return .init(profile: group, id: item.id, pin: false)
    }
}
