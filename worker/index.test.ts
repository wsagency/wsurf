import { Database } from "bun:sqlite";
import { createHash } from "node:crypto";
import { afterEach, beforeEach, expect, mock, setSystemTime, test } from "bun:test";
mock.module("cloudflare:workers", () => ({
  DurableObject: class {
    constructor(protected readonly ctx: DurableObjectState) {}
  },
}));
const { default: site, DownloadStats } = await import("./index");

const origin = "https://wsurf.app";
const repo = "https://github.com/wsagency/wsurf/releases";
const start = new Date("2026-12-03T11:00:00Z");
const api = "https://api.github.com/repos/wsagency/wsurf/releases?per_page=30";
const cspStats = "default-src 'none'; script-src https://static.cloudflareinsights.com; connect-src 'self' https://cloudflareinsights.com; style-src 'self'; img-src 'self'; media-src 'self'; base-uri 'none'; form-action 'none'";
const cspWebMcp = "default-src 'none'; script-src 'self' https://static.cloudflareinsights.com; connect-src 'self' https://cloudflareinsights.com; style-src 'self'; img-src 'self'; media-src 'self'; base-uri 'none'; form-action 'none'";
const discoveryLink = '</.well-known/ard.json>; rel="ard", </llms.txt>; rel="describedby"';

function release(tag = "v0.2.5", published = "2026-12-03T10:00:00Z", dmg = 0, zip = 0) {
  function asset(extension: string, count: number) {
    const name = `WSurf-${tag}.${extension}`;
    return {
      name, size: 123456, download_count: count,
      browser_download_url: `${repo}/download/${encodeURIComponent(tag)}/${name}`,
    };
  }
  return {
    tag_name: tag, published_at: published, draft: false, prerelease: false,
    assets: [asset("dmg", dmg), asset("zip", zip), asset("xml", 900)],
  };
}

let db: Database;
let releases: ReturnType<typeof release>[];
let githubStatus: number;
let env: Parameters<typeof site.fetch>[1];
let upstream = 0;
const realFetch = globalThis.fetch;

beforeEach(() => {
  setSystemTime(start);
  releases = [release()];
  githubStatus = 200;
  upstream = 0;
  globalThis.fetch = mock(async (url: string, options: RequestInit) => {
    expect(url).toBe(api);
    const headers = new Headers(options.headers);
    expect(headers.get("User-Agent")).toBe("wsurf-site-worker");
    expect(headers.get("Accept")).toBe("application/vnd.github+json");
    upstream++;
    return Response.json(releases, { status: githubStatus });
  }) as unknown as typeof fetch;

  db = new Database(":memory:", { strict: true });
  // SQL execution is eager in the Durable Object, including for writes.
  const context = {
    storage: {
      sql: {
        exec(query: string, ...args: (string | number)[]) {
          if (query.trimStart().startsWith("CREATE TABLE")) {
            db.exec(query);
            return { toArray: () => [] };
          }
          const rows = db.query(query).all(...args);
          return { toArray: () => rows };
        },
      },
      transactionSync(callback: () => unknown) {
        return db.transaction(callback)();
      },
    },
  } as unknown as DurableObjectState;
  const stats = new DownloadStats(context, env);
  env = {
    DOWNLOAD_STATS: { getByName: () => ({ fetch: (url: string, init?: RequestInit) => stats.fetch(new Request(url, init)) }) },
    ASSETS: { fetch: async (request: Request) => {
      const path = new URL(request.url).pathname;
      if (path === "/docs/" || path === "/mcp/") {
        const file = Bun.file(new URL(`../wsurf.app${path}index.html`, import.meta.url));
        if (await file.exists()) {
          return new Response(file, { headers: { "Content-Type": "text/html", ETag: '"static"' } });
        }
        return new Response(`<!doctype html><html lang="en"><body><h1>${path}</h1></body></html>`, {
          headers: { "Content-Type": "text/html", ETag: '"static"' },
        });
      }
      const filePath = path.endsWith("/") ? `../wsurf.app${path}index.html` : `../wsurf.app${path}`;
      const file = Bun.file(new URL(filePath, import.meta.url));
      if (!(await file.exists())) {
        return new Response("Not found", { status: 404, headers: { "Content-Type": "text/plain" } });
      }
      return new Response(file, { headers: { "Content-Type": "text/html", ETag: '"static"' } });
    } },
  } as unknown as typeof env;
});

afterEach(() => {
  globalThis.fetch = realFetch;
  setSystemTime();
  db.close();
});

function send(path: string, init?: RequestInit) {
  return site.fetch(new Request(origin + path, init), env);
}

async function stats() {
  const response = await send("/api/downloads");
  return response.json();
}

function sync() {
  return site.scheduled(undefined, env);
}

function mcpRpc(body: unknown, extraHeaders?: Record<string, string>) {
  return send("/api/mcp", {
    method: "POST",
    headers: { "Content-Type": "application/json", ...extraHeaders },
    body: JSON.stringify(body),
  });
}

test("unpublished site redirects to GitHub and counts zero", async () => {
  releases = [];
  for (const path of ["/download", "/download/v0.2.5"]) {
    const response = await send(path);
    expect(response.status).toBe(302);
    expect(response.headers.get("Location")).toBe(repo);
    expect(response.headers.get("Cache-Control")).toBe("no-store");
    expect(response.headers.get("X-Robots-Tag")).toBe("noindex");
    expect(response.headers.get("Referrer-Policy")).toBe("no-referrer");
  }
  expect((await stats()).totals.downloads).toBe(0);
});

