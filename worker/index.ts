import { DurableObject } from "cloudflare:workers";

const ORIGIN = "https://wsurf.app";
const RELEASES = "https://github.com/wsagency/wsurf/releases";
const GITHUB_API = "https://api.github.com/repos/wsagency/wsurf/releases?per_page=30";
const CSP_STATS = "default-src 'none'; script-src https://static.cloudflareinsights.com; connect-src 'self' https://cloudflareinsights.com; style-src 'self'; img-src 'self'; media-src 'self'; base-uri 'none'; form-action 'none'";
const CSP_WEBMCP = "default-src 'none'; script-src 'self' https://static.cloudflareinsights.com; connect-src 'self' https://cloudflareinsights.com; style-src 'self'; img-src 'self'; media-src 'self'; base-uri 'none'; form-action 'none'";
const DISCOVERY_LINK = '</.well-known/ard.json>; rel="ard", </llms.txt>; rel="describedby"';
const MCP_SUPPORTED_PROTOCOL_VERSIONS = ["2025-06-18", "2025-03-26"] as const;
const MCP_DEFAULT_PROTOCOL_VERSION = MCP_SUPPORTED_PROTOCOL_VERSIONS[0];
const MAX_QUERY_LENGTH = 512;
const MAX_MCP_BATCH_SIZE = 20;
const MINUTE = 60_000;
const HOUR = 60 * MINUTE;
const DAY = 24 * HOUR;
const REFRESH_INTERVAL = 5 * MINUTE;
const HISTORY_DAYS = 30;

interface Env {
  ASSETS: Fetcher;
  DOWNLOAD_STATS: DurableObjectNamespace;
}

interface Snapshot {
  tag: string;
  version: string;
  dmg_url: string;
  dmg_name: string;
  dmg_size: number;
  published_at: string;
  github_dmg_count: number;
  github_zip_count: number;
}

interface DownloadStatsData {
  latest: {
    tag: string;
    version: string;
    dmgName: string;
    dmgSize: number;
    publishedAt: string;
    downloadPath: "/download";
  } | null;
  totals: { downloads: number; sparkleUpdates: number };
  versions: { tag: string; version: string; downloads: number; sparkleUpdates: number; publishedAt: string }[];
  daily: { date: string; downloads: number }[];
  updatedAt: string | null;
}

interface GitHubAsset {
  name: string;
  browser_download_url: string;
  size: number;
  download_count: number;
}

interface GitHubRelease {
  tag_name: string;
  draft: boolean;
  prerelease: boolean;
  published_at: string;
  assets: GitHubAsset[];
}

interface KnowledgeDoc {
  slug: string;
  name: string;
  url: string;
  description: string;
  tags: string[];
  content: string;
  links: string[];
}

const BENCHMARKS = {
  sourceUrl: "https://github.com/wsagency/wsurf/blob/main/Tools/check-performance.sh",
  methodology: "XCTMetric monotonic clock (mean of 5 post-warmup samples) and physical memory (median of 5 post-warmup samples)",
  budgets: [
    { name: "First usable start page tab", maxSeconds: 0.1, maxMemoryKB: 4096 },
    { name: "500 tab activations in a crowded session", maxSeconds: 0.035, maxMemoryKB: 8192 },
    { name: "50 space switches among 300 tabs", maxSeconds: 0.212, maxMemoryKB: 4096 },
    { name: "Ten Standard/Minimal window style switches (300 tabs)", maxSeconds: 0.232, maxMemoryKB: 4457 },
    { name: "500-tab sweep archiving 50 stale tabs", maxSeconds: 0.25, maxMemoryKB: 4096 },
    { name: "500-entry command palette query", maxSeconds: 0.0018, maxMemoryKB: 4096 },
    { name: "30-entry archive search among 300 open tabs", maxSeconds: 0.00072, maxMemoryKB: 4096 },
  ],
};

