// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import Foundation

/// Shared by WSurf and its service. The marker is a file under Chromium's root, and the durable catalog is its sibling.
public enum CefProfileErasure {
    public static let catalogName = "profiles.json"
    public static let startupLockWait: Duration = .milliseconds(750)
    private static let adoptionExtension = "adopting"

    public enum ReplayResult: Equatable, Sendable {
        case completed, lockContended
    }

    private struct Catalog: Decodable {
        struct Profile: Decodable { let id: UUID }
        let profiles: [Profile]
        let currentID: UUID
    }

    public static func markerDirectory(root: URL) -> URL {
        root.appending(path: "Profiles/Erased", directoryHint: .isDirectory)
    }

    /// Keep a replayable marker across the catalog write, including a failed write or a process crash.
    public static func commitAdoption(profileID: UUID, root: URL, commit: () throws -> Void) throws {
        guard let canonical = CefRemoteRoot.resolve(root.path) else { throw POSIXError(.EINVAL) }
        let directory = markerDirectory(root: URL(filePath: canonical, directoryHint: .isDirectory))
        guard CefRemoteRoot.resolve(directory.path) == directory.path else { throw POSIXError(.EINVAL) }
        let marker = directory.appending(path: profileID.uuidString)
        guard CefRemoteRoot.isPresent(directory.path) else {
            // Still check the rename, so an inaccessible marker directory cannot silently bypass the prerequisite.
            try moveForAdoption(marker)
            try commit()
            return
        }
        try withMarkerLock(directory) {
            try moveForAdoption(marker)
            try commit()
            // Publication is irreversible here. If unlink fails, replay will recognize the live UUID and clear the marker.
            try? unlinkMarker(marker.appendingPathExtension(adoptionExtension))
        }
    }

    private static func moveForAdoption(_ marker: URL) throws {
        var metadata = stat()
        if lstat(marker.path, &metadata) != 0 {
            guard errno == ENOENT else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            return
        }
        guard metadata.st_mode & S_IFMT == S_IFREG else { throw POSIXError(.EINVAL) }
        if rename(marker.path, marker.appendingPathExtension(adoptionExtension).path) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// Call with CEF stopped. Without a readable catalog there is no durable proof that a profile has been removed.
    @discardableResult
    public static func replay(root: URL, waitForLock: Duration = .zero) -> ReplayResult {
        guard root.lastPathComponent == "Chromium" else { return .completed }
        let files = FileManager.default
        let markers = markerDirectory(root: root)
        guard CefRemoteRoot.resolve(markers.path) == markers.path, CefRemoteRoot.isPresent(markers.path) else { return .completed }
        let deadline = ContinuousClock.now + waitForLock
        while true {
            do {
                try withMarkerLock(markers) { try replayMarkers(markers, root: root, files: files) }
                return .completed
            } catch let error as POSIXError where error.code == .EWOULDBLOCK {
                guard ContinuousClock.now < deadline else { return .lockContended }
                Thread.sleep(forTimeInterval: 0.025)
            } catch {
                return .completed
            }
        }
    }

    private static func replayMarkers(_ markers: URL, root: URL, files: FileManager) throws {
        let entries = try files.contentsOfDirectory(at: markers, includingPropertiesForKeys: [.isRegularFileKey])
        let catalog = root.deletingLastPathComponent().appending(path: catalogName)
        guard !entries.isEmpty, CefRemoteRoot.resolve(catalog.path) == catalog.path,
              let bytes = try? Data(contentsOf: catalog), let stored = try? JSONDecoder().decode(Catalog.self, from: bytes) else { return }
        let live = Set(stored.profiles.map(\.id)).union([stored.currentID, originalID, privateID])
        for marker in entries {
            let name = marker.pathExtension == adoptionExtension ? marker.deletingPathExtension().lastPathComponent : marker.lastPathComponent
            guard let id = UUID(uuidString: name), name == id.uuidString,
                  (try? marker.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            if !live.contains(id) {
                let directories = [root.appending(path: id.uuidString), root.appending(path: "Profiles/\(id.uuidString)")]
                for directory in directories {
                    try? files.removeItem(at: directory)
                }
                guard !directories.contains(where: { CefRemoteRoot.isPresent($0.path) }) else { continue }
            }
            try? unlinkMarker(marker)
        }
    }

    private static func unlinkMarker(_ marker: URL) throws {
        // A marker is a file. Never recursively remove an unexpected directory at the marker's path.
        if unlink(marker.path) != 0, errno != ENOENT {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private static func withMarkerLock(_ markers: URL, _ body: () throws -> Void) throws {
        let descriptor = open(markers.appending(path: ".lock").path, O_CREAT | O_NOFOLLOW | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        try body()
    }

    // WSurf's built-in IDs are reserved even when an older catalog omits them.
    private static let originalID = UUID(uuidString: "0E000000-0000-4000-A000-000000000001")!
    private static let privateID = UUID(uuidString: "0E000000-0000-4000-A000-000000000002")!
}