test("latest published stable DMG wins while public preview assets have their own counts", async () => {
  releases = [
    { ...release("v0.3.0", "2026-12-03T10:55:00Z", 50), prerelease: true },
    { ...release("tip", "2026-12-03T10:55:00Z", 50), assets: release("tip", undefined, 0, 3).assets.slice(1) },
    { ...release("v0.4.0", "2026-12-03T10:55:00Z", 50), draft: true },
    { ...release("v0.5.0", "2026-12-03T10:55:00Z", 50), assets: release().assets.slice(1) },
    release("v0.2.4", "2026-11-25T10:55:00Z"), release(),
  ];
  expect((await send("/download")).headers.get("Location")).toBe(`${repo}/download/v0.2.5/WSurf-v0.2.5.dmg`);
  expect((await send("/download/v0.2.4")).headers.get("Location")).toBe(`${repo}/download/v0.2.4/WSurf-v0.2.4.dmg`);
  expect((await send("/download/tip")).headers.get("Location")).toBe(repo);
  expect((await send("/download/%FF")).headers.get("Location")).toBe(repo);
  const data = await stats();
  expect(data.latest.tag).toBe("v0.2.5");
  expect(data.versions.map(({ tag }: { tag: string }) => tag)).toEqual(["v0.5.0", "v0.3.0", "tip", "v0.2.5", "v0.2.4"]);
  expect(data.versions.find(({ tag }: { tag: string }) => tag === "tip").sparkleUpdates).toBe(3);
  expect(data.versions.find(({ tag }: { tag: string }) => tag === "v0.3.0").downloads).toBe(50);
});

test("HEAD, browser speculation and previews redirect without counting", async () => {
  const head = await send("/download", { method: "HEAD" });
  expect(head.status).toBe(302);
  for (const headers of [
    { "Sec-Purpose": "prefetch;prerender" },
    { Purpose: "prefetch" },
    { "User-Agent": "facebookexternalhit/1.1" },
    { "User-Agent": "HeadlessChrome/100" },
    { "User-Agent": "curl/8.0" },
  ]) {
    expect((await send("/download", { headers: new Headers(Object.entries(headers)) })).status).toBe(302);
  }
  const rejected = await send("/download/v0.2.5", { method: "POST" });
  expect(rejected.status).toBe(405);
  expect(rejected.headers.get("Allow")).toBe("GET, HEAD");
  expect((await stats()).totals.downloads).toBe(0);

  await send("/download", { headers: { "User-Agent": "Mozilla/5.0 Macintosh", "CF-Connecting-IP": "192.0.2.42" } });
  await send("/download", { headers: { "User-Agent": "com.apple.WebKit.Networking/1" } });
  expect((await stats()).totals.downloads).toBe(2);
  expect(JSON.stringify([...db.query("SELECT * FROM meta").all(),
    ...db.query("SELECT * FROM daily_stats").all(),
    ...db.query("SELECT * FROM unreconciled_direct").all()])).not.toMatch(/Mozilla|WebKit\.Networking|192\.0\.2\.42/);
});

test("one website click plus one matching GitHub increment counts once", async () => {
  await send("/download");
  let data = await stats();
  expect(data.totals.downloads).toBe(1);
  expect(data.daily.at(-1)).toEqual({ date: "2026-12-03", downloads: 1 });

  releases = [release("v0.2.5", undefined, 1, 2)];
  await sync();
  data = await stats();
  expect(data.totals).toEqual({ downloads: 1, sparkleUpdates: 2 });
  expect(data.daily.at(-1).downloads).toBe(1);

  releases = [release("v0.2.5", undefined, 4, 8)];
  await sync();
  data = await stats();
  expect(data.totals).toEqual({ downloads: 4, sparkleUpdates: 8 });
  expect(data.versions[0].downloads).toBe(4);
  expect(data.daily.at(-1).downloads).toBe(4);
});

test("old GitHub totals provide a lifetime baseline without rewriting daily history", async () => {
  releases = [release("v0.2.5", "2026-11-29T11:00:00Z", 100)];
  expect((await stats()).daily.at(-1).downloads).toBe(0);
  await send("/download");
  expect((await stats()).totals.downloads).toBe(101);

  for (const count of [101, 2, 101]) {
    releases = [release("v0.2.5", "2026-11-29T11:00:00Z", count)];
    await sync();
    const data = await stats();
    expect(data.totals.downloads).toBe(101);
    expect(data.daily.at(-1).downloads).toBe(1);
  }
});

test("reconciliation carries across UTC midnight and expires uncompleted redirects", async () => {
  setSystemTime(new Date("2026-12-03T23:59:00Z"));
  await send("/download");
  setSystemTime(new Date("2026-12-04T00:01:00Z"));
  releases = [release("v0.2.5", undefined, 1)];
  await sync();
  expect((await stats()).daily.slice(-2)).toEqual([
    { date: "2026-12-03", downloads: 1 }, { date: "2026-12-04", downloads: 0 },
  ]);

  await send("/download");
  setSystemTime(new Date("2026-12-05T01:00:00Z"));
  releases = [release("v0.2.5", undefined, 2)];
  await sync();
  expect((await stats()).daily.at(-1).downloads).toBe(1);
  expect((await stats()).totals.downloads).toBe(3);
});

test("concurrent cached requests share a refresh and preserve every increment", async () => {
  await Promise.all(Array.from({ length: 10 }, () => send("/download")));
  expect(upstream).toBe(1);
  expect((await stats()).daily.at(-1).downloads).toBe(10);

  setSystemTime(new Date("2026-12-03T11:06:00Z"));
  githubStatus = 429;
  expect((await send("/download", { method: "HEAD" })).headers.get("Location")).toEndWith("/WSurf-v0.2.5.dmg");
  expect((await stats()).updatedAt).toBe(start.toISOString());
  expect(upstream).toBe(2);
});

test("public JSON has the advertised keys and 30 contiguous UTC dates", async () => {
  const response = await send("/api/downloads");
  expect(response.headers.get("Content-Type")).toBe("application/json; charset=utf-8");
  expect(response.headers.get("Cache-Control")).toBe("public, max-age=60");
  expect(response.headers.get("X-Content-Type-Options")).toBe("nosniff");
  const data = await response.json();
  expect(data).toEqual({
    latest: {
      tag: "v0.2.5", version: "0.2.5", dmgName: "WSurf-v0.2.5.dmg", dmgSize: 123456,
      publishedAt: "2026-12-03T10:00:00.000Z", downloadPath: "/download",
    },
    totals: { downloads: 0, sparkleUpdates: 0 },
    versions: [{ tag: "v0.2.5", version: "0.2.5", downloads: 0, sparkleUpdates: 0, publishedAt: "2026-12-03T10:00:00.000Z" }],
    daily: Array.from({ length: 30 }, (_, index) => ({
      date: new Date(Date.UTC(2026, 11, 3 - 29 + index)).toISOString().slice(0, 10), downloads: 0,
    })),
    updatedAt: start.toISOString(),
  });
});