const KNOWLEDGE_DOCS: KnowledgeDoc[] = [
  {
    slug: "overview",
    name: "WSurf Overview",
    url: `${ORIGIN}/`,
    description: "WSurf is a free, source-available macOS 26+ Apple silicon browser built in SwiftUI by WS Agency (WEB rješenja d.o.o.). Local by default with dual WebKit and Chromium engines, Minimal and Micro windows, sleeping tabs, opt-in iCloud Spaces, an encrypted Credential Manager, a built-in assistant, and paired MCP v2 clients.",
    tags: ["wsurf", "browser", "macos", "overview", "swiftui", "apple-silicon", "linen", "fork", "features"],
    content: `# WSurf Overview\n\nWSurf is a native macOS SwiftUI browser for macOS 26+ on Apple silicon, developed by WS Agency (WEB rješenja d.o.o.) as an independent fork of Kavoye's Linen.\n\n- **Local by default**: Profiles, history, voice transcription, and page translation stay on your Mac unless you opt in to iCloud sync or connect an external AI provider.\n- **Dual engines**: Default WebKit (WK) with on-demand embedded Chromium (CR) per site or per tab.\n- **Focused windows**: Standard sidebar, Minimal floating bar (⇧⌘M), single-tab Micro windows (⌥⇧⌘N), and Float on Top (⌥⌘T).\n- **Agent-native**: Built-in assistant plus separately paired local MCP v2 clients with Blind Vault Fill and one-click Take Over.`,
    links: [`${ORIGIN}/`, `${ORIGIN}/docs/`, `${ORIGIN}/pricing/`, "https://github.com/wsagency/wsurf"],
  },
  {
    slug: "pricing",
    name: "Pricing and Business Source License 1.1",
    url: `${ORIGIN}/pricing/`,
    description: "WSurf is free on macOS (€0, zero billed tiers) and source-available under Business Source License 1.1 (BUSL-1.1) for personal and internal business use, converting to Apache 2.0 four years after each version's first public release.",
    tags: ["pricing", "price", "cost", "free", "license", "bsl", "busl", "apache", "commercial", "tiers", "billing"],
    content: `# Pricing and License\n\nWSurf is **free on macOS** (€0) with **zero billed tiers**, no subscription, and no mandatory account.\n\n- **License**: WSurf's own code is under Business Source License 1.1 (BUSL-1.1). Personal and internal business use, modification, and non-commercial redistribution are permitted.\n- **Change license**: Each version automatically converts to Apache License 2.0 four years after its first public release.\n- **Upstream provenance**: Inherited Linen portions keep their Apache 2.0 license and attributions.\n- **Commercial licensing**: Selling, hosting as a service, or shipping a commercial/rebranded derivative requires a commercial license from WS Agency (WEB rješenja d.o.o.).`,
    links: [`${ORIGIN}/pricing/`, "https://github.com/wsagency/wsurf/blob/main/LICENSE", `${ORIGIN}/contact/`],
  },
  {
    slug: "engines",
    name: "Dual Browser Engines (WebKit and Chromium)",
    url: `${ORIGIN}/docs/#engines`,
    description: "WSurf runs WebKit (WK) by default and embeds Chromium (CR) on demand via CEF. Switch engines per tab or per site with isolated cookies and storage, or compare pages side by side in MCP Development mode.",
    tags: ["engines", "webkit", "chromium", "wk", "cr", "cef", "dual-engine", "cookies", "extensions", "comparison"],
    content: `# Dual Browser Engines (WK / CR)\n\nWSurf uses **WebKit (WK)** by default and embeds **Chromium (CR)** on demand through a vendored CefSwift package.\n\n- Click **WK** or **CR** in the address bar (or Website Settings › Browser Engine) to run a tab or save a website on Chromium.\n- Cookies, website storage, and sign-ins are strictly isolated between WebKit and Chromium and across profiles; switching reloads without replaying POST requests and resets Back/Forward history.\n- Chromium starts only when needed. Closing its last tab terminates page processes; helper processes exit when WSurf quits.\n- Chrome Web Store / Firefox Add-ons extensions and native Picture in Picture run on WebKit.\n- Paired MCP clients with **Allow Development** access can compare a local build side by side across WebKit and Chromium.`,
    links: [`${ORIGIN}/docs/`, `${ORIGIN}/mcp/`, "https://github.com/wsagency/wsurf/blob/main/ARCHITECTURE.md"],
  },
  {
    slug: "customization",
    name: "Themes, Sidebar Typography and Dock Icons",
    url: `${ORIGIN}/design-system/`,
    description: "Eight built-in light and dark themes (WSurf, Standard, Calm, Catppuccin, Gruvbox, Rosé Pine, Nord, Dracula), Plain or Glass material, live brightness and border controls, custom sidebar fonts, and machined metal or flat Tandem Dock icons.",
    tags: ["customization", "themes", "appearance", "glass", "plain", "dock", "icons", "sidebar", "font", "typography", "catppuccin", "nord", "dracula", "gruvbox"],
    content: `# Customization, Themes and Dock Icons\n\nWSurf separates System/Light/Dark appearance from eight built-in light and dark themes: **WSurf, Standard, Calm, Catppuccin, Gruvbox, Rosé Pine, Nord, and Dracula**.\n\n- Each theme stores **Plain or Glass** material, transparency, separate light/dark brightness, and independent control-icon and URL text colors/opacity.\n- Editing a built-in theme saves a custom copy you can rename, duplicate, or reset; unreadable contrast is adjusted at drawing time, and Reduce Transparency or Increase Contrast switches to solid stand-ins.\n- **Sidebar**: customize installed font family, size, weight, row spacing, and folder tint.\n- **Dock icons**: Anodized machined metal is default; switch any time between Anodized, Steel, Copper machined metal finishes, flat Tandem tiles (Light, Dark, Mono), or macOS system styling.`,
    links: [`${ORIGIN}/design-system/`, `${ORIGIN}/#make-it-yours`],
  },
  {
    slug: "windows",
    name: "Window Modes: Standard, Minimal, Micro and Float on Top",
    url: `${ORIGIN}/#features`,
    description: "Choose how much browser chrome you see: Standard sidebar, Minimal floating bar (⇧⌘M), single-tab Micro window (⌥⇧⌘N), and Float on Top (⌥⌘T). Move live tabs between windows without reloading.",
    tags: ["windows", "minimal", "micro", "float", "sidebar", "tabs", "folders", "favorites", "pins", "split-view", "shortcuts"],
    content: `# Window Modes\n\n- **Standard window**: Full sidebar with tabs, folders, Favorites, pinned tabs and folders, and split view. Live tabs transfer between windows of the same profile without reloading.\n- **Minimal window (⇧⌘M)**: Hides sidebar and toolbar behind a single floating bar at the top or bottom; auto-hide while reading, detach anywhere, or restore the sidebar.\n- **Micro window (⌥⇧⌘N)**: Moves one live tab into a compact chromeless window without reloading. Hover the top edge for controls; the address remains visible during sign-in prompts.\n- **Float on Top (⌥⌘T)**: Keeps a Micro window above other apps, across desktops, and over full-screen spaces.\n- **Fast navigation**: Command palette (⌘K), address bar, and Start Page support site search via \`Tab\`; hold \`Shift\` over links for a summary or Shift-click to peek.`,
    links: [`${ORIGIN}/#features`, `${ORIGIN}/docs/`],
  },
  {
    slug: "memory-benchmarks",
    name: "Quiet Memory and Verified CI Performance Benchmarks",
    url: `${ORIGIN}/#benchmarks`,
    description: "Sleep inactive tabs and Free Memory unload idle pages across WebKit and Chromium while protecting active tabs, Favorites, media, calls, downloads, forms, and MCP tabs. Verified CI budgets in Tools/check-performance.sh.",
    tags: ["memory", "benchmarks", "performance", "speed", "sleep", "free-memory", "ram", "unload", "budgets", "ci"],
    content: `# Quiet Memory and Performance Benchmarks\n\nWSurf keeps memory quiet via **Sleep inactive tabs** and **File › Free Memory** across both WebKit and Chromium, while keeping active tabs, split panes, Favorites, media/PiP, camera/mic/screen-share, downloads, unsaved forms, private tabs, and active AI/MCP tabs awake.\n\n### Verified CI budgets (\`Tools/check-performance.sh\`)\n- **First usable start page tab**: ≤ 0.100 s, ≤ 4,096 kB\n- **500 tab activations (crowded session)**: ≤ 0.035 s, ≤ 8,192 kB\n- **50 space switches among 300 tabs**: ≤ 0.212 s (Pro baseline 0.10585 s), ≤ 4,096 kB\n- **Ten Standard/Minimal style switches (300 tabs)**: ≤ 0.232 s (gate mean ~0.115 s), ≤ 4,457 kB\n- **500-tab stale sweep (50 archived)**: ≤ 0.250 s (Pro baseline 0.12355 s), ≤ 4,096 kB\n- **500-entry command palette query**: ≤ 0.0018 s, ≤ 4,096 kB\n- **30-entry archive search among 300 open tabs**: ≤ 0.00072 s (Pro baseline 0.36 ms), ≤ 4,096 kB`,
    links: [`${ORIGIN}/#memory`, "https://github.com/wsagency/wsurf/blob/main/Tools/check-performance.sh", `${ORIGIN}/api/product`],
  },
  {
    slug: "sync-mobile",
    name: "Opt-in iCloud Spaces and Mobile Status",
    url: `${ORIGIN}/#sync`,
    description: "Browsing stays local by default; opt in to iCloud Shared Spaces to sync tab opens, moves, closes, pins, Favorites, and selected encrypted vaults between Macs. iOS and iPadOS editions are coming soon.",
    tags: ["icloud", "sync", "spaces", "shared-spaces", "mobile", "ios", "ipados", "iphone", "ipad", "platforms"],
    content: `# Opt-in iCloud Spaces and Mobile Status\n\n- **Local by default**: Nothing syncs to iCloud unless you explicitly enable it.\n- **Shared Spaces**: Publish a Space (such as Work) on one Mac and join it on another so tab opens, moves, and closes stay synchronized while each Mac retains its own active tab and local Spaces.\n- **Shared pins and vaults**: Linked profiles share pins, Favorites, and pinned folders, and can opt in to sync selected encrypted vaults.\n- **Mobile status**: WSurf targets **macOS 26.0+ on Apple silicon** (build from source today, or install the signed DMG from \`/download\` when a public release is published). **iOS and iPadOS** apps are **coming soon**.`,
    links: [`${ORIGIN}/#sync`, `${ORIGIN}/api/product`, `${ORIGIN}/downloads/`],
  },
  {
    slug: "vault",
    name: "Encrypted Credential Manager and Passkeys",
    url: `${ORIGIN}/docs/#vault`,
    description: "Per-profile encrypted Credential Manager unlocked by passkey for passwords, ES256 passkeys, TOTP codes, payment cards, contacts, and encrypted file attachments. No recovery key or Keychain fallback, and never exposed to MCP.",
    tags: ["vault", "passwords", "passkeys", "credentials", "totp", "autofill", "cards", "encryption", "touchid", "security"],
    content: `# Encrypted Credential Manager\n\nWSurf's built-in Credential Manager keeps passwords, ES256 passkeys, one-time codes, payment cards (requiring Touch ID or Mac password), contacts, and encrypted file attachments (\`Credentials.blobs\`) in an encrypted per-profile store (\`Credentials.store\`).\n\n- Up to 16 active vaults per profile, each with its own key, passkey unlock, and linked Trash (up to 1,000 accounts and 4 MB live data per vault).\n- Version history alongside the editor, duplicate grouping/merging, and 5-step undo.\n- No recovery key, master password, or Keychain fallback: losing every unlock passkey permanently loses access to that vault.\n- Unavailable in private browsing; leaving a profile locks all its windows. Neither the assistant nor any MCP client can read vault secrets or files.`,
    links: [`${ORIGIN}/docs/`, "https://github.com/wsagency/wsurf/blob/main/SECURITY.md", `${ORIGIN}/mcp/`],
  },
  {
    slug: "mcp",
    name: "Built-in Assistant and MCP v2 Pairing",
    url: `${ORIGIN}/mcp/`,
    description: "Connect Claude Code, Claude Desktop, Codex, Cursor, or omp.sh over local stdio MCP (WSurf --mcp) with revocable 256-bit tokens, four access scopes, Blind Vault Fill via requestUserLogin, and one-click Take Over or ⌥⌘. Stop.",
    tags: ["mcp", "assistant", "ai", "agent", "pairing", "claude", "codex", "cursor", "omp", "scopes", "take-over", "blind-vault-fill", "ollama", "apple-intelligence"],
    content: `# Built-in Assistant and MCP v2 Pairing\n\n### Built-in assistant\nAsk in the address bar or hold \`⌥Space\` for on-device voice. Run locally with **Apple Intelligence**, **Ollama**, or **LM Studio**, or configure OpenAI, Anthropic, Gemini, DeepSeek, Groq, Mistral, OpenRouter, or xAI API keys stored in macOS Keychain.\n\n### Local stdio MCP v2 (\`WSurf --mcp\`)\nPair **Claude Code, Claude Desktop, Codex, Cursor, or omp.sh** with zero network listeners:\n- Per-app 256-bit \`WSURF_MCP_TOKEN\` (only SHA-256 hash stored in data-protection Keychain), individually revocable.\n- Tool profiles: \`--tools=core\`, \`--tools=playwright\`, or \`--tools=all\`.\n- **Four scopes**: **Read Only**, **Allow Control**, **Allow Development** (viewport/console/network + WK/CR comparison), and **Allow Developer** (paired Developer profile on dev origins such as \`localhost\`).\n- **Blind Vault Fill**: \`requestUserLogin\` lets the user approve filling a saved vault credential directly into the DOM without passing secrets over MCP, marking the document \`credentialTainted\`.\n- **Take Over & Stop**: Reclaim any tab in one click or press \`⌥⌘.\` to revoke all window connections. Private windows are never shared.`,
    links: [`${ORIGIN}/mcp/`, "https://github.com/wsagency/wsurf/blob/main/MCP.md", `${ORIGIN}/api/mcp/server-card`],
  },
  {
    slug: "privacy-accessibility",
    name: "Privacy, Security and WCAG 2.2 AA Accessibility",
    url: `${ORIGIN}/privacy/`,
    description: "No website cookies or ad tracking; cookie-free Cloudflare Web Analytics and Workers Observability for site traffic, zero-IP download counter, zero-telemetry macOS app, WCAG 2.2 AA accessibility, and private vulnerability reporting.",
    tags: ["privacy", "security", "accessibility", "wcag", "a11y", "cookies", "tracking", "voiceover", "contrast", "vulnerability", "about", "contact", "owner"],
    content: `# Privacy, Security and Accessibility\n\n- **Website privacy**: \`wsurf.app\` sets no cookies and uses no advertising or cross-site tracking. It uses Cloudflare Workers Observability (logs and sampled traces) and cookie-free Cloudflare Web Analytics for site traffic and performance, while the public download counter stores no IP addresses or user-agent strings.\n- **On-device browser privacy**: Voice transcription and page translation run on your Mac; third-party trackers are blocked by default; API keys stay in macOS Keychain.\n- **Accessibility**: \`wsurf.app\` targets **WCAG 2.2 AA** conformance with semantic landmarks, keyboard navigation, skip links, reduced-motion defaults, and high-contrast support. WSurf honors Reduce Transparency and Increase Contrast natively.\n- **Security reporting**: Report vulnerabilities privately via GitHub Security Advisories (\`SECURITY.md\`); acknowledgment within one week.\n- **Publisher**: WS Agency (WEB rješenja d.o.o.) — see \`/about/\` and \`/contact/\`.`,
    links: [`${ORIGIN}/privacy/`, `${ORIGIN}/accessibility/`, `${ORIGIN}/about/`, `${ORIGIN}/contact/`, "https://github.com/wsagency/wsurf/blob/main/SECURITY.md"],
  },
  {
    slug: "downloads",
    name: "Downloads, Releases and Building from Source",
    url: `${ORIGIN}/downloads/`,
    description: "Build WSurf from source with Xcode 27.0+ or download the signed and notarized macOS 26+ Apple silicon DMG from /download when published, and inspect privacy-preserving 30-day UTC download statistics at /downloads/ and /api/downloads.",
    tags: ["downloads", "download", "dmg", "install", "release", "sparkle", "stats", "build", "xcode", "github"],
    content: `# Downloads and Building from Source\n\n- **Install**: Requires **macOS 26.0 or later** on **Apple silicon**. Build from source today; when a public signed release is published, \`GET https://wsurf.app/download\` redirects (HTTP 302) to the latest signed, notarized DMG on GitHub Releases (otherwise redirects to GitHub Releases).\n- **Public stats**: \`https://wsurf.app/downloads/\` and \`GET https://wsurf.app/api/downloads\` publish aggregate DMG download totals, Sparkle update counts, and 30-day UTC daily totals without storing cookies, IP addresses, or user-agent strings.\n- **Build from source**: Clone \`https://github.com/wsagency/wsurf.git\`, open \`WSurf.xcodeproj\` in Xcode 27.0+ with the Metal toolchain, select the \`WSurf\` target, set your signing team, and run.`,
    links: [`${ORIGIN}/downloads/`, `${ORIGIN}/download`, `${ORIGIN}/api/downloads`, RELEASES],
  },
  {
    slug: "api",
    name: "Public APIs, Docs MCP and Agentic Discovery",
    url: `${ORIGIN}/docs/`,
    description: "Unauthenticated read-only APIs on wsurf.app: GET /api/product, GET /api/downloads, GET/POST /ask (NLWeb v0.55), POST /api/mcp (Streamable HTTP Docs MCP), /openapi.json, /llms.txt, ARD/AI Catalog manifests, and WebMCP.",
    tags: ["api", "openapi", "nlweb", "ask", "rest", "json-rpc", "ard", "ai-catalog", "webmcp", "llms", "discovery", "docs", "endpoints"],
    content: `# Public APIs and Agentic Discovery\n\nAll public endpoints on \`https://wsurf.app\` are read-only and require no authentication:\n\n- \`GET /api/product\` — Product specs, pricing, platforms, CI performance budgets, accessibility, and live latest release.\n- \`GET /api/downloads\` — Live macOS release metadata when published, lifetime totals, Sparkle updates, and 30-day UTC daily series.\n- \`GET /ask?query=...\` & \`POST /ask\` — NLWeb v0.55 search over WSurf documentation.\n- \`POST /api/mcp\` & \`GET /api/mcp/server-card\` — Streamable HTTP JSON-RPC 2.0 Docs MCP server (\`search_wsurf_docs\`, \`get_wsurf_page\`, \`get_wsurf_downloads\`).\n- \`GET /openapi.json\` — Complete OpenAPI 3.1.0 specification.\n- \`GET /\` with \`Accept: text/markdown\` — Negotiated Markdown homepage with \`Vary: Accept, User-Agent\`.\n- Discovery files: \`/.well-known/ard.json\`, \`/.well-known/ai-catalog.json\`, \`/.well-known/agent-skills/index.json\`, \`/.well-known/mcp/server-card.json\`, \`/llms.txt\`, \`/llms-full.txt\`, \`/agents.md\`, \`/webmcp.js\`.`,
    links: [`${ORIGIN}/docs/`, `${ORIGIN}/openapi.json`, `${ORIGIN}/llms.txt`, `${ORIGIN}/agents.md`, `${ORIGIN}/.well-known/ard.json`],
  },
];

