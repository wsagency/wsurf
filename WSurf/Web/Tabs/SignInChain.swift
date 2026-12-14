// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import Foundation

/// The HTTP(S) main-frame origins a tab passed through on its way to a WebKit-only sign-in provider, such as
/// `app.example` -> `sso.example` -> `accounts.google.com`, and the engine that served each. Those sites keep the flow's state
/// (a CSRF cookie, the SSO session) in that engine, and the provider's callback must find it.
/// Bounded and short-lived: only the last `limit` distinct origins visited within `lifetime` of the provider hop count, and a
/// navigation the person starts begins it again.
nonisolated struct SignInChain: Sendable {
    static let limit = 6
    static let lifetime: TimeInterval = 120

    private var visits: [(origin: String, engine: BrowserEngine, at: Date)] = []

    /// Routing only. This never contributes origins to either direction of the cookie handoff.
    private struct Authorization {
        let provider: String
        let callback: String
        let engine: BrowserEngine
        let deadline: Date
        var navigationID: UUID?

        func includes(_ origin: String) -> Bool {
            origin == provider || origin == callback
        }
    }

    private var authorization: Authorization?

    mutating func endAuthorization() {
        authorization = nil
    }

    mutating func authorizationStarted(_ id: UUID?) {
        authorization?.navigationID = id
    }

    mutating func authorizationFailed(_ id: UUID?, isCurrent: Bool) {
        guard let authorization else { return }
        guard authorization.navigationID.map({ $0 == id }) ?? isCurrent else { return }
        endAuthorization()
    }

    var isEmpty: Bool {
        visits.isEmpty && authorization == nil
    }

    /// Keep a normal OAuth flow on its original page even if the provider has a different saved preference.
    /// A typed visit resets the chain. An unrelated website or a mandatory WebKit hop also ends this route.
    mutating func routeAuthorization(to url: URL, engine: BrowserEngine, now: Date) {
        let origin = SitePermissions.webOrigin(for: url)
        guard !origin.isEmpty, !SitePermissions.webKitOnlyOrigins.contains(origin) else {
            authorization = nil
            return
        }
        if let callback = Self.authorizationCallback(in: url) {
            authorization = Authorization(provider: origin, callback: callback, engine: engine, deadline: now.addingTimeInterval(Self.lifetime))
        } else if authorizationEngine(for: origin, now: now) == nil {
            authorization = nil
        }
    }

    func authorizationEngine(for origin: String, now: Date) -> BrowserEngine? {
        guard let authorization, now < authorization.deadline else { return nil }
        return authorizationPageEngine(for: origin)
    }

    /// The displayed page keeps its explanation after the routing window expires.
    func authorizationPageEngine(for origin: String) -> BrowserEngine? {
        guard let authorization, authorization.includes(origin) else { return nil }
        return authorization.engine
    }

    static func authorizationCallback(in url: URL) -> String? {
        guard url.query != nil, let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        if items.contains(where: { $0.name == "client_id" && $0.value?.isEmpty == false }) {
            return redirectOrigin(in: items)
        }
        // Google also uses ServiceLogin without an OAuth client when a Google app requests sign-in.
        guard SitePermissions.webOrigin(for: url) == "https://accounts.google.com", url.lastPathComponent == "ServiceLogin",
              let value = items.first(where: { $0.name == "continue" })?.value else { return nil }
        let callback = SitePermissions.webOrigin(for: URL(string: value))
        return callback.isEmpty ? nil : callback
    }

    /// `origin` becomes the latest visit, served by `engine`. Non-web addresses and the providers themselves are not kept.
    mutating func note(_ origin: String, engine: BrowserEngine, now: Date = Date()) {
        guard !origin.isEmpty, !SitePermissions.webKitOnlyOrigins.contains(origin) else { return }
        visits.removeAll { $0.origin == origin }
        visits.append((origin, engine, now))
        if visits.count > Self.limit {
            visits.removeFirst(visits.count - Self.limit)
        }
    }

    func visitedOrigins(servedBy engine: BrowserEngine? = nil, now: Date) -> Set<String> {
        Set(visits.filter { now.timeIntervalSince($0.at) <= Self.lifetime && (engine == nil || $0.engine == engine) }.map(\.origin))
    }

    /// The sites a hop to the provider at `url` belongs to: the recent chain plus the HTTP(S) origin of its `redirect_uri`,
    /// without any WebKit-only provider. With `engine`, only the visits that engine actually served: the page chooses
    /// `redirect_uri`, so it may keep the sign-in going but never names a site whose cookies move.
    func origins(leadingTo url: URL, servedBy engine: BrowserEngine? = nil, now: Date = Date()) -> Set<String> {
        var result = visitedOrigins(servedBy: engine, now: now)
        if engine == nil, let callback = Self.redirectOrigin(in: url) {
            result.insert(callback)
        }
        return result.subtracting(SitePermissions.webKitOnlyOrigins)
    }

    /// The HTTP(S) origin of an OAuth `redirect_uri` query parameter, such as `https://auth.example` for
    /// `redirect_uri=https%3A%2F%2Fauth.example%2Fcallback`. Nil when absent or not a web address.
    static func redirectOrigin(in url: URL) -> String? {
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        return redirectOrigin(in: items)
    }

    private static func redirectOrigin(in items: [URLQueryItem]) -> String? {
        let value = items.first { $0.name == "redirect_uri" }?.value
        let origin = SitePermissions.webOrigin(for: value.flatMap(URL.init(string:)))
        return origin.isEmpty ? nil : origin
    }
}