test("stats HTML keeps strict Cloudflare-only CSP and provides labelled SVG, daily table and release CTA", async () => {
  await send("/download");
  for (const path of ["/downloads", "/downloads/", "/downloads/index.html"]) {
    const response = await send(path);
    const html = await response.text();
    const csp = response.headers.get("Content-Security-Policy") ?? "";
    expect(csp).toBe(cspStats);
    expect(csp).not.toMatch(/script-src[^;]*'self'/);
    expect(csp).not.toContain("'unsafe-inline'");
    expect(response.headers.get("X-Content-Type-Options")).toBe("nosniff");
    expect(html).toContain('<svg class="download-chart"');
    expect(html).toContain('<title id="chart-title">Daily DMG downloads, last 30 days</title>');
    expect(html.match(/<rect /g)).toHaveLength(30);
    expect(html.match(/<time datetime="/g)).toHaveLength(31);
    expect(html).toMatch(/href="\/download"[^>]*>Download WSurf/);
    expect(html).toContain("Download stats store no cookies, IP addresses, or user agents.");
    expect(html).not.toMatch(/<script\b|\sstyle=/i);
  }
});

test("homepage, /docs/ and /mcp/ serve WebMCP CSP, discovery Link header, and homepage upgrades after release", async () => {
  releases = [];
  const before = await send("/");
  const fallback = await before.text();
  expect(before.headers.get("Content-Security-Policy")).toBe(cspWebMcp);
  expect(before.headers.get("X-Content-Type-Options")).toBe("nosniff");
  expect(before.headers.get("Link")).toBe(discoveryLink);
  expect(before.headers.get("Vary")).toBe("Accept, User-Agent");
  expect(fallback).toContain("In development. No verified public signed release yet.");
  expect(fallback).toMatch(/ws-button--primary[^>]*href="https:\/\/github.com\/wsagency\/wsurf">See the source/);
  expect(await (await send("/downloads/")).text()).toContain("No public signed release yet");

  releases = [release("v0.2.5", undefined, 1)];
  await sync();
  for (const path of ["/", "/index.html"]) {
    const response = await send(path, { headers: { "If-None-Match": '"static"' } });
    const html = await response.text();
    expect(response.headers.get("Content-Security-Policy")).toBe(cspWebMcp);
    expect(response.headers.get("X-Content-Type-Options")).toBe("nosniff");
    expect(response.headers.get("Link")).toBe(discoveryLink);
    expect(response.headers.get("Vary")).toBe("Accept, User-Agent");
    expect(response.headers.get("ETag")).toBeNull();
    expect(html).toMatch(/ws-button--primary[^>]*href="\/download">Download WSurf v0\.2\.5/);
    expect(html).toMatch(/ws-button--secondary[^>]*>See the source on GitHub/);
    expect(html).toContain("Build WSurf");
    expect(html).toContain("Signed &amp; notarized");
    expect(html).toMatch(/href="\/downloads\/">1 download<\/a> · <a href="\/downloads\/">Daily stats/);
    expect(html).not.toContain("No verified public signed release yet");
  }

  for (const path of ["/docs", "/docs/", "/docs/index.html", "/mcp", "/mcp/", "/mcp/index.html"]) {
    const response = await send(path);
    expect(response.status).toBe(200);
    expect(response.headers.get("Content-Security-Policy")).toBe(cspWebMcp);
    expect(response.headers.get("X-Content-Type-Options")).toBe("nosniff");
    expect(response.headers.get("Link")).toBe(discoveryLink);
  }
});

test("trailing slash on /download/ redirects to latest DMG and counts once", async () => {
  const response = await send("/download/");
  expect(response.status).toBe(302);
  expect(response.headers.get("Location")).toBe(`${repo}/download/v0.2.5/WSurf-v0.2.5.dmg`);
  expect((await stats()).totals.downloads).toBe(1);
});

test("malformed percent-encoding in asset URL is ignored without breaking sync", async () => {
  const broken = release("v0.2.6", "2026-12-03T10:30:00Z", 5);
  broken.assets[0].browser_download_url = `${repo}/download/v0.2.6/WSurf-%E0%A4%A.dmg`;
  releases = [broken, release("v0.2.5", "2026-12-03T10:00:00Z", 2)];
  await sync();
  const data = await stats();
  expect(data.latest.tag).toBe("v0.2.5");
  expect(data.versions.map(({ tag }: { tag: string }) => tag)).toEqual(["v0.2.6", "v0.2.5"]);
});

test("routes degrade gracefully when the Durable Object throws and return structured 503 JSON on /api/downloads", async () => {
  const brokenEnv = {
    ...env,
    DOWNLOAD_STATS: { getByName: () => ({ fetch: async () => { throw new Error("DO unavailable"); } }) },
  } as unknown as Parameters<typeof site.fetch>[1];

  const dl = await site.fetch(new Request(`${origin}/download`), brokenEnv);
  expect(dl.status).toBe(302);
  expect(dl.headers.get("Location")).toBe(repo);
  expect(dl.headers.get("Cache-Control")).toBe("no-store");

  const home = await site.fetch(new Request(`${origin}/`), brokenEnv);
  expect(home.status).toBe(200);
  expect(home.headers.get("Content-Security-Policy")).toBe(cspWebMcp);
  expect(home.headers.get("X-Content-Type-Options")).toBe("nosniff");
  expect(await home.text()).toContain("In development. No verified public signed release yet.");

  const homeMd = await site.fetch(new Request(`${origin}/`, { headers: { Accept: "text/markdown" } }), brokenEnv);
  expect(homeMd.status).toBe(200);
  expect(homeMd.headers.get("Content-Type")).toBe("text/markdown; charset=utf-8");
  expect(await homeMd.text()).toContain("# WSurf — Fully private. Fully yours.");

  const statsHtml = await site.fetch(new Request(`${origin}/downloads/`), brokenEnv);
  expect(statsHtml.status).toBe(200);
  expect(statsHtml.headers.get("Content-Security-Policy")).toBe(cspStats);
  expect(statsHtml.headers.get("X-Content-Type-Options")).toBe("nosniff");
  expect(statsHtml.headers.get("Cache-Control")).toBe("no-store");
  expect(await statsHtml.text()).toContain("No public signed release yet");

  const apiResp = await site.fetch(new Request(`${origin}/api/downloads`), brokenEnv);
  expect(apiResp.status).toBe(503);
  expect(apiResp.headers.get("Cache-Control")).toBe("no-store");
  expect(apiResp.headers.get("X-Content-Type-Options")).toBe("nosniff");
  expect(await apiResp.json()).toEqual({
    error: {
      code: "temporarily_unavailable",
      message: "Download statistics are temporarily unavailable.",
      hint: "Retry in a few seconds or inspect /downloads/.",
    },
  });

  const productResp = await site.fetch(new Request(`${origin}/api/product`), brokenEnv);
  expect(productResp.status).toBe(200);
  expect((await productResp.json()).latestRelease).toBeNull();
});

test("GET /api/product returns complete product metadata with dynamic macOS release status", async () => {
  releases = [];
  const beforeSync = await send("/api/product");
  expect(beforeSync.status).toBe(200);
  const beforeData = await beforeSync.json();
  expect(beforeData.platforms.macos.status).toBe("source_available");
  expect(beforeData.latestRelease).toBeNull();

  releases = [release("v0.2.5", undefined, 12)];
  await sync();
  const response = await send("/api/product");
  expect(response.status).toBe(200);
  expect(response.headers.get("Content-Type")).toBe("application/json; charset=utf-8");
  expect(response.headers.get("X-Content-Type-Options")).toBe("nosniff");
  const data = await response.json();
  expect(data.name).toBe("WSurf");
  expect(data.owner.name).toBe("WS Agency (WEB rješenja d.o.o.)");
  expect(data.pricing).toMatchObject({ model: "free", price: 0, currency: "EUR", billedTiers: 0 });
  expect(data.pricing.commercialLicenseNote).toContain("MIT License permits commercial use");
  expect(data.license).toMatchObject({
    spdx: "MIT",
    name: "MIT License",
    changeLicense: "MIT",
    changeDateRule: "No scheduled change",
    upstreamBase: "Linen by Kavoye (Apache-2.0)",
  });
  expect(data.platforms).toMatchObject({
    macos: { minVersion: "26.0", arch: "arm64", status: "available" },
    ios: { status: "coming_soon" },
    ipados: { status: "coming_soon" },
  });
  expect(data.latestRelease).toMatchObject({ tag: "v0.2.5", version: "0.2.5", totalDownloads: 12 });
  expect(data.accessibility.conformance).toBe("WCAG 2.2 AA");
  expect(data.benchmarks.sourceUrl).toContain("Tools/check-performance.sh");
  expect(data.benchmarks.budgets.length).toBeGreaterThanOrEqual(5);
  expect(data.discovery.ard).toBe("https://wsurf.app/.well-known/ard.json");
  expect(data.discovery.mcpEndpoint).toBe("https://wsurf.app/api/mcp");

  const head = await send("/api/product", { method: "HEAD" });
  expect(head.status).toBe(200);
  expect(await head.text()).toBe("");
});

test("GET and POST /ask support NLWeb v0.55 search and return structured 400 errors on invalid input", async () => {
  const getResp = await send("/ask?query=pricing");
  expect(getResp.status).toBe(200);
  expect(getResp.headers.get("Content-Type")).toBe("application/json; charset=utf-8");
  const getData = await getResp.json();
  expect(getData.schema_version).toBe("0.55");
  expect(getData.query).toBe("pricing");
  expect(getData.results.length).toBeGreaterThan(0);
  expect(getData.results[0].url).toBe("https://wsurf.app/pricing/");
  expect(getData.results[0].score).toBe(1);

  const postEnvelope = await send("/ask", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ query: { text: "Blind Vault Fill and MCP scopes" }, prefer: { limit: 3 } }),
  });
  expect(postEnvelope.status).toBe(200);
  const postData = await postEnvelope.json();
  expect(postData.schema_version).toBe("0.55");
  expect(postData.results.length).toBeLessThanOrEqual(3);
  expect(postData.results[0].url).toBe("https://wsurf.app/mcp/");

  const postFlat = await send("/ask", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ query: "chromium webkit dual engine" }),
  });
  expect(postFlat.status).toBe(200);
  expect((await postFlat.json()).results[0].url).toBe("https://wsurf.app/docs/#engines");

  const missingGet = await send("/ask");
  expect(missingGet.status).toBe(400);
  const missingGetBody = await missingGet.json();
  expect(missingGetBody.error).toMatchObject({ code: "missing_query" });
  expect(missingGetBody.error.message.length).toBeGreaterThan(5);
  expect(missingGetBody.error.hint.length).toBeGreaterThan(5);

  const missingPost = await send("/ask", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ query: { text: "   " } }),
  });
  expect(missingPost.status).toBe(400);
  expect((await missingPost.json()).error.code).toBe("missing_query");

  const invalidJson = await send("/ask", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: "{not-json",
  });
  expect(invalidJson.status).toBe(400);
  expect((await invalidJson.json()).error.code).toBe("invalid_json");

  const tooLongQuery = "x".repeat(513);
  const tooLongGet = await send(`/ask?query=${tooLongQuery}`);
  expect(tooLongGet.status).toBe(400);
  expect((await tooLongGet.json()).error.code).toBe("query_too_long");

  const tooLongPost = await send("/ask", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ query: { text: tooLongQuery } }),
  });
  expect(tooLongPost.status).toBe(400);
  expect((await tooLongPost.json()).error.code).toBe("query_too_long");
});