const MCP_TOOLS = [
  {
    name: "search_wsurf_docs",
    description: "Search WSurf documentation by keyword to find relevant pages on features, pricing, dual WebKit and Chromium engines, MCP v2 pairing, benchmarks, and privacy. Use this first when you do not know which page slug to read.",
    annotations: {
      readOnlyHint: true,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    },
    inputSchema: {
      type: "object",
      properties: {
        query: {
          type: "string",
          maxLength: MAX_QUERY_LENGTH,
          description: "Keywords or question about WSurf (for example: pricing, mcp pairing, benchmarks, chromium, vault).",
        },
        limit: {
          type: "integer",
          description: "Maximum number of matching pages to return (1 to 10, default 5).",
          minimum: 1,
          maximum: 10,
        },
      },
      required: ["query"],
      additionalProperties: false,
    },
    outputSchema: {
      type: "object",
      properties: {
        query: { type: "string" },
        totalMatches: { type: "integer" },
        results: {
          type: "array",
          items: {
            type: "object",
            properties: {
              slug: { type: "string" },
              name: { type: "string" },
              url: { type: "string" },
              description: { type: "string" },
              score: { type: "number" },
            },
            required: ["slug", "name", "url", "description", "score"],
            additionalProperties: false,
          },
        },
      },
      required: ["query", "totalMatches", "results"],
      additionalProperties: false,
    },
  },
  {
    name: "get_wsurf_page",
    description: "Fetch the complete Markdown documentation for one specific WSurf topic page by slug (overview, pricing, engines, customization, windows, memory-benchmarks, sync-mobile, vault, mcp, privacy-accessibility, downloads, or api). Use after search_wsurf_docs when you need full details.",
    annotations: {
      readOnlyHint: true,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    },
    inputSchema: {
      type: "object",
      properties: {
        slug: {
          type: "string",
          description: "Topic slug to fetch (overview, pricing, engines, customization, windows, memory-benchmarks, sync-mobile, vault, mcp, privacy-accessibility, downloads, or api).",
        },
      },
      required: ["slug"],
      additionalProperties: false,
    },
    outputSchema: {
      type: "object",
      properties: {
        slug: { type: "string" },
        name: { type: "string" },
        url: { type: "string" },
        description: { type: "string" },
        content: { type: "string" },
        links: {
          type: "array",
          items: { type: "string" },
        },
      },
      required: ["slug", "name", "url", "description", "content", "links"],
      additionalProperties: false,
    },
  },
  {
    name: "get_wsurf_downloads",
    description: "Retrieve live public macOS release metadata and privacy-preserving download statistics for WSurf, including the latest published signed DMG tag when available, total DMG downloads, Sparkle updates, and 30-day UTC daily totals. Use when asked about current release versions or adoption.",
    annotations: {
      readOnlyHint: true,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    },
    inputSchema: {
      type: "object",
      properties: {},
      additionalProperties: false,
    },
    outputSchema: {
      type: "object",
      properties: {
        available: { type: "boolean" },
        latest: {
          type: ["object", "null"],
          properties: {
            tag: { type: "string" },
            version: { type: "string" },
            dmgName: { type: "string" },
            dmgSize: { type: "integer" },
            publishedAt: { type: "string" },
            downloadPath: { type: "string" },
          },
          required: ["tag", "version", "dmgName", "dmgSize", "publishedAt", "downloadPath"],
          additionalProperties: false,
        },
        totals: {
          type: ["object", "null"],
          properties: {
            downloads: { type: "integer" },
            sparkleUpdates: { type: "integer" },
          },
          required: ["downloads", "sparkleUpdates"],
          additionalProperties: false,
        },
        versions: {
          type: "array",
          items: {
            type: "object",
            properties: {
              tag: { type: "string" },
              version: { type: "string" },
              downloads: { type: "integer" },
              sparkleUpdates: { type: "integer" },
              publishedAt: { type: "string" },
            },
            required: ["tag", "version", "downloads", "sparkleUpdates", "publishedAt"],
            additionalProperties: false,
          },
        },
        daily: {
          type: "array",
          items: {
            type: "object",
            properties: {
              date: { type: "string" },
              downloads: { type: "integer" },
            },
            required: ["date", "downloads"],
            additionalProperties: false,
          },
        },
        updatedAt: { type: ["string", "null"] },
      },
      required: ["available", "latest", "totals", "versions", "daily", "updatedAt"],
      additionalProperties: false,
    },
  },
];

