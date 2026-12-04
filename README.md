<!-- Modified for WSurf by wsagency in 2026; based on Linen by Kavoye. -->
<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/assets/mark-white.svg">
  <img src=".github/assets/mark-black.svg" alt="WSurf" width="104" height="104">
</picture>

# WSurf

A macOS browser with a built-in assistant.

Ask the assistant to search, read websites, and use the tabs you have open.
It can click, type, and scroll. Click the page to stop the assistant and
continue browsing yourself.

WSurf is an independent fork of
[kavoye/linen-browser](https://github.com/kavoye/linen-browser). WSurf's own
code is under the [Business Source License 1.1](LICENSE); the Linen portions
keep their [Apache 2.0](LICENSES/Apache-2.0.txt) license, copyright notices,
and third-party attributions. See [NOTICE](NOTICE) for terms, provenance, and
the WSurf modification record.

<a href="#install">Install</a> ·
<a href="#what-it-does">Features</a> ·
<a href="#building">Build</a> ·
<a href="CONTRIBUTING.md">Contribute</a> ·
<a href="SUPPORT.md">Support</a>

<a href="https://github.com/wsagency/wsurf/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/wsagency/wsurf/ci.yml?branch=main&style=flat-square&label=CI" alt="CI status"></a>
<img src="https://img.shields.io/badge/macOS-26%2B-1c1c1e?style=flat-square" alt="macOS 26 or later">
<img src="https://img.shields.io/badge/Apple%20silicon-1c1c1e?style=flat-square" alt="Apple silicon">
<img src="https://img.shields.io/badge/license-BSL%201.1-1c1c1e?style=flat-square" alt="Business Source License 1.1">

</div>

## Install

Requires **macOS 26 or later** and **Apple silicon**.

Get the signed and notarized disk image from [Download WSurf](https://wsurf.app/download).
Open it and drag WSurf to Applications. [GitHub Releases](https://github.com/wsagency/wsurf/releases)
hosts the original files and release notes and is the fallback until a public
signed release is available. See [public download stats](https://wsurf.app/downloads/).

This README describes the current source. See the [release notes](CHANGELOG.md)
for upstream historical release facts and WSurf changes; historical entries are
labelled as inherited provenance and are not claims that WSurf published those
versions.

## What it does

- Browse in separate windows with tabs, folders, Favorites, pins, and split view.
  Move live tabs between windows of the same profile without reloading; tabs
  cannot move between profiles or private sessions. Windows restore after relaunch.
  Search your history, resume downloads, and view synced lyrics.
- Import bookmarks from another browser's HTML export in Settings › General.
- Choose Open Link in New Window from a link's context menu; hold Option for
  a new private window. History and frequent-site links offer the same actions.
- In the command palette, type a supported site name or domain and press Tab
  to search that site. Enter opens results in a new tab; Option-Enter uses the
  current tab. Backspace in an empty query removes the site chip; its remove
  button preserves a query you have already typed. Settings › General › Command
  palette › Section order lets you move result sections up or down or reset
  them. A typed address keeps Search or ask first.
- The address field and the Start Page field search a site the same way: type a
  supported site name, press Tab, then type your query. Enter opens the results
  in the current tab. Backspace in an empty field, Escape, or leaving the field
  ends the site search. A page's own address never offers a site.
- **Choose a website engine:** Website Settings › Browser Engine selects
  WebKit (default) or embedded Chromium. Changing engines reloads the website
  and resets its Back/Forward history; cookies, storage, and sign-ins are separate.
- **Choose a theme:** Settings › Appearance separates System, Light, or Dark
  appearance from the theme. WSurf, Standard, Calm, Catppuccin, Gruvbox, Rosé Pine,
  Nord, and Dracula each have light and dark variants. WSurf is the default only
  for a fresh install; existing choices and customizations migrate. Each theme
  remembers Plain or Glass, transparency, and separate light/dark brightness.
  Sliders and colors preview before committing; changing a built-in theme's
  colors makes a saved copy, and you can save, rename, duplicate, and delete
  your own themes. Settings › Appearance also chooses the Dock icon. Control
  icons and URL text have independent colors and opacity, and Reset restores the original colors of the variant you edit.
  Unreadable text and control-icon colors are adjusted at drawing time without
  replacing their saved values. Controls inside a glass card use solid fills;
  Reduce Transparency or Increase Contrast uses solid stand-ins.
- **Tune the sidebar:** Settings › Appearance › Sidebar controls the installed
  font family, text size and weight, row spacing, and folder tint (including none).
  Loaded and unloaded text/icon colors and opacity are saved separately for each
  theme. Original favicons remain recognizable in monochrome. Click a tab title
  to activate it; use Right-click › Rename to edit its name.
- **Close or unload:** X removes an unpinned tab and its link; ⌘-click its
  control to unload instead. Pinned tabs unload with the curved-down arrow or
  reload with Play; ⌘-click their control to remove the pin and tab.
  Right-click › Unload Tab retains the link, pin, and folder membership.
  Middle-click also unloads. ⌘W removes an unpinned tab (undo and ⇧⌘T bring it
  back) and unloads a pinned tab, a favorite, or a page in a pinned folder; the
  File menu item reads Close Tab or Unload Tab to match. A folder's curved-down
  arrow unloads all descendant tabs; X is reserved for removal. Existing unload
  protections remain.
- **Free memory:** File › Free Memory unloads every background tab in every
  window, in WebKit and Chromium. They reload when you open them, and pins and
  folders keep their links. Each window's current tab, favorites, private tabs,
  and tabs that play audio, use the camera or microphone, download, or hold
  unsaved form input stay loaded.
- **Keep favorites:** Right-click a tab › Add to Favorites promotes its existing
  link into the icon-only strip above the sidebar without a duplicate row.
  Favorites belong to the current profile and never sleep automatically.
  Their context menu can unload them manually or return them to ordinary pins.
- **Create and restore folders:** New Folder and Move to Folder › New Folder
  reveal the new folder and focus its inline name editor, including in icons-only
  mode. Undo, ⌘Z, or Ctrl-Z restores deleted folders and removed links with their
  names, hierarchy, pins, and positions. Text editors retain their own Undo.
- **Pinned tabs keep their place and page:** Everything above the pin line is
  pinned: pins, Favorites, and every tab in a pinned folder. Each remembers its
  pinned page. Browsing away keeps the tab pinned and in place, and unloading it
  (X, ⌘W, or sleep) brings it back to that page. While it is away, Right-click ›
  Update Pinned URL, or ⌘D, makes the page on screen its pinned page; Undo
  restores the old one.
- **Pin folders:** Right-click a folder › Pin moves it into the top pinned
  section and pins every tab in it; Unpin moves it below the remaining pins and
  unpins them. Empty folders can be pinned, and folder pin state and order
  survive a restart. Deleting a pinned folder or moving its tabs out keeps them
  pinned above ordinary rows.
- **Ask the assistant:** type in the address field or hold ⌥Space to speak.
  Use `@` to include a tab, attach files, and review actions in Agent Activity.
  Batch filling supports up to 32 nonsensitive form controls without submitting.
  Provider rate limits pause with saved progress after bounded retries; wait,
  then choose Continue rather than repeating completed browser actions.
- **Preview links:** hold Shift over a link for a summary, or Shift-click to
  open a preview.
- **Fill forms:** save and fill passwords, passkeys and verification codes in
  Credential Manager, an encrypted per-profile vault you unlock with a passkey.
  Its Credentials and Settings tabs separate searchable, filtered credentials
  from vault naming, per-vault lock times and statistics. A sectioned editor
  keeps sign-in details, websites, verification codes, passkeys and notes together.
  History beside the editor shows a credential's earlier versions; a value copied
  back from it is written only when you save. Credentials can be grouped by site
  and merged. The review of an import from Passwords also names what you changed
  in WSurf and lists saved credentials Passwords no longer has, which stay unless
  you choose to move them to Trash. The native fill dropdown can search the
  logins already authorized for the site without sending the query to the page.
  When none is saved for the exact site, it can offer logins saved for other
  websites of the same domain, add the website to such a credential after you
  confirm, and unlock a locked vault from the dropdown. Any credential value
  can be copied. Several credentials can be selected to move to Trash or merge,
  the last five actions can be undone, and a vault that is not the last can be
  deleted after you type its name and confirm with its passkey (an empty one is deleted at once).
  Payment cards, contacts and addresses are saved in the vault (and can be
  imported from a Safari export or from Contacts); filling or showing a card
  asks for Touch ID or your Mac password.
- **Add WebKit extensions:** install from the Chrome Web Store or Firefox Add-ons.
  An update that asks for more permissions or websites is held until you approve it.
- Use profiles to keep cookies, history, tabs, permissions, and extensions
  separate. Regular windows of one profile share these services but keep their
  tab selection and assistant task independent. Press ⇧⌘N for a new private
  window; closing it ends only that private session.

The Apple Passwords compatibility work preserves Apple's official Chrome
extension identity, public key, authentication, PIN, and native protocol
contracts. That identity is an external Apple client contract, not WSurf
branding. Source fixtures and extension parsing are covered, but real Apple
Passwords PIN, fill, save, OTP, 15-minute idle, lock, and sleep behavior has
not been verified in an own signed WSurf build.

Credential Manager is WSurf’s only built-in password store. Passwords saved by
earlier builds are imported once, after you review them, on the Settings tab of
Settings › Autofill. The old list is deleted only after that import and your
confirmation. Installed extensions still act until you turn them off in
Extensions, and Settings warns you. Credential Manager keeps passwords, ES256
passkeys, and one-time codes in an encrypted per-profile store unlocked by a
passkey. If any window leaves the profile, every window of that profile locks.
It is unavailable in private browsing. WSurf makes no promise to zero memory,
and there is no recovery key, master password, or Keychain fallback: losing
every unlock passkey loses the store. The source also adds an exchange-only
credential-exchange extension. This feature is in source and not released.
Native PRF, real user presence and verification, the six Apple Passwords
transfers, Settings keyboard and VoiceOver behavior, and Stage are not verified.
A WebKit iframe credential request currently fails closed as unsupported;
Chromium requires native effective policy.

Login-save attempts last 120 seconds, or 300 seconds when a verification step
has been seen, counted from the attempt rather than extended by later activity.
Completion detection handles redirects and in-page forms but is not proof that
the server accepted a login. Only explicit Save or Update writes credentials;
a save refused because the page changed says that nothing was saved.

### Choose a model

Use Apple Intelligence on your Mac, add a provider API key, or connect to a local
server such as Ollama or LM Studio. Supported providers include OpenAI,
Anthropic, Gemini, DeepSeek, Groq, Mistral, OpenRouter, and xAI.

### Assistant and MCP

External assistants such as Claude Code or Codex connect through WSurf's
[MCP server](MCP.md) and can use only the tabs you share. Each connection stays
bound to its original regular window, shows a badge with a Stop button, and can
be paired so you can revoke it later. For development and QA you can give a
paired app Developer access on developer sites such as localhost: it can read
console and network detail, type test passwords, run scripts and compare a page in
WebKit and Chromium. [MCP.md](MCP.md) lists the tools, the access levels and what
is never shared.

## Privacy and control

- Set assistant access for each website and enable its tools in Settings ›
  Assistant. The assistant asks before making purchases, sending information,
  or signing in. It cannot fill passwords or card numbers; use browser autofill.
- External-app approvals can be remembered for a specific website and app.
  Revoke them in Website Settings › Opening apps. Unknown origins ask each time;
  private-tab approvals are temporary.
- API keys stay in Keychain and are sent only to their provider. Submitted
  messages, shared page content, and attachments go to the selected model.
- On-device voice converts speech to text on your Mac. OpenAI dictation and voice
  conversations send microphone audio to OpenAI.
- Each private window has separate temporary website storage and permissions.
  Private browsing does not save history, tabs, or assistant transcripts.
- WSurf blocks known third-party trackers by default. WebKit extensions can
  block additional trackers.

The assistant uses AI and can make mistakes. Check important information.
Report vulnerabilities privately through [Security](SECURITY.md).

## Known limitations

- Pins and folders replace a separate bookmarks manager. Import bookmarks from
  an HTML export in Settings › General; history is not imported.
- Website notifications require WSurf to be running. There is no background web
  push.
- Chromium starts only when a website needs it. Closing or unloading its last
  tab ends its page processes, but Chromium's graphics, network and storage
  helper processes and its runtime stay until you quit WSurf, because the
  embedded Chromium cannot be restarted inside a running app. Quit and reopen
  WSurf to release them fully. Adding Chromium does not guarantee lower RAM,
  CPU, or faster websites. Unloaded Chromium tabs restore their address, not
  their Back/Forward history.
- Extension integration and native WebKit Picture in Picture remain WebKit-only.
- WSurf intentionally does not request Apple's managed browser passkey
  entitlement. Passkeys kept by the system (Apple Passwords, a phone, a
  security key) are not guaranteed to work for arbitrary websites in WebKit,
  which is where a normal tab's Use Another Device or Key… and every private
  tab send the request. Security-key and Chromium behavior is unverified.
  Vault-managed WebAuthn and Apple Passwords exchange use separate paths. See
  [Releasing](RELEASING.md).
- In a normal tab every passkey request is shown to you first. Choose
  Credential Manager, or Use Another Device or Key… to hand the same request to
  the system’s authenticator (Apple Passwords, a phone, a security key). Private
  tabs use the system’s authenticator directly.

WSurf keeps its own data in `~/Library/Application Support/WSurf` and uses
separate WSurf defaults, stage, native-host, MCP, logger, and `WSURF_*`
configuration namespaces. It does not alias or automatically copy personal data
from another browser.

Chromium errors remain visible on standard error; WSurf does not keep a CEF
debug log file. Inspect captured native diagnostics before sharing them: they
can contain local paths and website details.

## Building

Requires **Xcode 27.0 or later** and its Metal toolchain component.

```bash
git clone https://github.com/wsagency/wsurf.git
cd wsurf
open WSurf.xcodeproj
```

Select the `WSurf` target, set your team in **Signing & Capabilities**, then
build and run the `WSurf` scheme. Dependencies resolve automatically.

The vendored CefSwift package (`Packages/CefSwift`, with small patches listed in its
`WSURF-PATCHES.md`) supplies Chromium. `Tools/embed-chromium.sh` downloads the CEF
framework once into the package's gitignored `.cef/` folder, then embeds it with the
helper apps and licenses and signs them with the build's identity. A production
distribution requires proper signing; an ad-hoc debug build is not a verified release.

WSurf intentionally omits Apple's managed browser passkey entitlement. The app
still needs a Developer ID profile authorizing its associated-domains,
keychain-access-groups, and credential-provider entitlements; the exchange
extension needs its own profile. See [Releasing](RELEASING.md).

Use a normally signed build for Keychain access and manual Apple Passwords
compatibility checks. The current source/test checks do not establish real
vault authentication or fill/save behavior. See [Contributing](CONTRIBUTING.md)
for test commands and development guidelines, [Architecture](ARCHITECTURE.md)
for the code structure, and [Releasing](RELEASING.md) for distribution.

### Session worktrees

omp sessions use [`.omp/config.yml`](.omp/config.yml) to place worktrees under
`~/projects/wsurf-project/wsurf/.wt`. Work on feature branches in those worktrees;
keep the primary checkout on `main`. Changes to `main` must be merged through
a pull request; never commit or push directly to `main`.

## Website and domain association

[`wsurf.app/`](wsurf.app/) contains the static website and the [WSurf design system](wsurf.app/design-system/README.md).
The public route `/design-system/` includes Tandem artwork, shipping Dock icons,
design tokens, reusable component examples and [instructions for AI tools](wsurf.app/design-system/AI.md).
Serve `wsurf.app/` as the document root, including its hidden `.well-known/` directory.
The checked-in pages, styles and media work directly from a static server.

Preview locally:

```bash
python3 -m http.server 8765 --bind 127.0.0.1 --directory wsurf.app
```

The public association file must be served at
`https://wsurf.app/.well-known/apple-app-site-association` with HTTP 200,
`Content-Type: application/json`, valid HTTPS, and no redirect or authentication.
The Python preview server serves the extensionless file as
`application/octet-stream`; configure the production server's MIME type explicitly.
For Nginx, inside the server block whose root is the deployed website:

```nginx
location = /.well-known/apple-app-site-association {
    default_type application/json;
    try_files $uri =404;
}
```

The file authorizes `5X68L55TNU.io.wsagency.wsurf`, using the repository's
configured release team and bundle ID. Before enabling passkey vault unlock,
confirm it matches the signed app's `application-identifier`; the App ID prefix
is not necessarily the Team ID. The app declares the `webcredentials:wsurf.app`
Associated Domains entitlement, which its profile must authorize. This website does not
implement credential migration or vault unlock, and contains no certificates,
private keys, vault data, or PRF results. Keep Apple signing material out of
the website deployment.

### Cloudflare Workers

[`wrangler.jsonc`](wrangler.jsonc) defines the Worker `wsurf-site`
with `./wsurf.app` as its document root and `workers_dev` disabled. The existing
`wsurf.app` Custom Domain is managed separately: the configuration deliberately
omits `routes`, so recurring deployments do not need DNS or domain permissions.
[`wsurf.app/_headers`](wsurf.app/_headers) sets the association file's
`Content-Type: application/json`. The existing hidden `.well-known` file and
its app identity are preserved.

The [download Worker](worker/index.ts) redirects to disk images on GitHub
Releases, which also hosts the Sparkle appcast and update archives. Its
SQLite-backed Durable Object stores aggregate counts. It reconciles
website download starts with GitHub counts and shows daily totals in UTC.
GitHub-only downloads appear on the day the Worker sees the increase.
The website sets no cookies; it uses cookie-free Cloudflare Web Analytics
and Workers Observability (plus first-party `/webmcp.js` on `/`, `/docs/`
and `/mcp/`), while the counter's storage holds no IP addresses or
user-agent strings. Wrangler provisions the Durable Object as part of
deployment.

The sole production deploy path is GitHub Actions: a PR merged into `main` in
`wsagency/wsurf` triggers the existing `CI` workflow. After that exact commit's
push-triggered CI succeeds,
[`deploy-site.yml`](.github/workflows/deploy-site.yml) checks out the tested
SHA and runs `npx --yes wrangler@4.136.2 deploy` to publish to
`https://wsurf.app`. Superseded main commits are skipped. Failed CI, PR/fork/tag
and other-branch runs cannot deploy. There is no native Workers Builds
connection, GitHub App grant, or competing manual path. Native app signing and
release workflows remain independent.

The repository secret `CLOUDFLARE_API_TOKEN` is restricted to **Individual Workers
Editor** on the existing `wsurf-site` only. It has no account-wide, DNS, route,
KV, or R2 grant. Never use operator master credentials as the build secret or
add `routes` to this scoped configuration. Custom Domain changes require
separately authorized operator access.

The production association file must be served anonymously at
`https://wsurf.app/.well-known/apple-app-site-association` with HTTP 200,
`Content-Type: application/json`, valid HTTPS, and no redirect or
authentication.

Local Wrangler/browser checks and approved operational bootstrap passed.
An actual deployment using only the restricted Worker token passed on
2026-10-05, preserving the existing Custom Domain and managed DNS record.
Public anonymous HTTPS GET/HEAD checks confirm the association's HTTP 200,
JSON MIME, unchanged identity, and no redirect; the rendered site loads its
CSS and artwork. These operational checks do not replace the PR review and
successful main CI gate for recurring deployments.

## Community

- Read the [Contributing Guide](CONTRIBUTING.md) before opening a pull request.
- Follow the [Code of Conduct](CODE_OF_CONDUCT.md) across issues, reviews, and discussions.
- Use [Support](SUPPORT.md) for documentation, bug reports, feature requests, and questions.
- Report security issues privately via [Security](SECURITY.md).

## License and acknowledgements

WSurf is source available under the [Business Source License 1.1](LICENSE)
(BUSL-1.1). You may use, modify, and redistribute it for any purpose,
including personal and internal business use, but you may not sell it,
license it for a fee, offer it as a hosted service, or ship it, or a
derivative, as a commercial, bundled, or rebranded product. The exact terms
are the Additional Use Grant in [LICENSE](LICENSE). Each version converts to
the Apache License 2.0 four years after its first public release. For
commercial licensing, contact WSurf Agency.

WSurf is derived from Kavoye's Linen. The Linen portions remain under the
[Apache License 2.0](LICENSES/Apache-2.0.txt); files derived from Linen carry
`SPDX-License-Identifier: Apache-2.0 AND BUSL-1.1`, and files created for
WSurf carry `SPDX-License-Identifier: BUSL-1.1`. [NOTICE](NOTICE) describes
the split. Provider logos and Apple client identifiers belong to their
owners.

WSurf uses [Sparkle](https://github.com/sparkle-project/Sparkle),
[AnyLanguageModel](https://github.com/huggingface/AnyLanguageModel), and other
open source packages. Full credits and license texts are in **Settings › About**
and [Acknowledgements.json](WSurf/Support/Acknowledgements.json).