test("GET /api/mcp/server-card matches static well-known card and exposes branded fields", async () => {
  const response = await send("/api/mcp/server-card");
  expect(response.status).toBe(200);
  expect(response.headers.get("Content-Type")).toBe("application/json; charset=utf-8");
  const liveCard = await response.json();
  const staticCard = await Bun.file(new URL("../wsurf.app/.well-known/mcp/server-card.json", import.meta.url)).json();
  expect(liveCard).toEqual(staticCard);
  expect(liveCard.title).toBe("WSurf Docs MCP");
  expect(liveCard.icons[0].src).toBe("https://wsurf.app/apple-touch-icon.png");
  expect(liveCard.endpoint).toBe("https://wsurf.app/api/mcp");
  expect(liveCard.transport).toEqual({ type: "streamable-http", url: "https://wsurf.app/api/mcp" });
  expect(liveCard.tools).toHaveLength(3);
});

test("POST /api/mcp implements Streamable HTTP JSON-RPC 2.0 protocol cleanly", async () => {
  const initResp = await mcpRpc({
    jsonrpc: "2.0",
    id: 1,
    method: "initialize",
    params: { protocolVersion: "2025-03-26", capabilities: {}, clientInfo: { name: "test", version: "1.0" } },
  });
  expect(initResp.status).toBe(200);
  const initData = await initResp.json();
  expect(initData).toMatchObject({
    jsonrpc: "2.0",
    id: 1,
    result: {
      protocolVersion: "2025-03-26",
      capabilities: { tools: {} },
      serverInfo: { name: "wsurf-docs", version: "1.0.0" },
    },
  });
  expect(initData.result.instructions.length).toBeGreaterThan(40);

  const initModernResp = await mcpRpc({
    jsonrpc: "2.0",
    id: 10,
    method: "initialize",
    params: { protocolVersion: "2025-06-18", capabilities: {}, clientInfo: { name: "test", version: "1.0" } },
  });
  expect(initModernResp.status).toBe(200);
  expect((await initModernResp.json()).result.protocolVersion).toBe("2025-06-18");

  const initFallbackResp = await mcpRpc({
    jsonrpc: "2.0",
    id: 11,
    method: "initialize",
    params: { protocolVersion: "2099-01-01", capabilities: {} },
  });
  expect(initFallbackResp.status).toBe(200);
  expect((await initFallbackResp.json()).result.protocolVersion).toBe("2025-06-18");

  const notifResp = await mcpRpc({ jsonrpc: "2.0", method: "notifications/initialized" });
  expect(notifResp.status).toBe(202);

  const pingResp = await mcpRpc({ jsonrpc: "2.0", id: 2, method: "ping" });
  expect(await pingResp.json()).toEqual({ jsonrpc: "2.0", id: 2, result: {} });

  const listResp = await mcpRpc({ jsonrpc: "2.0", id: 3, method: "tools/list" });
  const listData = await listResp.json();
  const tools = listData.result.tools;
  expect(tools).toHaveLength(3);
  for (const tool of tools) {
    expect(tool.description.length).toBeGreaterThanOrEqual(20);
    expect(tool.annotations.readOnlyHint).toBe(true);
    expect(tool.inputSchema.type).toBe("object");
    expect(tool.outputSchema.type).toBe("object");
    expect(JSON.stringify(tool.outputSchema)).not.toContain("$ref");
  }

  const searchCall = await mcpRpc({
    jsonrpc: "2.0",
    id: 4,
    method: "tools/call",
    params: { name: "search_wsurf_docs", arguments: { query: "benchmarks memory" } },
  });
  const searchData = await searchCall.json();
  expect(searchData.result.isError).toBe(false);
  expect(searchData.result.structuredContent.results[0].slug).toBe("memory-benchmarks");
  expect(JSON.parse(searchData.result.content[0].text)).toEqual(searchData.result.structuredContent);

  const pageCall = await mcpRpc({
    jsonrpc: "2.0",
    id: 5,
    method: "tools/call",
    params: { name: "get_wsurf_page", arguments: { slug: "pricing" } },
  });
  const pageData = await pageCall.json();
  expect(pageData.result.isError).toBe(false);
  expect(pageData.result.structuredContent.slug).toBe("pricing");
  expect(pageData.result.structuredContent.content).toContain("MIT License");
  expect(pageData.result.structuredContent.content).toContain("copyright and permission notices");

  const downloadsCall = await mcpRpc({
    jsonrpc: "2.0",
    id: 6,
    method: "tools/call",
    params: { name: "get_wsurf_downloads", arguments: {} },
  });
  const downloadsData = await downloadsCall.json();
  expect(downloadsData.result.isError).toBe(false);
  expect(downloadsData.result.structuredContent.available).toBe(true);
  expect(downloadsData.result.structuredContent.latest.tag).toBe("v0.2.5");

  const badArgsCall = await mcpRpc({
    jsonrpc: "2.0",
    id: 7,
    method: "tools/call",
    params: { name: "get_wsurf_page", arguments: { slug: "nonexistent" } },
  });
  const badArgsData = await badArgsCall.json();
  expect(badArgsData.result.isError).toBe(true);
  expect(badArgsData.result.content[0].text).toContain("nonexistent");

  const unknownTool = await mcpRpc({
    jsonrpc: "2.0",
    id: 8,
    method: "tools/call",
    params: { name: "delete_everything", arguments: {} },
  });
  const unknownToolData = await unknownTool.json();
  expect(unknownToolData.error.code).toBe(-32602);

  const unknownMethod = await mcpRpc({ jsonrpc: "2.0", id: 9, method: "resources/list" });
  expect((await unknownMethod.json()).error.code).toBe(-32601);

  const tooLongCall = await mcpRpc({
    jsonrpc: "2.0",
    id: 12,
    method: "tools/call",
    params: { name: "search_wsurf_docs", arguments: { query: "q".repeat(513) } },
  });
  const tooLongCallData = await tooLongCall.json();
  expect(tooLongCallData.result.isError).toBe(true);
  expect(tooLongCallData.result.content[0].text).toContain("512");

  const batchMixed = await mcpRpc([
    { jsonrpc: "2.0", id: 20, method: "ping" },
    { jsonrpc: "2.0", method: "notifications/initialized" },
    { jsonrpc: "2.0", id: 21, method: "tools/call", params: { name: "get_wsurf_page", arguments: { slug: "memory-benchmarks" } } },
  ]);
  expect(batchMixed.status).toBe(200);
  const batchData = await batchMixed.json();
  expect(Array.isArray(batchData)).toBe(true);
  expect(batchData).toHaveLength(2);
  expect(batchData[0]).toEqual({ jsonrpc: "2.0", id: 20, result: {} });
  expect(batchData[1].id).toBe(21);
  expect(batchData[1].result.structuredContent.url).toBe("https://wsurf.app/#benchmarks");

  const batchNotifOnly = await mcpRpc([{ jsonrpc: "2.0", method: "notifications/initialized" }]);
  expect(batchNotifOnly.status).toBe(202);

  const emptyBatch = await mcpRpc([]);
  expect(emptyBatch.status).toBe(400);
  expect((await emptyBatch.json()).error.code).toBe(-32600);

  const oversizedBatch = await mcpRpc(Array.from({ length: 21 }, (_, idx) => ({ jsonrpc: "2.0", id: idx, method: "ping" })));
  expect(oversizedBatch.status).toBe(400);
  expect((await oversizedBatch.json()).error.code).toBe(-32600);

  const invalidJson = await send("/api/mcp", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: "{bad",
  });
  expect(invalidJson.status).toBe(400);
  expect((await invalidJson.json()).error.code).toBe(-32700);

  // MCP-Protocol-Version HTTP header enforcement per MCP 2025-06-18 transport spec
  expect((await mcpRpc({ jsonrpc: "2.0", id: 30, method: "ping" })).status).toBe(200);
  expect((await mcpRpc({ jsonrpc: "2.0", id: 31, method: "ping" }, { "MCP-Protocol-Version": "2025-03-26" })).status).toBe(200);
  expect((await mcpRpc({ jsonrpc: "2.0", id: 32, method: "ping" }, { "MCP-Protocol-Version": "2025-06-18" })).status).toBe(200);

  for (const badVersion of ["2099-01-01", ""]) {
    const badHeaderResp = await mcpRpc({ jsonrpc: "2.0", id: 33, method: "ping" }, { "MCP-Protocol-Version": badVersion });
    expect(badHeaderResp.status).toBe(400);
    expect((await badHeaderResp.json()).error.code).toBe(-32600);
  }
});

