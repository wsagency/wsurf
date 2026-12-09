// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import Foundation
import os
import WebKit
import WSurfVault

/// Copies a sign-in flow's own cookies from a profile's Chromium store to its WebKit store when a Chromium tab moves to WebKit for a
/// WebKit-only provider (`SitePermissions.webKitOnlyOrigins`). The sites that started the flow (an app's CSRF cookie, an SSO
/// session) set them in Chromium, and the provider's callback arrives in WebKit, which would otherwise reject it.
/// Only cookies of the flow's own origins move, never the provider's (WebKit owns that session), never a partitioned cookie
/// (WebKit has no partition to keep it in), and only within one profile: the Chromium page must belong to the tab's own context.
@MainActor
enum SignInCookieHandoff {
    private static let log = Logger(subsystem: "io.wsagency.wsurf", category: "signin-handoff")

    /// The cookies of `cookies` that a page of one of `origins` receives, without those of a WebKit-only site.
    nonisolated static func cookies(_ cookies: [SiteCookie], for origins: Set<String>) -> [SiteCookie] {
        let hosts = origins.filter { !SitePermissions.webKitOnlySites.contains(SitePermissions.site(for: $0)) }
            .compactMap { URL(string: $0).flatMap(SiteCookies.host(of:)) }
        let providers = SitePermissions.webKitOnlyOrigins.compactMap { URL(string: $0).flatMap(SiteCookies.host(of:)) }
        return cookies.filter { cookie in
            cookie.partitionKey == nil
                && hosts.contains { SiteCookies.applies(domain: cookie.domain, to: $0) }
                && !providers.contains { SiteCookies.applies(domain: cookie.domain, to: $0) }
        }
    }

    /// `cookie` as WebKit stores it, with every attribute it had in Chromium. A host-only cookie keeps its bare domain (which is what
    /// keeps a `__Host-` cookie valid), a session cookie gets no expiry. An unspecified SameSite becomes Lax, the policy Chromium
    /// applied to it, rather than WebKit's looser default; `None` is WebKit's unspecified policy.
    nonisolated static func httpCookie(_ cookie: SiteCookie) -> HTTPCookie? {
        var properties: [HTTPCookiePropertyKey: Any] = [
            .name: cookie.name, .value: cookie.value, .domain: cookie.domain, .path: cookie.path,
        ]
        if let expires = cookie.expiresDate {
            properties[.expires] = expires
        }
        if cookie.isSecure {
            properties[.secure] = "TRUE"
        }
        if cookie.isHTTPOnly {
            properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE"
        }
        switch cookie.sameSite?.lowercased() {
        case "lax":
            properties[.sameSitePolicy] = HTTPCookieStringPolicy.sameSiteLax
        case "strict":
            properties[.sameSitePolicy] = HTTPCookieStringPolicy.sameSiteStrict
        case "none":
            break
        default:
            properties[.sameSitePolicy] = HTTPCookieStringPolicy.sameSiteLax
        }
        return HTTPCookie(properties: properties)
    }

    /// Whether WebKit's own copy of `incoming` is fresher and stays: only for a domain cookie (`.example.com`, which a sibling site
    /// may have renewed in WebKit) that WebKit holds with the same name, domain and path and a strictly later expiry. A host-only
    /// or session cookie of the flow is always written: it is the state the provider's callback needs.
    nonisolated static func keepsWebKitCopy(of incoming: HTTPCookie, in existing: [HTTPCookie]) -> Bool {
        guard incoming.domain.hasPrefix("."), let expires = incoming.expiresDate else { return false }
        return existing.contains {
            $0.name == incoming.name && $0.domain == incoming.domain && $0.path == incoming.path
                && ($0.expiresDate.map { $0 > expires } ?? false)
        }
    }

    /// `operation`'s result, or nil once `limit` passes first or the caller is cancelled (a newer navigation). The operation is
    /// then cancelled and must end on cancellation, as a DevTools command does.
    static func result<T: Sendable>(within limit: Duration, of operation: @escaping @MainActor @Sendable () async -> T?) async -> T? {
        let work = Task { @MainActor in await operation() }
        let timer = Task {
            try? await Task.sleep(for: limit)
            work.cancel()
        }
        defer { timer.cancel() }
        let value = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        return work.isCancelled ? nil : value
    }

    /// Copies the Chromium cookies of `origins` into `store`. Reads `page` when it is a live page of `context`, else any live
    /// Chromium page of `context`; it never starts Chromium. Returns how many cookies were copied: none when Chromium cannot be
    /// read, the private session ended, or the task was cancelled (an abandoned navigation writes nothing).
    /// A wedged Chromium must not hold the provider's page for DevTools' own 15-second limit: past `readLimit` the sign-in goes on
    /// without the cookies.
    static func copy(
        origins: Set<String>, context: BrowserProfileContext, preferring page: ChromiumPage?, into store: WKHTTPCookieStore,
        readLimit: Duration = .seconds(3), authorized: (@MainActor () -> Bool)? = nil
    ) async -> Int {
        guard !origins.isEmpty, !context.privateSessionEnded else { return 0 }
        let source = page.flatMap { $0.context.contextID == context.contextID && !$0.isClosed && ($0.raw != nil || $0.remote != nil) ? $0 : nil }
            ?? SiteCookies.livePage(context)
        guard let source else { return 0 }
        let read = await result(within: readLimit) { () -> [SiteCookie]? in
            do {
                return try await SiteCookies.chromiumCookies(source)
            } catch {
                log.error("Could not read Chromium cookies for a sign-in: \(error.localizedDescription, privacy: .public)")
                return nil
            }
        }
        guard let all = read else { return 0 }
        let existing = await store.allCookies()
        var copied = 0
        for cookie in cookies(all, for: origins).compactMap(httpCookie) where !keepsWebKitCopy(of: cookie, in: existing) {
            guard !Task.isCancelled, !context.privateSessionEnded, authorized?() ?? true else { break }
            await store.setCookie(cookie)
            copied += 1
        }
        return copied
    }