const MCP_SERVER_CARD = {
  $schema: "https://static.modelcontextprotocol.io/schemas/v1/server-card.schema.json",
  name: "app.wsurf/docs",
  title: "WSurf Docs MCP",
  version: "1.0.0",
  description: "Search and read WSurf's public documentation, product specifications, MCP v2 pairing guides, and live macOS release download statistics. Read-only.",
  websiteUrl: `${ORIGIN}/mcp/`,
  icons: [
    {
      src: `${ORIGIN}/apple-touch-icon.png`,
      mimeType: "image/png",
    },
  ],
  endpoint: `${ORIGIN}/api/mcp`,
  url: `${ORIGIN}/api/mcp`,
  transport: {
    type: "streamable-http",
    url: `${ORIGIN}/api/mcp`,
  },
  remotes: [
    {
      type: "streamable-http",
      url: `${ORIGIN}/api/mcp`,
      supportedProtocolVersions: [...MCP_SUPPORTED_PROTOCOL_VERSIONS],
    },
  ],
  kind: "docs",
  _meta: {
    "ai.ora/kind": "docs",
  },
  tools: MCP_TOOLS,
};

function readSnapshots(releases: GitHubRelease[]): Snapshot[] {
  return releases.flatMap((release) => {
    const tag = release.tag_name;
    if (release.draft !== false || !tag) return [];
    if (!Array.isArray(release.assets) || !Number.isFinite(Date.parse(release.published_at))) return [];

    const dmgs = release.assets.filter((asset) => asset.name.endsWith(".dmg"));
    // The stable release workflow signs and notarizes the disk image before GitHub publication.
    const stable = release.prerelease === false && tag.toLowerCase() !== "tip";
    const dmg = stable ? dmgs.find((asset) => {
      const url = URL.parse(asset.browser_download_url);
      if (!url || url.origin !== "https://github.com" || url.username || url.password || url.search || url.hash) return false;
      try {
        return decodeURIComponent(url.pathname) === `/wsagency/wsurf/releases/download/${tag}/${asset.name}`;
      } catch {
        return false;
      }
    }) : undefined;
    const zips = release.assets.filter((asset) => asset.name.endsWith(".zip"));
    if (!dmgs.length && !zips.length) return [];

    return [{
      tag,
      version: tag.replace(/^v(?=\d)/, ""),
      dmg_url: dmg?.browser_download_url ?? "",
      dmg_name: dmg?.name ?? "",
      dmg_size: dmg?.size ?? 0,
      published_at: new Date(release.published_at).toISOString(),
      github_dmg_count: sumDownloads(dmgs),
      github_zip_count: sumDownloads(zips),
    }];
  }).sort((a, b) => b.published_at.localeCompare(a.published_at));
}

function sumDownloads(assets: GitHubAsset[]): number {
  return assets.reduce((sum, asset) => {
    if (!Number.isSafeInteger(asset.download_count) || asset.download_count < 0) return sum;
    return sum + asset.download_count;
  }, 0);
}

function utcDay(time: number): string {
  return new Date(time).toISOString().slice(0, 10);
}

function hourStart(time: number): number {
  return Math.floor(time / HOUR) * HOUR;
}

export class DownloadStats extends DurableObject<Env> {
  private readonly sql: SqlStorage;
  private refresh: Promise<void> | undefined;

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    this.sql = ctx.storage.sql;
    this.sql.exec(`
      CREATE TABLE IF NOT EXISTS daily_stats (
        day TEXT NOT NULL, version TEXT NOT NULL,
        direct_count INTEGER NOT NULL DEFAULT 0, github_delta INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (day, version)
      );
      CREATE TABLE IF NOT EXISTS release_snapshots (
        tag TEXT PRIMARY KEY, version TEXT NOT NULL, dmg_url TEXT NOT NULL, dmg_name TEXT NOT NULL,
        dmg_size INTEGER NOT NULL, published_at TEXT NOT NULL,
        github_dmg_count INTEGER NOT NULL DEFAULT 0, github_zip_count INTEGER NOT NULL DEFAULT 0,
        updated_at INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
      CREATE TABLE IF NOT EXISTS unreconciled_direct (
        tag TEXT NOT NULL, hour INTEGER NOT NULL, count INTEGER NOT NULL,
        PRIMARY KEY (tag, hour)
      );
    `);
  }

  private meta(key: string): string | undefined {
    return this.sql.exec<{ value: string }>("SELECT value FROM meta WHERE key = ?", key).toArray()[0]?.value;
  }

  private setMeta(key: string, value: string | number) {
    this.sql.exec("INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?)", key, String(value));
  }

  private addDaily(day: string, version: string, direct: number, github: number) {
    this.sql.exec(`
      INSERT INTO daily_stats (day, version, direct_count, github_delta) VALUES (?, ?, ?, ?)
      ON CONFLICT (day, version) DO UPDATE SET
        direct_count = direct_count + excluded.direct_count,
        github_delta = github_delta + excluded.github_delta
    `, day, version, direct, github);
  }

  private recordDirect(release: Snapshot, now: number) {
    this.ctx.storage.transactionSync(() => {
      this.addDaily(utcDay(now), release.version, 1, 0);
      this.sql.exec(`
        INSERT INTO unreconciled_direct (tag, hour, count) VALUES (?, ?, 1)
        ON CONFLICT (tag, hour) DO UPDATE SET count = count + 1
      `, release.tag, hourStart(now));
      this.setMeta(`accounted:${release.tag}`, Number(this.meta(`accounted:${release.tag}`) ?? 0) + 1);
    });
  }

  private reconcile(tag: string, delta: number): number {
    const pending = this.sql.exec<{ hour: number; count: number }>(`
      SELECT hour, count FROM unreconciled_direct WHERE tag = ? ORDER BY hour
    `, tag).toArray();
    let extra = delta;
    for (const { hour, count } of pending) {
      if (extra === 0) break;
      const matched = Math.min(count, extra);
      if (matched === count) {
        this.sql.exec("DELETE FROM unreconciled_direct WHERE tag = ? AND hour = ?", tag, hour);
      } else {
        this.sql.exec("UPDATE unreconciled_direct SET count = count - ? WHERE tag = ? AND hour = ?", matched, tag, hour);
      }
      extra -= matched;
    }
    return extra;
  }

  private async syncGitHubReleases() {
    this.setMeta("last_github_attempt_ms", Date.now());
    let releases: Snapshot[];
    try {
      const response = await fetch(GITHUB_API, {
        headers: { "User-Agent": "wsurf-site-worker", Accept: "application/vnd.github+json" },
        redirect: "error",
        signal: AbortSignal.timeout(4_000),
      });
      if (!response.ok) return;
      const body: unknown = await response.json();
      if (!Array.isArray(body)) return;
      releases = readSnapshots(body);
    } catch {
      return;
    }

    const now = Date.now();
    const day = utcDay(now);
    this.ctx.storage.transactionSync(() => {
      // Keep redirects eligible for matching across syncs and UTC midnight for up to 24 hours.
      // An abandoned redirect must not absorb new GitHub downloads indefinitely.
      this.sql.exec("DELETE FROM unreconciled_direct WHERE hour <= ?", hourStart(now) - DAY);
      for (const release of releases) {
        const { tag, version, github_dmg_count: count } = release;
        const highWaterKey = `github_high_water:${tag}`;
        const accountedKey = `accounted:${tag}`;
        const previous = this.meta(highWaterKey);
        // Existing lifetime counts have no daily timestamps. A release published today
        // is the exception: all its first sample's downloads happened today.
        const baseline = previous === undefined && utcDay(Date.parse(release.published_at)) !== day ? count : 0;
        const highWater = Number(previous ?? baseline);
        // Keep the high-water mark if an asset's counter falls, so a rebound cannot count twice.
        const delta = Math.max(0, count - highWater);
        const extra = this.reconcile(tag, delta);
        if (extra > 0) this.addDaily(day, version, 0, extra);
        this.setMeta(highWaterKey, Math.max(highWater, count));
        this.setMeta(accountedKey, Number(this.meta(accountedKey) ?? baseline) + extra);
        this.sql.exec(`
          INSERT OR REPLACE INTO release_snapshots
            (tag, version, dmg_url, dmg_name, dmg_size, published_at, github_dmg_count, github_zip_count, updated_at)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
        `, tag, version, release.dmg_url, release.dmg_name, release.dmg_size, release.published_at,
        count, release.github_zip_count, now);
      }
      const downloadable = releases.filter((release) => release.dmg_url);
      this.setMeta("latest_tag", downloadable[0]?.tag ?? "");
      this.setMeta("active_tags", JSON.stringify(downloadable.map(({ tag }) => tag)));
      this.setMeta("last_github_sync_ms", now);
    });
  }

  private async refreshIfNeeded(force: boolean) {
    if (this.refresh) return this.refresh;
    const attempted = this.meta("last_github_attempt_ms");
    if (!force && attempted !== undefined && Date.now() - Number(attempted) < REFRESH_INTERVAL) return;
    this.refresh = this.syncGitHubReleases().finally(() => { this.refresh = undefined; });
    return this.refresh;
  }

  private snapshot(tag: string): Snapshot | undefined {
    return this.sql.exec<Snapshot & Record<string, SqlStorageValue>>(
      "SELECT * FROM release_snapshots WHERE tag = ?", tag,
    ).toArray()[0];
  }

  private stats(now: number): DownloadStatsData {
    const latest = this.snapshot(this.meta("latest_tag") ?? "");
    const releases = this.sql.exec<Snapshot & { accounted: number } & Record<string, SqlStorageValue>>(`
      SELECT release_snapshots.*, CAST(meta.value AS INTEGER) AS accounted
      FROM release_snapshots JOIN meta ON meta.key = 'accounted:' || tag
      ORDER BY published_at DESC, tag DESC
    `).toArray();
    const first = now - (HISTORY_DAYS - 1) * DAY;
    const counts = new Map(this.sql.exec<{ day: string; downloads: number }>(`
      SELECT day, SUM(direct_count + github_delta) AS downloads
      FROM daily_stats WHERE day BETWEEN ? AND ? GROUP BY day
    `, utcDay(first), utcDay(now)).toArray().map(({ day, downloads }) => [day, downloads]));
    const updated = this.meta("last_github_sync_ms");

    return {
      latest: latest ? {
        tag: latest.tag, version: latest.version, dmgName: latest.dmg_name, dmgSize: latest.dmg_size,
        publishedAt: latest.published_at, downloadPath: "/download",
      } : null,
      totals: {
        // Accounted lifetime = historical baseline + direct + unmatched GitHub.
        // A matched GitHub increment only consumes pending redirects. Taking the
        // larger lifetime total includes the baseline without adding overlapping counts.
        downloads: Math.max(
          releases.reduce((sum, release) => sum + release.github_dmg_count, 0),
          releases.reduce((sum, release) => sum + release.accounted, 0),
        ),
        sparkleUpdates: releases.reduce((sum, release) => sum + release.github_zip_count, 0),
      },
      versions: releases.map((release) => ({
        tag: release.tag, version: release.version, downloads: release.accounted,
        sparkleUpdates: release.github_zip_count, publishedAt: release.published_at,
      })),
      daily: Array.from({ length: HISTORY_DAYS }, (_, index) => {
        const date = utcDay(first + index * DAY);
        return { date, downloads: counts.get(date) ?? 0 };
      }),
      updatedAt: updated === undefined ? null : new Date(Number(updated)).toISOString(),
    };
  }

  async fetch(request: Request): Promise<Response> {
    const url = new URL(request.url);
    await this.refreshIfNeeded(url.pathname === "/sync");
    if (url.pathname === "/sync") return new Response(null, { status: 204 });
    if (url.pathname === "/download") {
      const specific = url.searchParams.get("tag");
      const tag = specific ?? this.meta("latest_tag") ?? "";
      const active: string[] = JSON.parse(this.meta("active_tags") ?? "[]");
      const release = active.includes(tag) ? this.snapshot(tag) : undefined;
      if (release && request.method === "POST") this.recordDirect(release, Date.now());
      return Response.json({ location: release?.dmg_url ?? RELEASES });
    }
    return Response.json(this.stats(Date.now()));
  }
}