test("Markdown content negotiation on / and agent-friendly 404 honor Accept and User-Agent", async () => {
  releases = [release("v0.2.5", undefined, 7)];
  await sync();

  const mdAccept = await send("/", { headers: { Accept: "text/markdown" } });
  expect(mdAccept.status).toBe(200);
  expect(mdAccept.headers.get("Content-Type")).toBe("text/markdown; charset=utf-8");
  expect(mdAccept.headers.get("Vary")).toBe("Accept, User-Agent");
  expect(mdAccept.headers.get("Link")).toBe(discoveryLink);
  const mdText = await mdAccept.text();
  expect(mdText).toContain("# WSurf — Fully private. Fully yours.");
  expect(mdText).toContain("v0.2.5");
  expect(mdText).toContain("7 total DMG downloads");

  for (const ua of ["Claude-User/1.0", "ChatGPT-User/1.0", "Perplexity-User/1.0"]) {
    const agentWildcard = await send("/", { headers: { "User-Agent": ua, Accept: "*/*" } });
    expect(agentWildcard.status).toBe(200);
    expect(agentWildcard.headers.get("Content-Type")).toBe("text/markdown; charset=utf-8");
    expect(agentWildcard.headers.get("Vary")).toBe("Accept, User-Agent");
  }

  const claudeHtml = await send("/", { headers: { "User-Agent": "Claude-User/1.0", Accept: "text/html" } });
  expect(claudeHtml.status).toBe(200);
  expect(claudeHtml.headers.get("Content-Type")).toContain("text/html");
  expect(claudeHtml.headers.get("Vary")).toBe("Accept, User-Agent");
  expect(await claudeHtml.text()).toContain("<!doctype html>");

  const md404 = await send("/does-not-exist", { headers: { Accept: "text/markdown" } });
  expect(md404.status).toBe(404);
  expect(md404.headers.get("Content-Type")).toBe("text/markdown; charset=utf-8");
  const md404Body = await md404.text();
  expect(md404Body).toContain("llms.txt");
  expect(md404Body).toContain("sitemap.xml");
});

