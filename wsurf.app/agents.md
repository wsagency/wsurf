# WSurf — Agent Integration Guide

This guide explains how AI agents, MCP clients, and developer tools interact with **WSurf** (`https://wsurf.app`) — both over public read-only web APIs (no authentication required) and locally on macOS via WSurf's paired stdio MCP v2 server.

## 1. Ask WSurf (NLWeb v0.55)

Search WSurf's curated product and technical documentation at `https://wsurf.app/ask`.

### POST `/ask` (canonical NLWeb envelope)

```bash
curl -sS https://wsurf.app/ask \
  -H 'Content-Type: application/json' \
  -d '{"query":{"text":"How does WSurf MCP pairing and Blind Vault Fill work?"},"prefer":{"limit":5}}'
```

### GET `/ask` (query parameter adapter)

```bash
curl -sS --get https://wsurf.app/ask \
  --data-urlencode 'query=pricing and license' \
  --data-urlencode 'limit=3'
```

### Response shape (`200 OK`)

```json
{
  "schema_version": "0.55",
  "query": "pricing and license",
  "results": [
    {
      "url": "https://wsurf.app/pricing/",
      "name": "Pricing and Business Source License 1.1",
      "description": "WSurf is free on macOS (€0, zero billed tiers) under Business Source License 1.1 (BUSL-1.1), converting to Apache 2.0 four years after release.",
      "score": 1
    }
  ]
}
```

Missing or empty queries return HTTP `400` with a structured JSON error (`{ "error": { "code", "message", "hint" } }`).

## 2. Docs MCP Server (Streamable HTTP JSON-RPC 2.0)

- Endpoint: `https://wsurf.app/api/mcp`
- Server card: `https://wsurf.app/api/mcp/server-card` (also at `https://wsurf.app/.well-known/mcp/server-card.json`)
- Protocol versions: `2025-06-18` and `2025-03-26` (stateless Streamable HTTP, JSON-RPC 2.0 single and batch requests, read-only, no OAuth or API key required).

### Initialize

```bash
curl -sS https://wsurf.app/api/mcp \
  -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"example-agent","version":"1.0.0"}}}'
```

### List tools (`tools/list`)

```bash
curl -sS https://wsurf.app/api/mcp \
  -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":2,"method":"tools/list"}'
```

Exposed read-only tools (each declares `annotations.readOnlyHint: true`, typed `inputSchema`, and a self-contained `outputSchema`):

1. `search_wsurf_docs` — Keyword search across WSurf documentation pages (`{ "query": "...", "limit": 5 }`).
2. `get_wsurf_page` — Fetch complete Markdown content for one topic slug (`overview`, `pricing`, `engines`, `customization`, `windows`, `memory-benchmarks`, `sync-mobile`, `vault`, `mcp`, `privacy-accessibility`, `downloads`, `api`).
3. `get_wsurf_downloads` — Live macOS release metadata when published, total DMG downloads, Sparkle updates, and 30-day UTC daily series.

### Call a tool (`tools/call`)

```bash
curl -sS https://wsurf.app/api/mcp \
  -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"get_wsurf_page","arguments":{"slug":"mcp"}}}'
```

Successful tool calls return both `content: [{ "type": "text", "text": "..." }]` and `structuredContent` matching `outputSchema`. Unknown tool names return JSON-RPC error `-32602`; invalid arguments for an existing tool return a tool result with `isError: true` and recovery guidance.

## 3. REST Endpoints

### Product metadata (`GET /api/product`)

```bash
curl -sS https://wsurf.app/api/product
```

Returns JSON with product identity, owner (`WS Agency (WEB rješenja d.o.o.)`), pricing (`0` EUR, `BUSL-1.1`), platform status (`macos` 26.0+ `arm64`: `available` when a signed release is published, otherwise `source_available`; `ios` and `ipados` `coming_soon`), live `latestRelease`, verified CI performance budgets, `WCAG 2.2 AA` accessibility metadata, capabilities, and discovery URLs.

### Live download statistics (`GET /api/downloads`)

```bash
curl -sS https://wsurf.app/api/downloads
```

Returns JSON with `latest`, `totals` (`downloads`, `sparkleUpdates`), `versions`, 30-day UTC `daily` counts, and `updatedAt`.

### OpenAPI specification

Full typed schemas for every endpoint and error payload live at `https://wsurf.app/openapi.json`.

## 4. Markdown Content Negotiation on `/`

The homepage supports RFC-compliant content negotiation via `Accept` and `User-Agent`, always emitting `Vary: Accept, User-Agent`:

```bash
# Returns Content-Type: text/markdown; charset=utf-8
curl -sS -i -H 'Accept: text/markdown' https://wsurf.app/

# Returns Content-Type: text/html
curl -sS -i -H 'Accept: text/html' https://wsurf.app/

# Agent user-agent with wildcard Accept receives Markdown
curl -sS -i -A 'Claude-User/1.0' -H 'Accept: */*' https://wsurf.app/

# Agent user-agent requesting HTML receives HTML
curl -sS -i -A 'Claude-User/1.0' -H 'Accept: text/html' https://wsurf.app/
```

Unknown paths requested with `Accept: text/markdown` return HTTP `404` with a `text/markdown` body pointing to `/llms.txt`, `/sitemap.xml`, `/docs/`, and `/ask`.

## 5. Browser Agents (WebMCP)

`/`, `/docs/`, and `/mcp/` load `/webmcp.js`, which registers three read-only in-page tools via `document.modelContext.registerTool()` (with `navigator.modelContext` fallback): `search_wsurf_docs`, `get_wsurf_product`, and `get_wsurf_downloads`. The script is under 2 KB, sets `readOnlyHint: true`, uses zero cookies or storage, and no-ops silently in browsers without WebMCP.

## 6. Structured Error Model

API errors (`400`, `404`, `405`, `503`) return JSON with machine-readable code, message, and resolution hint:

```json
{
  "error": {
    "code": "missing_query",
    "message": "A non-empty query string is required.",
    "hint": "Provide ?query=... on GET /ask or {\"query\":{\"text\":\"...\"}} on POST /ask."
  }
}
```

## 7. Local macOS MCP v2 Pairing

To control live shared tabs inside the WSurf macOS application, configure your local MCP client (Claude Code, Claude Desktop, Codex, Cursor, or omp.sh):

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

- Enable **Settings › Advanced › External Connections › MCP server** and pair your client to generate a revocable 256-bit `WSURF_MCP_TOKEN`.
- Optional tool profiles: `--tools=core`, `--tools=playwright`, or `--tools=all`.
- Workflow: call `requestAccess` -> `listTabs` -> `readPage` or `readAccessibility` -> interact via `tabID`, `observationID`, and control `ref`.
- Use `requestUserLogin` for Blind Vault Fill so credentials never reach the client; users can click **Take Over** on any tab or press `⌥⌘.` (**Stop**) to revoke all connections immediately.
- Full protocol specification: https://github.com/wsagency/wsurf/blob/main/MCP.md