function mayCount(request: Request): boolean {
  const purpose = `${request.headers.get("Sec-Purpose") ?? ""} ${request.headers.get("Purpose") ?? ""}`;
  const agent = request.headers.get("User-Agent") ?? "";
  return request.method === "GET" && !/prefetch|prerender/i.test(purpose) &&
    !/bot|crawler|spider|curl|wget|headless|preview|facebookexternalhit/i.test(agent);
}

function redirect(location: string): Response {
  return new Response(null, {
    status: 302,
    headers: {
      Location: location, "Cache-Control": "no-store",
      "X-Robots-Tag": "noindex", "Referrer-Policy": "no-referrer",
    },
  });
}

function formatNumber(count: number): string {
  return new Intl.NumberFormat("en-US").format(count);
}

function escapeHTML(value: string): string {
  return value.replace(/[&<>"']/g, (character) => ({
    "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;",
  })[character]!);
}

function jsonResponse(body: unknown, status = 200, cacheControl = "public, max-age=60", extraHeaders?: Record<string, string>): Response {
  return Response.json(body, {
    status,
    headers: {
      "Content-Type": "application/json; charset=utf-8",
      "Cache-Control": cacheControl,
      "X-Content-Type-Options": "nosniff",
      "Access-Control-Allow-Origin": "*",
      ...extraHeaders,
    },
  });
}

function jsonError(
  status: number,
  code: string,
  message: string,
  hint: string,
  extraHeaders?: Record<string, string>,
): Response {
  return jsonResponse({ error: { code, message, hint } }, status, "no-store", extraHeaders);
}

function corsPreflight(allowMethods: string, allowHeaders = "Content-Type, Accept"): Response {
  return new Response(null, {
    status: 204,
    headers: {
      "Access-Control-Allow-Origin": "*",
      "Access-Control-Allow-Methods": allowMethods,
      "Access-Control-Allow-Headers": allowHeaders,
      "Access-Control-Max-Age": "86400",
      "Cache-Control": "no-store",
    },
  });
}

function acceptQuality(accept: string, target: string): number | null {
  const parts = accept.split(",");
  let best: number | null = null;
  for (const raw of parts) {
    const [typePart, ...params] = raw.trim().toLowerCase().split(";");
    if (typePart?.trim() !== target) continue;
    let q = 1;
    for (const param of params) {
      const [k, v] = param.trim().split("=");
      if (k?.trim() === "q" && v !== undefined) {
        const parsed = Number(v.trim());
        if (Number.isFinite(parsed)) q = parsed;
      }
    }
    best = best === null ? q : Math.max(best, q);
  }
  return best;
}

function wantsMarkdown(request: Request): boolean {
  const accept = request.headers.get("Accept") ?? "";
  const mdQ = acceptQuality(accept, "text/markdown");
  const htmlQ = acceptQuality(accept, "text/html");
  if (mdQ !== null && mdQ > 0) {
    return htmlQ === null || mdQ >= htmlQ;
  }
  if (htmlQ !== null && htmlQ > 0) {
    return false;
  }
  const ua = request.headers.get("User-Agent") ?? "";
  const wildcardQ = acceptQuality(accept, "*/*");
  return wildcardQ !== null && wildcardQ > 0 && /ChatGPT-User|Claude-User|Perplexity-User/i.test(ua);
}

function pageHeaders(
  asset: Response,
  cacheControl: string,
  csp: string,
  extra?: { link?: boolean; varyAcceptUa?: boolean },
): Headers {
  const headers = new Headers(asset.headers);
  headers.delete("ETag");
  headers.delete("Last-Modified");
  headers.set("Content-Security-Policy", csp);
  headers.set("X-Content-Type-Options", "nosniff");
  headers.set("Cache-Control", cacheControl);
  if (extra?.link) headers.set("Link", DISCOVERY_LINK);
  if (extra?.varyAcceptUa) headers.set("Vary", "Accept, User-Agent");
  return headers;
}

function homepageMarkdown(data: DownloadStatsData | null): Response {
  const latest = data?.latest;
  const releaseLine = latest
    ? `- **Latest signed release**: ${latest.tag} (${formatNumber(data!.totals.downloads)} total DMG ${data!.totals.downloads === 1 ? "download" : "downloads"}) — [Download DMG](${ORIGIN}/download) · [Daily stats](${ORIGIN}/downloads/)`
    : `- **Releases**: Signed macOS builds publish to [GitHub Releases](${RELEASES}) — [Daily stats](${ORIGIN}/downloads/)`;

  const body = `---
title: WSurf — Fully private. Fully yours.
description: Source-available macOS 26+ Apple silicon browser with dual WebKit and Chromium engines, Minimal and Micro windows, sleeping tabs, opt-in iCloud Spaces, an encrypted Credential Manager, a built-in assistant, and paired MCP v2 clients.
canonical: https://wsurf.app/
last-updated: 2026-12-04
---

# WSurf — Fully private. Fully yours.

An opinionated, free, source-available browser for **macOS 26+ on Apple silicon** by WS Agency (WEB rješenja d.o.o.). Local by default under Business Source License 1.1 (\`BUSL-1.1\`), converting to Apache 2.0 four years after release. iOS and iPadOS editions are coming soon.

## Live status

${releaseLine}
- **Pricing**: Free on macOS (€0, zero billed tiers) — [Pricing](${ORIGIN}/pricing/)
- **Accessibility**: WCAG 2.2 AA commitment — [Accessibility](${ORIGIN}/accessibility/)

## Key capabilities

- **Dual browser engines (WK / CR)**: WebKit by default with on-demand embedded Chromium per site or per tab and isolated cookies/storage.
- **Window modes**: Standard sidebar, Minimal floating bar (\`⇧⌘M\`), single-tab Micro windows (\`⌥⇧⌘N\`), and Float on Top (\`⌥⌘T\`).
- **Quiet memory**: Sleep inactive tabs and \`File › Free Memory\` while keeping active tabs, Favorites, media, calls, downloads, forms, and MCP tabs awake.
- **Customization**: Eight built-in light and dark themes, Plain or Glass material, custom sidebar typography, and machined metal or flat Tandem Dock icons.
- **Opt-in iCloud Spaces**: Sync shared Spaces, pins, Favorites, and selected encrypted vaults across Macs while keeping browsing local by default.
- **Encrypted Credential Manager**: Per-profile passkey-unlocked vaults for passwords, ES256 passkeys, TOTP codes, payment cards, and encrypted files.
- **Built-in assistant & MCP v2**: Local Apple Intelligence, Ollama, LM Studio, or user-supplied API keys; local stdio MCP (\`WSurf --mcp\`) for Claude Code, Claude Desktop, Codex, Cursor, and omp.sh with revocable 256-bit tokens, four scopes, Blind Vault Fill, and one-click Take Over / \`⌥⌘.\` Stop.

## Agent & API entry points

- [llms.txt](${ORIGIN}/llms.txt) · [llms-full.txt](${ORIGIN}/llms-full.txt) · [agents.md](${ORIGIN}/agents.md)
- [Docs MCP Server](${ORIGIN}/api/mcp) ([Server Card](${ORIGIN}/api/mcp/server-card))
- [NLWeb Ask](${ORIGIN}/ask) · [Product API](${ORIGIN}/api/product) · [Downloads API](${ORIGIN}/api/downloads) · [OpenAPI 3.1](${ORIGIN}/openapi.json)
- [ARD Catalog](${ORIGIN}/.well-known/ard.json) · [AI Catalog](${ORIGIN}/.well-known/ai-catalog.json) · [Agent Skills](${ORIGIN}/.well-known/agent-skills/index.json)
- Site pages: [Docs](${ORIGIN}/docs/) · [MCP](${ORIGIN}/mcp/) · [Pricing](${ORIGIN}/pricing/) · [Downloads](${ORIGIN}/downloads/) · [About](${ORIGIN}/about/) · [Contact](${ORIGIN}/contact/) · [Privacy](${ORIGIN}/privacy/)
`;

  return new Response(body, {
    status: 200,
    headers: {
      "Content-Type": "text/markdown; charset=utf-8",
      "Vary": "Accept, User-Agent",
      "Cache-Control": "no-store",
      "X-Content-Type-Options": "nosniff",
      "Link": DISCOVERY_LINK,
    },
  });
}