test("structured JSON errors and CORS OPTIONS preflight on /api/* and /ask", async () => {
  for (const [path, methods, allowHeaders] of [
    ["/api/product", "GET, HEAD, OPTIONS", "Content-Type, Accept"],
    ["/api/downloads", "GET, HEAD, OPTIONS", "Content-Type, Accept"],
    ["/api/mcp/server-card", "GET, HEAD, OPTIONS", "Content-Type, Accept"],
    ["/api/mcp", "POST, OPTIONS", "Content-Type, Accept, Mcp-Protocol-Version, Mcp-Session-Id"],
    ["/ask", "GET, HEAD, POST, OPTIONS", "Content-Type, Accept"],
  ] as const) {
    const preflight = await send(path, { method: "OPTIONS" });
    expect(preflight.status).toBe(204);
    expect(preflight.headers.get("Access-Control-Allow-Origin")).toBe("*");
    expect(preflight.headers.get("Access-Control-Allow-Methods")).toBe(methods);
    expect(preflight.headers.get("Access-Control-Allow-Headers")).toBe(allowHeaders);
  }

  for (const [path, method, allow] of [
    ["/api/product", "POST", "GET, HEAD, OPTIONS"],
    ["/api/downloads", "DELETE", "GET, HEAD, OPTIONS"],
    ["/api/mcp/server-card", "POST", "GET, HEAD, OPTIONS"],
    ["/api/mcp", "GET", "POST, OPTIONS"],
    ["/api/mcp", "DELETE", "POST, OPTIONS"],
    ["/ask", "DELETE", "GET, HEAD, POST, OPTIONS"],
  ] as const) {
    const resp = await send(path, { method });
    expect(resp.status).toBe(405);
    expect(resp.headers.get("Allow")).toBe(allow);
    expect(resp.headers.get("Content-Type")).toBe("application/json; charset=utf-8");
    const body = await resp.json();
    expect(body.error.code).toBe("method_not_allowed");
    expect(body.error.message.length).toBeGreaterThan(5);
    expect(body.error.hint.length).toBeGreaterThan(5);
  }

  const notFound = await send("/api/does-not-exist");
  expect(notFound.status).toBe(404);
  expect(notFound.headers.get("Content-Type")).toBe("application/json; charset=utf-8");
  const nfBody = await notFound.json();
  expect(nfBody.error.code).toBe("not_found");
  expect(nfBody.error.hint).toContain("openapi.json");
});

