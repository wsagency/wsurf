// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import CloudKit
import Foundation
import os
import Security

// Operator-only companion. One process per signature. Requests, responses and encrypted
// vault records stay on anonymous pipes. Never log CloudKit's errors or record IDs.
enum TransferError: Error {
    case retired, signature, account, changed, unsupported, partial, missingSource, destinationChanged, verification, pipes
}

struct Entry: Codable, Equatable {
    let name: String
    let type: String
    let schema: Int
    let payload: Data

    init(_ record: CKRecord, zone: String) throws {
        guard record.recordID.zoneID.zoneName == zone, record.parent == nil, record.share == nil,
              Set(record.allKeys()).isSubset(of: ["payload", "schemaVersion"]),
              let value = CloudKitMapping.syncRecord(record), value.schema == 1, !value.payload.isEmpty,
              Self.accepts(value.type, in: zone) else { throw TransferError.unsupported }
        name = value.id.name
        type = value.type.rawValue
        schema = value.schema
        payload = value.payload
    }

    static func accepts(_ type: SyncRecordType, in zone: String) -> Bool {
        switch type {
        case .sharedSpaceItem:
            zone == "shared-spaces" || zone == "shared-profiles"
        case .sharedPin:
            zone == "shared-pins"
        case .macSetting:
            zone == "mac-prefs-providers" || zone.hasPrefix("mac-prefs-providers-") || zone.hasPrefix("mac-prefs-websites-")
        case .item, .vault:
            SyncZone.vaultIDs(zone) != nil
        default:
            false
        }
    }

    func fresh(in zone: String, owner: String) throws -> CKRecord {
        guard let kind = SyncRecordType(rawValue: type), Self.accepts(kind, in: zone), schema == 1, !payload.isEmpty else {
            throw TransferError.unsupported
        }
        let value = SyncRecord(id: .init(zone: zone, name: name), type: kind, schema: schema, payload: payload)
        return CloudKitMapping.ckRecord(value, ownerName: owner)
    }
}

struct Readback: Codable {
    var values: [String: Entry] = [:]
    var fields: [String: Data] = [:]

    func additions(from wanted: [String: Entry]) throws -> [Entry] {
        guard values.allSatisfy({ wanted[$0.key] == $0.value }) else { throw TransferError.destinationChanged }
        return wanted.filter { values[$0.key] == nil }.map(\.value).sorted { $0.name < $1.name }
    }
}

struct Request: Decodable {
    let action: String
    let owner: String
    let zones: [String: [String: Entry]]
    let protectedInstances: Set<String>
}

struct Retirement: Codable {
    let owner: String
    let kind: String
    let id: UUID

    func check(name: String, account: String, protected: Set<String>) throws {
        guard account == owner, ["vaults", "shared"].contains(kind), name == kind + "-" + id.uuidString,
              !protected.contains(name) else { throw TransferError.retired }
    }
}

final class Account: Sendable {
    let container = CKContainer(identifier: "iCloud.io.wsagency.wsurf")
    let owner: String
    private let changed = OSAllocatedUnfairLock(initialState: false)

    init(_ owner: String) {
        self.owner = owner
    }

    func didChange() {
        changed.withLock { $0 = true }
    }

    func verify() async throws {
        guard !owner.isEmpty, owner != CKCurrentUserDefaultName,
              try await container.accountStatus() == .available,
              try await container.userRecordID().recordName == owner else { throw TransferError.account }
        if changed.withLock({ $0 }) {
            throw TransferError.changed
        }
    }

