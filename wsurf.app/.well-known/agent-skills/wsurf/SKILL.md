---
name: wsurf
description: Use WSurf, a source-available macOS 26+ Apple silicon browser with dual WebKit and Chromium engines, local AI privacy, and revocable MCP v2 agent-browser pairing with Blind Vault Fill and one-click Take Over. Covers both connecting coding agents to a local WSurf app via stdio MCP and querying WSurf public docs, NLWeb search, and release stats on wsurf.app.
---

# WSurf Agent Skill

WSurf (`https://wsurf.app`) is a free, source-available macOS browser built in SwiftUI for **macOS 26+ on Apple silicon** by WS Agency (`WEB rješenja d.o.o.`). WSurf's own code is licensed under **Business Source License 1.1 (BUSL-1.1)**, converting to Apache 2.0 four years after each version's first public release, while upstream Linen portions remain Apache 2.0. iOS and iPadOS editions are coming soon.

## When to use WSurf

Reach for WSurf when a user or coding agent needs:

- **Native macOS browsing with local-first privacy**: local profiles, history, on-device voice transcription, on-device page translation, tracker blocking, and zero telemetry cookies.
- **Dual-engine WebKit and Chromium verification**: switch any site or tab between WebKit (`WK`, default) and on-demand embedded Chromium (`CR` via CEF) with isolated cookies and storage, or compare a local build side by side across both engines.
- **Scoped agent-browser automation (MCP v2)**: connect Claude Code, Claude Desktop, Codex, Cursor, or omp.sh over local stdio MCP (`WSurf --mcp`) with revocable 256-bit `WSURF_MCP_TOKEN` pairing, explicit tab-and-origin grants, Blind Vault Fill (`requestUserLogin`), and instant one-click **Take Over** or `⌥⌘.` **Stop**.
- **Focused window layouts and low idle memory**: Standard sidebar, Minimal (`⇧⌘M`), Micro (`⌥⇧⌘N`), and Float on Top (`⌥⌘T`) windows, plus automatic tab sleeping and `File › Free Memory`.

## Connecting a local agent over MCP v2

WSurf exposes a local stdio MCP server with no open network port:

```json
{
  "mcpServers": {
    "wsurf": {
      "command": "/Applications/WSurf.app/Contents/MacOS/WSurf",
      "args": ["--mcp"]
    }
  }
}
```

- Enable **Settings › Advanced › External Connections › MCP server** and click **Add** beside your client to pair with a per-app 256-bit `WSURF_MCP_TOKEN` (WSurf stores only the SHA-256 hash in the data-protection Keychain).
- Select tool profiles with `--tools=core`, `--tools=playwright`, or `--tools=all` (default).
- Start a session with `requestAccess`, then `listTabs`, `readPage` / `readAccessibility`, and interact using the returned `tabID`, `observationID`, and control `ref`.
- **Scopes**:
  1. **Read Only**: read text, structure, and accessibility outline on approved tabs.
  2. **Allow Control**: click, type, scroll, and fill non-sensitive fields; asks before consequential actions; refuses passwords and cards.
  3. **Allow Development**: viewport/device emulation, console and network diagnostics, and WebKit vs Chromium comparison.
  4. **Allow Developer**: paired clients on a separate Developer profile for dev origins such as `localhost`, adding `evaluateScript` and DOM edits with secrets scrubbed.
- **Blind Vault Fill**: when `readPage` reports an anonymized `vaultHint`, call `requestUserLogin` so the user approves filling from their encrypted WSurf Vault directly into the DOM. Credentials never pass through MCP and the document becomes `credentialTainted` (blocking script read-back and network body inspection).
- **Human override**: the user can reclaim any tab with **Take Over** or revoke all window connections at once with `⌥⌘.` (**Stop**). Private windows are always outside MCP scope.

## Querying WSurf public APIs (no auth required)

All public endpoints on `https://wsurf.app` are read-only and require no API key:

- **Docs MCP (Streamable HTTP JSON-RPC 2.0)**: `POST https://wsurf.app/api/mcp` (`search_wsurf_docs`, `get_wsurf_page`, `get_wsurf_downloads`). Metadata card at `GET https://wsurf.app/api/mcp/server-card`.
- **NLWeb Search**: `GET https://wsurf.app/ask?query=<text>` or `POST https://wsurf.app/ask` with `{"query":{"text":"<text>"}}`.
- **Product Metadata**: `GET https://wsurf.app/api/product` (pricing, platforms, benchmarks, accessibility, discovery URLs, live latest release).
- **Release & Download Stats**: `GET https://wsurf.app/api/downloads` (latest published signed DMG when available, lifetime totals, 30-day UTC daily counts).
- **OpenAPI 3.1 Spec**: `GET https://wsurf.app/openapi.json`.
- **Markdown Homepage**: `GET https://wsurf.app/` with `Accept: text/markdown`.

## Key references

- Overview & index: `https://wsurf.app/llms.txt`
- Full single-file docs: `https://wsurf.app/llms-full.txt`
- Agent integration guide: `https://wsurf.app/agents.md`
- MCP protocol reference: `https://github.com/wsagency/wsurf/blob/main/MCP.md`
- Security boundaries: `https://github.com/wsagency/wsurf/blob/main/SECURITY.md`