test("static agentic discovery manifests, schemas, webmcp.js, and SKILL.md SHA-256 are valid", async () => {
  const readText = (rel: string) => Bun.file(new URL(`../wsurf.app/${rel}`, import.meta.url)).text();
  const readJson = (rel: string) => Bun.file(new URL(`../wsurf.app/${rel}`, import.meta.url)).json();

  // ARD 1.0 catalog
  const ard = await readJson(".well-known/ard.json");
  expect(ard.specVersion).toBe("1.0");
  expect(ard.host).toEqual({
    displayName: "WSurf",
    identifier: "did:web:wsurf.app",
    documentationUrl: "https://wsurf.app/docs/",
  });
  expect(ard.entries.map((e: { identifier: string }) => e.identifier)).toEqual([
    "urn:air:wsurf.app:api:nlweb-ask",
    "urn:air:wsurf.app:mcp:wsurf-docs",
    "urn:air:wsurf.app:skill:wsurf",
    "urn:air:wsurf.app:api:wsurf-public",
  ]);
  for (const entry of ard.entries) {
    expect(entry.displayName.length).toBeGreaterThan(2);
    expect(entry.url).toStartWith("https://wsurf.app/");
    expect(entry.data).toBeUndefined();
    expect(entry.auth).toEqual({ status: "none" });
    expect(entry.trustManifest).toEqual({ identity: "did:web:wsurf.app", identityType: "did" });
  }

  // AI Catalog Standard v1.0 (must omit single trustManifest field)
  const aiCatalog = await readJson(".well-known/ai-catalog.json");
  expect(aiCatalog.specVersion).toBe("1.0");
  expect(aiCatalog.host).toEqual(ard.host);
  expect(aiCatalog.entries).toHaveLength(ard.entries.length);
  for (const entry of aiCatalog.entries) {
    expect(entry.trustManifest).toBeUndefined();
    expect(entry.identifier).toStartWith("urn:air:wsurf.app:");
    expect(entry.url).toStartWith("https://wsurf.app/");
  }

  // Agent Skills v0.2.0 + exact SHA-256 match against SKILL.md bytes
  const skillsIndex = await readJson(".well-known/agent-skills/index.json");
  expect(skillsIndex.$schema).toBe("https://schemas.agentskills.io/discovery/0.2.0/schema.json");
  expect(skillsIndex.skills).toHaveLength(1);
  const skillBytes = Buffer.from(
    await Bun.file(new URL("../wsurf.app/.well-known/agent-skills/wsurf/SKILL.md", import.meta.url)).arrayBuffer(),
  );
  const actualSha = createHash("sha256").update(skillBytes).digest("hex");
  expect(skillsIndex.skills[0]).toMatchObject({
    name: "wsurf",
    type: "skill-md",
    url: "/.well-known/agent-skills/wsurf/SKILL.md",
    digest: `sha256:${actualSha}`,
  });

  // MCP server card
  const serverCard = await readJson(".well-known/mcp/server-card.json");
  expect(serverCard.title).toBe("WSurf Docs MCP");
  expect(serverCard.icons[0]).toEqual({ src: "https://wsurf.app/apple-touch-icon.png", mimeType: "image/png" });
  expect(JSON.stringify(serverCard.tools)).not.toContain("$ref");

  // did:web document for ard.json trustManifest
  const did = await readJson(".well-known/did.json");
  expect(did.id).toBe("did:web:wsurf.app");
  expect(did.service.map((s: { serviceEndpoint: string }) => s.serviceEndpoint)).toContain(
    "https://wsurf.app/.well-known/ard.json",
  );

  // OpenAPI 3.1.0
  const openapi = await readJson("openapi.json");
  expect(openapi.openapi).toBe("3.1.0");
  expect(openapi.security).toEqual([]);
  expect(Object.keys(openapi.paths)).toEqual([
    "/api/product",
    "/api/downloads",
    "/ask",
    "/api/mcp/server-card",
    "/api/mcp",
    "/download",
  ]);
  const operationIds = Object.values(openapi.paths).flatMap((item: Record<string, { operationId?: string }>) =>
    Object.values(item).map((op) => op.operationId),
  );
  expect(new Set(operationIds).size).toBe(operationIds.length);
  expect(openapi.components.schemas.ErrorResponse.properties.error.required).toEqual(["code", "message", "hint"]);

  // sitemap.xml
  const sitemap = await readText("sitemap.xml");
  expect(sitemap).toStartWith('<?xml version="1.0" encoding="UTF-8"?>');
  expect(sitemap).toContain("<lastmod>2026-12-04</lastmod>");
  for (const route of [
    "/", "/downloads/", "/pricing/", "/mcp/", "/docs/", "/changelog/",
    "/design-system/", "/about/", "/contact/", "/privacy/", "/accessibility/",
  ]) {
    expect(sitemap).toContain(`<loc>https://wsurf.app${route}</loc>`);
  }

  // robots.txt
  const robots = await readText("robots.txt");
  for (const agent of [
    "OAI-SearchBot", "Claude-SearchBot", "PerplexityBot",
    "ChatGPT-User", "Claude-User", "Perplexity-User", "*",
  ]) {
    expect(robots).toContain(`User-agent: ${agent}`);
  }
  expect(robots).toContain("Sitemap: https://wsurf.app/sitemap.xml");

  // llms.txt, llms-full.txt, agents.md
  const llms = await readText("llms.txt");
  expect(llms).toStartWith("# WSurf\n");
  expect(llms.length).toBeLessThan(15_000);
  expect(llms).toContain("## When to use WSurf");
  expect(llms).toContain("MIT License");
  expect(llms).toContain("Tools/check-performance.sh");
  expect(llms).toContain("iOS & iPadOS");
  expect((llms.match(/^```/gm) ?? []).length % 2).toBe(0);

  const llmsFull = await readText("llms-full.txt");
  expect(llmsFull).toStartWith("# WSurf");
  expect(llmsFull.length).toBeGreaterThan(3_000);
  expect((llmsFull.match(/^```/gm) ?? []).length % 2).toBe(0);

  const agentsMd = await readText("agents.md");
  expect(agentsMd).toStartWith("# WSurf");
  expect(agentsMd).toContain("POST `/ask`");
  expect(agentsMd).toContain("tools/list");
  expect((agentsMd.match(/^```/gm) ?? []).length % 2).toBe(0);

  // webmcp.js
  const webmcp = await readText("webmcp.js");
  expect(Buffer.byteLength(webmcp, "utf8")).toBeLessThan(2048);
  expect(webmcp).toContain("document.modelContext");
  expect(webmcp).toContain("navigator.modelContext");
  expect(webmcp).toContain("search_wsurf_docs");
  expect(webmcp).toContain("get_wsurf_product");
  expect(webmcp).toContain("get_wsurf_downloads");
  expect(webmcp).toContain("readOnlyHint: true");
  expect(webmcp).not.toMatch(/document\.cookie|localStorage|sessionStorage/i);

  // Execute webmcp.js against mocked document.modelContext, navigator.modelContext fallback, and empty env
  const runWebMcp = new Function("document", "navigator", "fetch", webmcp);
  const registered: Array<{ name: string; annotations: { readOnlyHint: boolean }; execute: (args?: unknown) => Promise<unknown> }> = [];
  const fetchedUrls: string[] = [];
  const mockFetch = async (url: string) => {
    fetchedUrls.push(url);
    return Response.json({ ok: true, url });
  };
  runWebMcp({ modelContext: { registerTool: (tool: (typeof registered)[number]) => registered.push(tool) } }, {}, mockFetch);
  expect(registered.map((t) => t.name)).toEqual(["search_wsurf_docs", "get_wsurf_product", "get_wsurf_downloads"]);
  expect(registered.every((t) => t.annotations.readOnlyHint === true)).toBe(true);
  await registered[0].execute({ query: "pricing" });
  await registered[1].execute();
  await registered[2].execute();
  expect(fetchedUrls).toEqual(["/ask?query=pricing", "/api/product", "/api/downloads"]);

  const fallbackRegistered: string[] = [];
  runWebMcp({}, { modelContext: { registerTool: (tool: { name: string }) => fallbackRegistered.push(tool.name) } }, mockFetch);
  expect(fallbackRegistered).toEqual(["search_wsurf_docs", "get_wsurf_product", "get_wsurf_downloads"]);
  expect(() => runWebMcp(undefined, undefined, mockFetch)).not.toThrow();

  // _headers
  const headersFile = await readText("_headers");
  expect(headersFile).toContain("/.well-known/apple-app-site-association\n  Content-Type: application/json");
  expect(headersFile).toContain("/.well-known/did.json");
  expect(headersFile).toContain("/.well-known/ard.json");
  expect(headersFile).toContain("/.well-known/ai-catalog.json");
  expect(headersFile).toContain("/.well-known/agent-skills/index.json");
  expect(headersFile).toContain("/.well-known/agent-skills/wsurf/SKILL.md");
  expect(headersFile).toContain("/.well-known/mcp/server-card.json");
});

test("wrangler.jsonc enables Cloudflare observability and all HTML pages permit Cloudflare Web Analytics in CSP", async () => {
  const wrangler = await Bun.file(new URL("../wrangler.jsonc", import.meta.url)).json();
  expect(wrangler.observability.enabled).toBe(true);
  expect(wrangler.observability.logs.enabled).toBe(true);
  expect(wrangler.observability.traces.enabled).toBe(true);

  const siteDir = new URL("../wsurf.app/", import.meta.url).pathname;
  const htmlFiles = Array.from(new Bun.Glob("**/*.html").scanSync({ cwd: siteDir })).sort();
  expect(htmlFiles.length).toBeGreaterThanOrEqual(19);
  for (const rel of htmlFiles) {
    const html = await Bun.file(new URL(`../wsurf.app/${rel}`, import.meta.url)).text();
    const match = html.match(/<meta http-equiv="Content-Security-Policy" content="([^"]+)"/);
    expect(match).not.toBeNull();
    const policy = match![1];
    expect(policy).not.toContain("'unsafe-inline'");
    expect(policy).not.toContain("'unsafe-eval'");
    expect(policy).toContain("default-src 'none'");
    expect(policy).toContain("base-uri 'none'");
    expect(policy).toContain("form-action 'none'");
    expect(policy).toMatch(/script-src [^;]*https:\/\/static\.cloudflareinsights\.com/);
    expect(policy).toMatch(/connect-src [^;]*'self'/);
    expect(policy).toMatch(/connect-src [^;]*https:\/\/cloudflareinsights\.com/);
    const allowsSelfScript = /script-src [^;]*'self'/.test(policy);
    expect(allowsSelfScript).toBe(rel === "index.html" || rel === "docs/index.html" || rel === "mcp/index.html");
  }
});