    func read(_ zone: CKRecordZone.ID) async throws -> Readback {
        var result = Readback()
        var token: CKServerChangeToken?
        while true {
            try await verify()
            let page = try await container.privateCloudDatabase.recordZoneChanges(inZoneWith: zone, since: token)
            for (id, modification) in page.modificationResultsByID {
                let record = try modification.get().record
                guard record.recordID == id, let fields = CloudKitMapping.syncRecord(record)?.systemFields else { throw TransferError.partial }
                result.values[id.recordName] = try Entry(record, zone: zone.zoneName)
                result.fields[id.recordName] = fields
            }
            for deletion in page.deletions {
                result.values[deletion.recordID.recordName] = nil
                result.fields[deletion.recordID.recordName] = nil
            }
            if !page.moreComing {
                break
            }
            token = page.changeToken
        }
        try await verify()
        return result
    }

    func append(_ batch: [Entry], to zone: CKRecordZone.ID, create: Bool) async throws {
        let database = container.privateCloudDatabase
        if create {
            try await verify()
            _ = try await database.save(CKRecordZone(zoneID: zone))
        }
        for start in stride(from: 0, to: batch.count, by: 100) {
            let entries = batch[start..<min(start + 100, batch.count)]
            let records = try entries.map { try $0.fresh(in: zone.zoneName, owner: owner) }
            try await verify()
            let saved = try await database.modifyRecords(saving: records, deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: true)
            guard saved.saveResults.count == records.count else { throw TransferError.partial }
            for record in records {
                guard try saved.saveResults[record.recordID]?.get().recordID == record.recordID else { throw TransferError.partial }
            }
        }
    }

    // A surviving vault zone or catalog row does not overrule a confirmed
    // deletion. Check the source notice zone separately, never transfer it.
    func checkRetirements(_ request: Request, expected: Bool) async throws {
        guard !request.protectedInstances.isEmpty else { throw TransferError.unsupported }
        let zone = CloudKitMapping.zoneID("profile-retirements", ownerName: owner)
        var token: CKServerChangeToken?
        do {
            while true {
                try await verify()
                let page = try await container.privateCloudDatabase.recordZoneChanges(inZoneWith: zone, since: token)
                for (id, result) in page.modificationResultsByID {
                    let record = try result.get().record
                    guard id == record.recordID, let value = CloudKitMapping.syncRecord(record), value.type == .vault,
                          value.schema == 1 else { throw TransferError.unsupported }
                    let proof = try JSONDecoder().decode(Retirement.self, from: value.payload)
                    try proof.check(name: id.recordName, account: owner, protected: request.protectedInstances)
                }
                guard page.deletions.isEmpty else { throw TransferError.retired }
                guard page.moreComing else { break }
                token = page.changeToken
            }
        } catch let error as CKError where error.code == .zoneNotFound && token == nil && !expected {
            // No deletion ledger has ever been visible to this read.
        }
        try await verify()
    }

    func execute(_ request: Request) async throws -> [String: Readback] {
        try await verify()
        let existing = Set(try await container.privateCloudDatabase.allRecordZones().map { $0.zoneID.zoneName })
        let source = request.action == "read"
        if !source {
            let relevant = existing.filter { $0.hasPrefix("shared-") || $0.hasPrefix("mac-prefs-") || SyncZone.isVault($0) || $0 == "profile-retirements" }
            guard relevant.subtracting(["shared-tab-presence"]).isSubset(of: request.zones.keys) else { throw TransferError.destinationChanged }
        }
        var result: [String: Readback] = [:]
        var pending: [String: [Entry]] = [:]
        for (name, wanted) in request.zones {
            guard Entry.accepts(.vault, in: name) || Entry.accepts(.sharedPin, in: name) ||
                Entry.accepts(.macSetting, in: name) || Entry.accepts(.sharedSpaceItem, in: name) else { throw TransferError.unsupported }
            let zone = CloudKitMapping.zoneID(name, ownerName: owner)
            guard !source || existing.contains(name) else { throw TransferError.missingSource }
            let baseline = existing.contains(name) ? try await read(zone) : Readback()
            result[name] = baseline
            if !source {
                for (id, entry) in wanted {
                    guard id == entry.name else { throw TransferError.unsupported }
                    _ = try entry.fresh(in: name, owner: owner)
                }
                pending[name] = try baseline.additions(from: wanted)
            }
        }
        if source {
            try await checkRetirements(request, expected: existing.contains("profile-retirements"))
        }
        // Every selected zone has passed the collision check before the first write.
        if request.action == "copy" {
            for name in pending.keys.sorted() {
                let zone = CloudKitMapping.zoneID(name, ownerName: owner)
                try await append(pending[name] ?? [], to: zone, create: !existing.contains(name))
                result[name] = try await read(zone)
            }
        }
        if request.action == "copy" || request.action == "verify" {
            guard Set(request.zones.keys).isSubset(of: existing) || request.action == "copy",
                  request.zones.allSatisfy({ result[$0.key]?.values == $0.value }) else { throw TransferError.verification }
        }
        try await verify()
        return result
    }
}

