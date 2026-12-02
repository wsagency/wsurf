// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import CefKit
import Foundation

extension ChromiumRemote {
    fileprivate struct RequestContext {
        let cachePath: String?
    }

    fileprivate enum ContextKey: Hashable {
        case disk(String)
        case memory(UUID)
    }

    struct ContextRegistry {
        fileprivate var known: [UUID: RequestContext] = [:]
        fileprivate var creating: [ContextKey: Int] = [:]
        fileprivate var draining: [ContextKey: CheckedContinuation<Void, Never>] = [:]
        fileprivate var releasing: Set<ContextKey> = []
    }

    func forgetKnownContexts() {
        requestContexts.known.removeAll()
    }

    /// Creates the profile's request context in the service (a disk profile when `cacheDirectory` is given, which must be a child
    /// of the root). True when the service has it. The service compares the cache path with the root it was given (the hello's,
    /// which is canonical), so a path built from a root that has an alias in it (`/var` for `/private/var`) is made canonical here
    /// first, the way the hello's root is. A path that is not the root or under it is refused here, before anything is made.
    func ensureContext(
        id: UUID, cacheDirectory: URL?, speculatively: Bool = false, mayCreate: () -> Bool = { true },
        sending: (@MainActor (CefRemoteMessage) async -> Attempt)? = nil
    ) async -> Bool {
        guard !Task.isCancelled, mayCreate() else { return false }
        let message = CefRemoteMessage(CefRemote.Op.createContext)
        message.set(CefRemote.Key.context, id.uuidString)
        let path: String?
        if let cacheDirectory {
            guard let rootURL = try? Self.prepareRoot(root()), let wanted = Self.canonicalPath(of: cacheDirectory),
                  Self.isInside(wanted, root: rootURL)
            else { return false }
            // The folder is not made here: the service checks the path against its root and then makes it.
            path = wanted.path
            message.set(CefRemote.Key.cachePath, wanted.path)
        } else {
            path = nil
        }
        let key = path.map(ContextKey.disk) ?? .memory(id)
        func eligible() -> Bool {
            !Task.isCancelled && mayCreate() && !requestContexts.releasing.contains(key)
        }
        guard eligible() else { return false }
        if requestContexts.known[id] != nil {
            return true
        }
        requestContexts.creating[key, default: 0] += 1
        defer {
            if let count = requestContexts.creating[key] {
                requestContexts.creating[key] = count == 1 ? nil : count - 1
                if count == 1 {
                    requestContexts.draining.removeValue(forKey: key)?.resume()
                }
            }
        }
        let (answer, answeredBy) = await requestTracked(message, speculatively: speculatively, maySend: eligible, sending: sending)
        guard case let .value(reply) = answer, reply.bool(CefRemote.Key.success), answeredBy == instance else {
            return false
        }
        requestContexts.known[id] = RequestContext(cachePath: path)
        return !Task.isCancelled && eligible()
    }

    /// Release by path because a service can own several context IDs for the same profile.
    func releaseDiskContexts(at directory: URL, sending: (@MainActor (CefRemoteMessage) async -> Attempt)? = nil) async -> Bool {
        guard let path = Self.canonicalPath(of: directory)?.path else { return false }
        let key = ContextKey.disk(path)
        guard requestContexts.releasing.insert(key).inserted else { return false }
        defer { requestContexts.releasing.remove(key) }
        await drainCreations(for: key)
        guard isServiceExpected || FileManager.default.fileExists(atPath: directory.path) else { return true }
        let message = CefRemoteMessage(CefRemote.Op.releaseDiskContexts)
        message.set(CefRemote.Key.cachePath, path)
        // A failed or interrupted reply leaves the erasure pending, with the files still intact.
        let (answer, answeredBy) = if let sending { await sending(message) } else { await requestOnce(message, timeout: nil) }
        guard case let .value(reply) = answer, reply.bool(CefRemote.Key.success), answeredBy == instance else { return false }
        requestContexts.known = requestContexts.known.filter { $0.value.cachePath != path }
        return true
    }

    func releaseMemoryContext(id: UUID) async -> Bool {
        let key = ContextKey.memory(id)
        guard requestContexts.releasing.insert(key).inserted else { return false }
        defer { requestContexts.releasing.remove(key) }
        await drainCreations(for: key)
        guard isServiceExpected else { return true }
        let message = CefRemoteMessage(CefRemote.Op.releaseMemoryContext)
        message.set(CefRemote.Key.context, id.uuidString)
        let (answer, answeredBy) = await requestOnce(message, timeout: nil)
        guard answeredBy == instance else { return true } // The old instance already took its in-memory context with it.
        guard case let .value(reply) = answer, reply.bool(CefRemote.Key.success) else { return false }
        requestContexts.known[id] = nil
        return true
    }

    private func drainCreations(for key: ContextKey) async {
        if requestContexts.creating[key] != nil {
            await withCheckedContinuation { requestContexts.draining[key] = $0 }
        }
    }

    func hasContext(id: UUID) -> Bool {
        requestContexts.known[id] != nil
    }

    /// Ask only the service instance that owns the context. A last-tab flush must never launch a replacement service.
    func flushContextCookies(id: UUID) async -> Bool {
        guard isRunning, requestContexts.known[id] != nil else { return false }
        let message = CefRemoteMessage(CefRemote.Op.flushContextCookies)
        message.set(CefRemote.Key.context, id.uuidString)
        let (answer, answeredBy) = await requestOnce(message, timeout: nil)
        guard case let .value(reply) = answer, answeredBy == instance else { return false }
        return reply.bool(CefRemote.Key.success)
    }
}