    // MARK: Back to Chromium

    /// The website a host belongs to, as cookies see it: its registrable domain, or the host itself without one (`localhost`,
    /// an address).
    nonisolated static func website(of host: String) -> String? {
        let name = host.hasPrefix(".") ? String(host.dropFirst()) : host
        return SiteCookies.canonicalHost(name).map { RelyingPartyPolicy.registrableDomain(of: $0) ?? $0 }
    }

    /// `cookie` as DevTools' `Network.setCookie` takes it, with every attribute it had in WebKit. A domain cookie (`.example.com`)
    /// goes by its domain. A host-only cookie goes by the address of its host and no domain, which is what makes Chromium keep it
    /// host-only and keeps a `__Host-` cookie valid; an IPv6 host needs its brackets there.
    /// WebKit reports `SameSite=None` and no policy alike, so neither is passed on and Chromium applies its own default, Lax:
    /// a cookie never becomes looser than its site set it.
    nonisolated static func chromiumParameters(_ cookie: HTTPCookie) -> [String: Any] {
        // ponytail: a cookie the site did set to None is Lax in Chromium, so a session that an embedded frame of another website
        // reads does not follow. Needs WebKit to report the two apart.
        var params: [String: Any] = [
            "name": cookie.name, "value": cookie.value, "path": cookie.path,
            "secure": cookie.isSecure, "httpOnly": cookie.isHTTPOnly,
        ]
        if cookie.domain.hasPrefix(".") {
            params["domain"] = cookie.domain
        } else {
            let host = cookie.domain.contains(":") && !cookie.domain.hasPrefix("[") ? "[\(cookie.domain)]" : cookie.domain
            params["url"] = "\(cookie.isSecure ? "https" : "http")://\(host)/"
        }
        if let expires = cookie.expiresDate {
            params["expires"] = expires.timeIntervalSince1970
        }
        switch cookie.sameSitePolicy?.rawValue.lowercased() {
        case "lax":
            params["sameSite"] = "Lax"
        case "strict":
            params["sameSite"] = "Strict"
        default:
            break
        }
        return params
    }

    /// Writes `cookies` through `page` and returns how many Chromium took. A cookie Chromium refuses is skipped, so one odd
    /// cookie does not cost the session the rest; a page that closed or a connection that ended is thrown.
    private static func write(_ cookies: [HTTPCookie], through page: ChromiumPage, context: BrowserProfileContext) async throws -> Int {
        var taken = 0
        for cookie in cookies {
            guard !context.privateSessionEnded else { break }
            do {
                let answer = try await page.command("Network.setCookie", params: chromiumParameters(cookie))
                if answer["success"] as? Bool == true {
                    taken += 1
                }
            } catch ChromiumError.protocolFailure {
                continue
            }
        }
        return taken
    }

    /// The way back, after the sign-in: copies the WebKit cookies of the website of `origin` from `store` into the profile's
    /// Chromium store, replacing Chromium's own. WebKit had to finish the sign-in (the provider loads only there), so the session
    /// exists in WebKit alone and a website set to Chromium would open signed out in its next tab. The whole website moves, so
    /// its sibling hosts' cookies come too (for a Google service that is the Google session itself). Only that website: the
    /// caller names the page the tab shows, never a site a page could choose. Only within one profile.
    /// Returns how many cookies Chromium took, or nil when Chromium could not be reached, so the caller may try again.
    static func mirror(origin: String, context: BrowserProfileContext, from store: WKHTTPCookieStore) async -> Int? {
        // ponytail: never starts Chromium, so a sign-in finished before Chromium first runs in this launch is not copied until
        // the tab's next page. Queue the website and copy when the profile's Chromium context starts, if that turns out to matter.
        guard let website = URL(string: origin).flatMap(SiteCookies.host(of:)).flatMap(website(of:)), !context.privateSessionEnded,
              SiteCookies.chromiumAccess(context, allowStartup: false) == .available else { return nil }
        let cookies = await store.allCookies().filter { Self.website(of: $0.domain) == website }
        guard !cookies.isEmpty else { return 0 }
        // The page found first may be the one the tab left for WebKit, which closes under the copy: a second page takes over.
        for attempt in 0 ..< 2 {
            do {
                guard let taken = try await SiteCookies.withChromium(context: context, { page in
                    try await write(cookies, through: page, context: context)
                }) else { return nil }
                ChromiumRuntime.shared.flushCookieStore(contextID: context.contextID)
                log.info("Copied \(taken, privacy: .public) of \(cookies.count, privacy: .public) sign-in cookies to Chromium")
                return taken
            } catch ChromiumError.closed where attempt == 0 {
                continue
            } catch {
                log.error("Could not copy a sign-in to Chromium: \(error.localizedDescription, privacy: .public)")
                return nil
            }
        }
        return nil
    }
}
