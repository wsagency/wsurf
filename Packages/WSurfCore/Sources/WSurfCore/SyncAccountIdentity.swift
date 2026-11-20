// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: MIT

/// CloudKit's opaque user record name identifies the account within this app's container.
public protocol SyncAccountIdentity: AnyObject {
    func currentAccountUser() async throws -> String
}