function homepage(asset: Response, data: DownloadStatsData | null): Response {
  const headers = pageHeaders(asset, "no-store", CSP_WEBMCP, { link: true, varyAcceptUa: true });
  const page = new Response(asset.body, { status: asset.status, headers });
  const latest = data?.latest;
  if (!latest || !asset.ok) return page;
  const count = data.totals.downloads;
  return new HTMLRewriter()
    .on("[data-ws-download]", { element(element) {
      element.removeAttribute("hidden");
      element.setInnerContent(`Download WSurf ${latest.tag}`);
    } })
    .on("[data-ws-source]", { element(element) {
      element.setAttribute("class", "ws-button ws-button--secondary home-btn");
    } })
    .on("[data-ws-download-caption]", { element(element) {
      element.setInnerContent(
        `macOS 26+ · Apple silicon · Signed &amp; notarized · <a href="/downloads/">${formatNumber(count)} ${count === 1 ? "download" : "downloads"}</a> · <a href="/downloads/">Daily stats</a>`,
        { html: true },
      );
    } })
    .transform(page);
}

function statsPage(asset: Response, data: DownloadStatsData | null): Response {
  if (!data || !asset.ok) {
    return new Response(asset.body, { status: asset.status, headers: pageHeaders(asset, "no-store", CSP_STATS) });
  }
  const { latest, totals, daily, versions } = data;
  const max = Math.max(1, ...daily.map(({ downloads }) => downloads));
  const bars = daily.map(({ downloads }, index) => {
    const height = downloads === 0 ? 1 : Math.max(2, Math.round(112 * downloads / max));
    return `<rect class="${downloads === 0 ? "download-chart__empty" : "download-chart__bar"}" x="${index * 24 + 3}" y="${116 - height}" width="18" height="${height}"/>`;
  }).join("");
  const dailyRows = daily.map(({ date, downloads }) =>
    `<tr><th scope="row"><time datetime="${date}">${date}</time></th><td>${formatNumber(downloads)}</td></tr>`).join("");
  const versionRows = versions.map(({ tag, downloads, sparkleUpdates, publishedAt }) => {
    const day = publishedAt.slice(0, 10);
    return `<tr><th scope="row">${escapeHTML(tag)}</th><td><time datetime="${day}">${day}</time></td><td>${formatNumber(downloads)}</td><td>${formatNumber(sparkleUpdates)}</td></tr>`;
  }).join("");
  const headers = pageHeaders(asset, "public, max-age=60", CSP_STATS);
  return new HTMLRewriter()
    .on("[data-ws-total]", { element(element) { element.setInnerContent(formatNumber(totals.downloads)); } })
    .on("[data-ws-today]", { element(element) { element.setInnerContent(formatNumber(daily.at(-1)!.downloads)); } })
    .on("[data-ws-month]", { element(element) {
      element.setInnerContent(formatNumber(daily.reduce((sum, { downloads }) => sum + downloads, 0)));
    } })
    .on("[data-ws-latest]", { element(element) { if (latest) element.setInnerContent(latest.tag); } })
    .on("[data-ws-download]", { element(element) { if (latest) element.removeAttribute("hidden"); } })
    .on("[data-ws-bars]", { element(element) { element.setInnerContent(bars, { html: true }); } })
    .on("[data-ws-first-day]", { element(element) { element.setInnerContent(daily[0].date); } })
    .on("[data-ws-daily]", { element(element) { element.setInnerContent(dailyRows, { html: true }); } })
    .on("[data-ws-versions]", { element(element) { element.setInnerContent(versionRows, { html: true }); } })
    .on("[data-ws-version-table]", { element(element) { if (versions.length) element.removeAttribute("hidden"); } })
    .on("[data-ws-live]", { element(element) { element.removeAttribute("hidden"); } })
    .on("[data-ws-static]", { element(element) { element.remove(); } })
    .transform(new Response(asset.body, { status: asset.status, headers }));
}

function buildProductPayload(data: DownloadStatsData | null) {
  return {
    name: "WSurf",
    tagline: "Fully private. Fully yours.",
    description: "An opinionated, source-available macOS browser with default WebKit, on-demand embedded Chromium, Minimal and Micro windows, sleeping tabs, opt-in iCloud Spaces, an encrypted Credential Manager, a built-in assistant, and separately paired MCP v2 clients.",
    url: `${ORIGIN}/`,
    repository: "https://github.com/wsagency/wsurf",
    owner: {
      name: "WS Agency (WEB rješenja d.o.o.)",
      url: "https://ws.agency",
      aboutUrl: `${ORIGIN}/about/`,
      contactUrl: `${ORIGIN}/contact/`,
    },
    pricing: {
      model: "free",
      price: 0,
      currency: "EUR",
      billedTiers: 0,
      commercialLicenseNote: "Free for personal and internal business use under BUSL-1.1. Contact WS Agency for commercial redistribution licensing.",
      pricingUrl: `${ORIGIN}/pricing/`,
    },
    license: {
      spdx: "BUSL-1.1",
      name: "Business Source License 1.1",
      changeLicense: "Apache-2.0",
      changeDateRule: "Four years after each version's first public release",
      upstreamBase: "Linen by Kavoye (Apache-2.0)",
      licenseUrl: "https://github.com/wsagency/wsurf/blob/main/LICENSE",
    },
    platforms: {
      macos: {
        minVersion: "26.0",
        arch: "arm64",
        status: data?.latest ? "available" : "source_available",
        downloadUrl: `${ORIGIN}/download`,
      },
      ios: { status: "coming_soon" },
      ipados: { status: "coming_soon" },
    },
    latestRelease: data?.latest ? {
      tag: data.latest.tag,
      version: data.latest.version,
      dmgName: data.latest.dmgName,
      dmgSize: data.latest.dmgSize,
      publishedAt: data.latest.publishedAt,
      downloadUrl: `${ORIGIN}/download`,
      totalDownloads: data.totals.downloads,
    } : null,
    benchmarks: BENCHMARKS,
    accessibility: {
      conformance: "WCAG 2.2 AA",
      statementUrl: `${ORIGIN}/accessibility/`,
    },
    capabilities: [
      "dual-engine-webkit-chromium",
      "minimal-micro-float-windows",
      "sleeping-tabs-free-memory",
      "opt-in-icloud-spaces",
      "encrypted-credential-vault-passkeys",
      "local-ai-apple-intelligence-ollama",
      "mcp-v2-paired-agent-control",
      "blind-vault-fill-take-over",
    ],
    discovery: {
      ard: `${ORIGIN}/.well-known/ard.json`,
      aiCatalog: `${ORIGIN}/.well-known/ai-catalog.json`,
      agentSkills: `${ORIGIN}/.well-known/agent-skills/index.json`,
      mcpServerCard: `${ORIGIN}/api/mcp/server-card`,
      mcpEndpoint: `${ORIGIN}/api/mcp`,
      nlwebAsk: `${ORIGIN}/ask`,
      openapi: `${ORIGIN}/openapi.json`,
      llmsTxt: `${ORIGIN}/llms.txt`,
      llmsFullTxt: `${ORIGIN}/llms-full.txt`,
      agentsMd: `${ORIGIN}/agents.md`,
      sitemap: `${ORIGIN}/sitemap.xml`,
    },
  };
}

const STOP_WORDS = new Set([
  "a", "an", "and", "are", "as", "at", "be", "by", "can", "do", "does", "for", "from",
  "how", "i", "in", "is", "it", "me", "my", "of", "on", "or", "that", "the", "this",
  "to", "what", "when", "where", "which", "who", "with", "you", "your",
]);

function tokenize(text: string): string[] {
  return text
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, " ")
    .split(" ")
    .filter((token) => token.length >= 2 && !STOP_WORDS.has(token));
}