@main
struct Transfer {
    static func validateSignature(source: Bool) throws {
        guard let task = SecTaskCreateFromSelf(nil), Bundle.main.bundleIdentifier == "io.wsagency.wsurf",
              let environment = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-container-environment" as CFString, nil) as? String,
              environment == (source ? "Development" : "Production"),
              let containers = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-container-identifiers" as CFString, nil) as? [String],
              containers == ["iCloud.io.wsagency.wsurf"] else { throw TransferError.signature }
    }

    static func main() async {
        do {
            if CommandLine.arguments == [CommandLine.arguments[0], "self-test"] {
                try selfTest()
                return
            }
            // The operator script starts the helper with subprocess.PIPE on both ends.
            var info = stat()
            for descriptor in [STDIN_FILENO, STDOUT_FILENO] {
                guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFIFO else { throw TransferError.pipes }
            }
            let request = try JSONDecoder().decode(Request.self, from: FileHandle.standardInput.readDataToEndOfFile())
            guard ["read", "plan", "copy", "verify"].contains(request.action) else { throw TransferError.unsupported }
            try validateSignature(source: request.action == "read")
            let account = Account(request.owner)
            let observer = NotificationCenter.default.addObserver(forName: .CKAccountChanged, object: nil, queue: nil) { _ in account.didChange() }
            defer { NotificationCenter.default.removeObserver(observer) }
            let result = try await account.execute(request)
            try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(result))
        } catch {
            let reason = (error as? TransferError).map { String(describing: $0) } ?? "system code \((error as NSError).code)"
            FileHandle.standardError.write(Data("Transfer stopped: \(reason)\n".utf8))
            exit(1)
        }
    }

    static func selfTest() throws {
        let name = "shared-spaces"
        let value = SyncRecord(id: .init(zone: name, name: UUID().uuidString), type: .sharedSpaceItem, schema: 1, payload: Data([1, 2]))
        let row = try Entry(CloudKitMapping.ckRecord(value), zone: name)
        let fresh = try row.fresh(in: name, owner: "fixture")
        guard fresh.recordChangeTag == nil, fresh.recordID.zoneID.ownerName == "fixture",
              try Entry(fresh, zone: name) == row,
              try Readback().additions(from: [row.name: row]) == [row],
              try Readback(values: [row.name: row]).additions(from: [row.name: row]).isEmpty else { throw TransferError.verification }
        do {
            _ = try Readback(values: [row.name: row]).additions(from: [:])
            throw TransferError.verification
        } catch TransferError.destinationChanged {}
        for kind in ["vaults", "shared"] {
            let proof = Retirement(owner: "fixture", kind: kind, id: UUID())
            let name = kind + "-" + proof.id.uuidString
            try proof.check(name: name, account: "fixture", protected: ["unrelated"])
            do {
                try proof.check(name: name, account: "fixture", protected: [name])
                throw TransferError.verification
            } catch TransferError.retired {}
        }
        guard !Entry.accepts(.deviceSession, in: name), !Entry.accepts(.vault, in: "profile-retirements") else { throw TransferError.verification }
    }
}