function searchDocs(query: string, limit = 5) {
  const clamped = Math.max(1, Math.min(12, Math.floor(limit)));
  const tokens = tokenize(query);
  const rawTokens = tokens.length ? tokens : query.toLowerCase().trim().split(/\s+/).filter(Boolean);

  const scored = KNOWLEDGE_DOCS.map((doc) => {
    const slugLower = doc.slug.toLowerCase();
    const nameLower = doc.name.toLowerCase();
    const descLower = doc.description.toLowerCase();
    const contentLower = doc.content.toLowerCase();
    const tagsLower = doc.tags.map((tag) => tag.toLowerCase());

    let points = 0;
    for (const token of rawTokens) {
      if (slugLower === token || tagsLower.includes(token)) points += 6;
      else if (tagsLower.some((tag) => tag.includes(token) || token.includes(tag))) points += 4;
      if (nameLower.includes(token)) points += 5;
      if (descLower.includes(token)) points += 3;
      if (contentLower.includes(token)) points += 2;
    }
    return { doc, points };
  }).filter((entry) => entry.points > 0);

  scored.sort((a, b) => b.points - a.points || a.doc.slug.localeCompare(b.doc.slug));
  const maxPoints = scored[0]?.points ?? 1;

  return {
    totalMatches: scored.length,
    results: scored.slice(0, clamped).map(({ doc, points }) => ({
      slug: doc.slug,
      url: doc.url,
      name: doc.name,
      description: doc.description,
      score: Math.round((points / maxPoints) * 1000) / 1000,
    })),
  };
}

async function handleAsk(request: Request): Promise<Response> {
  if (request.method === "OPTIONS") {
    return corsPreflight("GET, HEAD, POST, OPTIONS");
  }
  if (request.method !== "GET" && request.method !== "HEAD" && request.method !== "POST") {
    return jsonError(
      405,
      "method_not_allowed",
      `HTTP method ${request.method} is not supported on /ask.`,
      "Use GET /ask?query=... or POST /ask with JSON body {\"query\":{\"text\":\"...\"}}.",
      { Allow: "GET, HEAD, POST, OPTIONS" },
    );
  }

  let queryText = "";
  let limit = 5;

  if (request.method === "GET" || request.method === "HEAD") {
    const url = new URL(request.url);
    queryText = (url.searchParams.get("query") ?? url.searchParams.get("q") ?? "").trim();
    const rawLimit = url.searchParams.get("limit");
    if (rawLimit !== null) {
      const parsed = Number(rawLimit);
      if (Number.isFinite(parsed) && parsed >= 1) limit = parsed;
    }
  } else {
    let body: unknown;
    try {
      body = await request.json();
    } catch {
      return jsonError(
        400,
        "invalid_json",
        "Request body must be valid JSON.",
        "Send Content-Type: application/json with {\"query\":{\"text\":\"your question\"}}.",
      );
    }
    if (body && typeof body === "object") {
      const record = body as Record<string, unknown>;
      if (typeof record.query === "string") {
        queryText = record.query.trim();
      } else if (record.query && typeof record.query === "object") {
        const text = (record.query as Record<string, unknown>).text;
        if (typeof text === "string") queryText = text.trim();
      }
      const rawLimit =
        (record.prefer && typeof record.prefer === "object" ? (record.prefer as Record<string, unknown>).limit : undefined) ??
        record.limit;
      if (typeof rawLimit === "number" && Number.isFinite(rawLimit) && rawLimit >= 1) {
        limit = rawLimit;
      }
    }
  }

  if (!queryText) {
    return jsonError(
      400,
      "missing_query",
      "A non-empty query string is required.",
      "Provide ?query=... on GET /ask or {\"query\":{\"text\":\"...\"}} on POST /ask.",
    );
  }

  if (queryText.length > MAX_QUERY_LENGTH) {
    return jsonError(
      400,
      "query_too_long",
      `Query exceeds maximum length of ${MAX_QUERY_LENGTH} characters.`,
      `Shorten the query to ${MAX_QUERY_LENGTH} characters or fewer and retry.`,
    );
  }

  const { results } = searchDocs(queryText, limit);
  const response = jsonResponse({
    schema_version: "0.55",
    query: queryText,
    results: results.map(({ url, name, description, score }) => ({ url, name, description, score })),
  });
  if (request.method === "HEAD") {
    await response.body?.cancel();
    return new Response(null, response);
  }
  return response;
}

function rpcResultObject(id: string | number | null, result: unknown): Record<string, unknown> {
  return { jsonrpc: "2.0", id, result };
}

function rpcErrorObject(id: string | number | null, code: number, message: string): Record<string, unknown> {
  return { jsonrpc: "2.0", id, error: { code, message } };
}

function acceptedResponse(): Response {
  return new Response(null, {
    status: 202,
    headers: {
      "Cache-Control": "no-store",
      "X-Content-Type-Options": "nosniff",
      "Access-Control-Allow-Origin": "*",
    },
  });
}

async function fetchStatsData(env: Env): Promise<DownloadStatsData | null> {
  try {
    const result = await env.DOWNLOAD_STATS.getByName("global").fetch("https://stats.internal/stats");
    if (result.ok) return await result.json<DownloadStatsData>();
  } catch {
    return null;
  }
  return null;
}

async function handleMcpMessage(payload: unknown, env: Env): Promise<Record<string, unknown> | null> {
  if (!payload || typeof payload !== "object" || Array.isArray(payload)) {
    return rpcErrorObject(null, -32600, "Invalid Request: expected a JSON-RPC 2.0 request object.");
  }

  const rpc = payload as Record<string, unknown>;
  const id = (typeof rpc.id === "string" || typeof rpc.id === "number" || rpc.id === null) ? rpc.id : undefined;
  const method = typeof rpc.method === "string" ? rpc.method : "";
  if (rpc.jsonrpc !== "2.0" || !method) {
    return rpcErrorObject(id ?? null, -32600, "Invalid Request: jsonrpc must be \"2.0\" and method must be a non-empty string.");
  }

  if (method === "notifications/initialized" || id === undefined) {
    return null;
  }

  if (method === "initialize") {
    const params = (rpc.params && typeof rpc.params === "object" && !Array.isArray(rpc.params))
      ? rpc.params as Record<string, unknown>
      : null;
    const requestedVersion = typeof params?.protocolVersion === "string" ? params.protocolVersion : "";
    const protocolVersion = (MCP_SUPPORTED_PROTOCOL_VERSIONS as readonly string[]).includes(requestedVersion)
      ? requestedVersion
      : MCP_DEFAULT_PROTOCOL_VERSION;
    return rpcResultObject(id, {
      protocolVersion,
      capabilities: { tools: {} },
      serverInfo: { name: "wsurf-docs", version: "1.0.0" },
      instructions: "Read-only documentation and release statistics MCP server for WSurf, a source-available macOS browser. Start with search_wsurf_docs to find relevant topics, call get_wsurf_page with a page slug for full Markdown details, or call get_wsurf_downloads for live macOS release status and download totals.",
    });
  }

  if (method === "ping") {
    return rpcResultObject(id, {});
  }

  if (method === "tools/list") {
    return rpcResultObject(id, { tools: MCP_TOOLS });
  }

  if (method === "tools/call") {
    const params = (rpc.params && typeof rpc.params === "object" && !Array.isArray(rpc.params))
      ? rpc.params as Record<string, unknown>
      : null;
    const name = typeof params?.name === "string" ? params.name : "";
    const args = (params?.arguments && typeof params.arguments === "object" && !Array.isArray(params.arguments))
      ? params.arguments as Record<string, unknown>
      : {};

    if (!name || !MCP_TOOLS.some((tool) => tool.name === name)) {
      return rpcErrorObject(
        id,
        -32602,
        `Unknown tool "${name}". Available tools: search_wsurf_docs, get_wsurf_page, get_wsurf_downloads.`,
      );
    }

    if (name === "search_wsurf_docs") {
      const query = typeof args.query === "string" ? args.query.trim() : "";
      if (!query) {
        return rpcResultObject(id, {
          isError: true,
          content: [{ type: "text", text: "Invalid arguments: provide a non-empty string for \"query\" (for example, {\"query\": \"pricing\"})." }],
        });
      }
      if (query.length > MAX_QUERY_LENGTH) {
        return rpcResultObject(id, {
          isError: true,
          content: [{ type: "text", text: `Invalid arguments: "query" must be ${MAX_QUERY_LENGTH} characters or fewer.` }],
        });
      }
      const limit = typeof args.limit === "number" && Number.isInteger(args.limit) && args.limit >= 1 && args.limit <= 10
        ? args.limit
        : 5;
      const { totalMatches, results } = searchDocs(query, limit);
      const structuredContent = { query, totalMatches, results };
      return rpcResultObject(id, {
        isError: false,
        content: [{ type: "text", text: JSON.stringify(structuredContent, null, 2) }],
        structuredContent,
      });
    }

    if (name === "get_wsurf_page") {
      const slug = typeof args.slug === "string" ? args.slug.trim().toLowerCase() : "";
      const doc = KNOWLEDGE_DOCS.find((entry) => entry.slug === slug);
      if (!doc) {
        const available = KNOWLEDGE_DOCS.map((entry) => entry.slug).join(", ");
        return rpcResultObject(id, {
          isError: true,
          content: [{ type: "text", text: `Page "${slug}" was not found. Provide one of these slugs: ${available}.` }],
        });
      }
      const structuredContent = {
        slug: doc.slug,
        name: doc.name,
        url: doc.url,
        description: doc.description,
        content: doc.content,
        links: doc.links,
      };
      return rpcResultObject(id, {
        isError: false,
        content: [{ type: "text", text: JSON.stringify(structuredContent, null, 2) }],
        structuredContent,
      });
    }

    // get_wsurf_downloads
    const data = await fetchStatsData(env);
    const structuredContent = data
      ? {
        available: true,
        latest: data.latest,
        totals: data.totals,
        versions: data.versions,
        daily: data.daily,
        updatedAt: data.updatedAt,
      }
      : {
        available: false,
        latest: null,
        totals: null,
        versions: [],
        daily: [],
        updatedAt: null,
      };
    return rpcResultObject(id, {
      isError: false,
      content: [{ type: "text", text: JSON.stringify(structuredContent, null, 2) }],
      structuredContent,
    });
  }

  return rpcErrorObject(id, -32601, `Method not found: ${method}. Supported methods: initialize, notifications/initialized, ping, tools/list, tools/call.`);
}

async function handleMcp(request: Request, env: Env): Promise<Response> {
  if (request.method === "OPTIONS") {
    return corsPreflight("POST, OPTIONS", "Content-Type, Accept, Mcp-Protocol-Version, Mcp-Session-Id");
  }
  if (request.method !== "POST") {
    return jsonError(
      405,
      "method_not_allowed",
      `HTTP method ${request.method} is not supported on /api/mcp.`,
      "Send Streamable HTTP JSON-RPC 2.0 requests via POST /api/mcp, or read GET /api/mcp/server-card for server metadata.",
      { Allow: "POST, OPTIONS" },
    );
  }

  const rawProtocolHeader = request.headers.get("MCP-Protocol-Version");
  if (rawProtocolHeader !== null) {
    const headerVersion = rawProtocolHeader.trim();
    if (!(MCP_SUPPORTED_PROTOCOL_VERSIONS as readonly string[]).includes(headerVersion)) {
      return jsonResponse(
        rpcErrorObject(
          null,
          -32600,
          `Unsupported MCP-Protocol-Version header "${headerVersion}". Supported versions: ${MCP_SUPPORTED_PROTOCOL_VERSIONS.join(", ")}.`,
        ),
        400,
        "no-store",
      );
    }
  }

  let payload: unknown;
  try {
    payload = await request.json();
  } catch {
    return jsonResponse(rpcErrorObject(null, -32700, "Parse error: request body must be valid JSON."), 400, "no-store");
  }

  if (Array.isArray(payload)) {
    if (payload.length === 0 || payload.length > MAX_MCP_BATCH_SIZE) {
      return jsonResponse(
        rpcErrorObject(null, -32600, `Invalid Request: JSON-RPC batch must contain 1 to ${MAX_MCP_BATCH_SIZE} requests.`),
        400,
        "no-store",
      );
    }
    const responses: Record<string, unknown>[] = [];
    for (const item of payload) {
      const response = await handleMcpMessage(item, env);
      if (response !== null) responses.push(response);
    }
    return responses.length === 0 ? acceptedResponse() : jsonResponse(responses, 200, "no-store");
  }

  const response = await handleMcpMessage(payload, env);
  if (response === null) {
    return acceptedResponse();
  }
  if ("error" in response && (response.error as { code?: number }).code === -32600) {
    return jsonResponse(response, 400, "no-store");
  }
  return jsonResponse(response, 200, "no-store");
}

const worker = {
  async fetch(request: Request, env: Env): Promise<Response> {
    const path = new URL(request.url).pathname;

    if (path === "/ask") return handleAsk(request);
    if (path === "/api/mcp") return handleMcp(request, env);

    if (path === "/api/mcp/server-card") {
      if (request.method === "OPTIONS") {
        return corsPreflight("GET, HEAD, OPTIONS");
      }
      if (request.method !== "GET" && request.method !== "HEAD") {
        return jsonError(
          405,
          "method_not_allowed",
          `HTTP method ${request.method} is not supported on /api/mcp/server-card.`,
          "Use GET /api/mcp/server-card to read the WSurf Docs MCP server card.",
          { Allow: "GET, HEAD, OPTIONS" },
        );
      }
      const response = jsonResponse(MCP_SERVER_CARD, 200, "public, max-age=300");
      if (request.method === "HEAD") {
        await response.body?.cancel();
        return new Response(null, response);
      }
      return response;
    }

    if (path === "/api/product") {
      if (request.method === "OPTIONS") {
        return corsPreflight("GET, HEAD, OPTIONS");
      }
      if (request.method !== "GET" && request.method !== "HEAD") {
        return jsonError(
          405,
          "method_not_allowed",
          `HTTP method ${request.method} is not supported on /api/product.`,
          "Use GET /api/product to retrieve structured WSurf product metadata.",
          { Allow: "GET, HEAD, OPTIONS" },
        );
      }
      const data = await fetchStatsData(env);
      const response = jsonResponse(buildProductPayload(data), 200, "public, max-age=60");
      if (request.method === "HEAD") {
        await response.body?.cancel();
        return new Response(null, response);
      }
      return response;
    }

    const isDownload = path === "/download" || path.startsWith("/download/");
    const isHome = path === "/" || path === "/index.html";
    const isStatsPage = path === "/downloads" || path === "/downloads/" || path === "/downloads/index.html";
    const isDocsPage = path === "/docs" || path === "/docs/" || path === "/docs/index.html";
    const isMcpPage = path === "/mcp" || path === "/mcp/" || path === "/mcp/index.html";
    const isAPI = path === "/api/downloads";

    if (!isDownload && !isHome && !isStatsPage && !isDocsPage && !isMcpPage && !isAPI) {
      const asset = await env.ASSETS.fetch(request);
      if (asset.status === 404) {
        if (path.startsWith("/api/")) {
          return jsonError(
            404,
            "not_found",
            `API endpoint "${path}" does not exist.`,
            "Inspect https://wsurf.app/openapi.json for available endpoints (/api/product, /api/downloads, /api/mcp, /api/mcp/server-card, /ask).",
          );
        }
        if (wantsMarkdown(request)) {
          const md404 = `# 404 — Page not found\n\nNo page exists at \`${path}\` on wsurf.app.\n\n## Helpful links\n\n- [WSurf Home](${ORIGIN}/)\n- [llms.txt Index](${ORIGIN}/llms.txt)\n- [Sitemap](${ORIGIN}/sitemap.xml)\n- [Documentation](${ORIGIN}/docs/)\n- [MCP & Agents](${ORIGIN}/mcp/)\n- [Ask WSurf (NLWeb)](${ORIGIN}/ask?query=wsurf)\n`;
          return new Response(md404, {
            status: 404,
            headers: {
              "Content-Type": "text/markdown; charset=utf-8",
              "Vary": "Accept, User-Agent",
              "Cache-Control": "no-store",
              "X-Content-Type-Options": "nosniff",
              "Link": DISCOVERY_LINK,
            },
          });
        }
      }
      return asset;
    }

    if (isAPI && request.method === "OPTIONS") {
      return corsPreflight("GET, HEAD, OPTIONS");
    }

    if (request.method !== "GET" && request.method !== "HEAD") {
      if (isAPI) {
        return jsonError(
          405,
          "method_not_allowed",
          `HTTP method ${request.method} is not supported on /api/downloads.`,
          "Use GET /api/downloads to retrieve public download statistics.",
          { Allow: "GET, HEAD, OPTIONS" },
        );
      }
      return new Response("Method not allowed", { status: 405, headers: { Allow: "GET, HEAD" } });
    }

    if (isDocsPage || isMcpPage) {
      const asset = await env.ASSETS.fetch(new Request(new URL(isDocsPage ? "/docs/" : "/mcp/", request.url)));
      const headers = pageHeaders(asset, "public, max-age=300", CSP_WEBMCP, { link: true });
      const response = new Response(asset.body, { status: asset.status, headers });
      if (request.method === "HEAD") {
        await response.body?.cancel();
        return new Response(null, response);
      }
      return response;
    }

    const stats = env.DOWNLOAD_STATS.getByName("global");
    if (isDownload) {
      const target = new URL("https://stats.internal/download");
      if (path !== "/download" && path !== "/download/") {
        const encodedTag = path.slice("/download/".length);
        if (!encodedTag || encodedTag.includes("/")) return redirect(RELEASES);
        try {
          target.searchParams.set("tag", decodeURIComponent(encodedTag));
        } catch {
          return redirect(RELEASES);
        }
      }
      // Only a tag and the count decision cross the Durable Object boundary.
      try {
        const result = await stats.fetch(target, { method: mayCount(request) ? "POST" : "GET" });
        if (!result.ok) return redirect(RELEASES);
        const { location } = await result.json<{ location: string }>();
        return redirect(location || RELEASES);
      } catch {
        return redirect(RELEASES);
      }
    }

    const data = await fetchStatsData(env);
    let response: Response;
    if (isAPI) {
      response = data === null
        ? jsonError(
          503,
          "temporarily_unavailable",
          "Download statistics are temporarily unavailable.",
          "Retry in a few seconds or inspect /downloads/.",
        )
        : jsonResponse(data, 200, "public, max-age=60");
    } else if (isHome && wantsMarkdown(request)) {
      response = homepageMarkdown(data);
    } else {
      const asset = await env.ASSETS.fetch(new Request(new URL(isHome ? "/" : "/downloads/", request.url)));
      response = isHome ? homepage(asset, data) : statsPage(asset, data);
    }
    if (request.method === "HEAD") {
      await response.body?.cancel();
      return new Response(null, response);
    }
    return response;
  },

  async scheduled(_event: unknown, env: Env): Promise<void> {
    await env.DOWNLOAD_STATS.getByName("global").fetch("https://stats.internal/sync");
  },
};

export default worker;
