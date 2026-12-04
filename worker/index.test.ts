import { Database } from "bun:sqlite";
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
const csp = "default-src 'none'; style-src 'self'; img-src 'self'; media-src 'self'; base-uri 'none'; form-action 'none'";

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
      const file = Bun.file(new URL(`../wsurf.app${path}index.html`, import.meta.url));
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

test("stats HTML provides a labelled SVG, daily table and release CTA", async () => {
  await send("/download");
  for (const path of ["/downloads", "/downloads/", "/downloads/index.html"]) {
    const response = await send(path);
    const html = await response.text();
    expect(response.headers.get("Content-Security-Policy")).toBe(csp);
    expect(response.headers.get("X-Content-Type-Options")).toBe("nosniff");
    expect(html).toContain('<svg class="download-chart"');
    expect(html).toContain('<title id="chart-title">Daily DMG downloads, last 30 days</title>');
    expect(html.match(/<rect /g)).toHaveLength(30);
    expect(html.match(/<time datetime="/g)).toHaveLength(31);
    expect(html).toMatch(/href="\/download"[^>]*>Download WSurf/);
    expect(html).toContain("No cookies, no IP addresses, no client scripts.");
    expect(html).not.toMatch(/<script\b|\sstyle=/i);
  }
});

test("homepage preserves the source and build links, and upgrades after the first stable release", async () => {
  releases = [];
  const before = await send("/");
  const fallback = await before.text();
  expect(before.headers.get("Content-Security-Policy")).toBe(csp);
  expect(before.headers.get("X-Content-Type-Options")).toBe("nosniff");
  expect(fallback).toContain("In development. No verified public signed release yet.");
  expect(fallback).toMatch(/ws-button--primary[^>]*href="https:\/\/github.com\/wsagency\/wsurf">See the source/);
  expect(await (await send("/downloads/")).text()).toContain("No public signed release yet");

  releases = [release("v0.2.5", undefined, 1)];
  await sync();
  for (const path of ["/", "/index.html"]) {
    const response = await send(path, { headers: { "If-None-Match": '"static"' } });
    const html = await response.text();
    expect(response.headers.get("Content-Security-Policy")).toBe(csp);
    expect(response.headers.get("X-Content-Type-Options")).toBe("nosniff");
    expect(response.headers.get("ETag")).toBeNull();
    expect(html).toMatch(/ws-button--primary[^>]*href="\/download">Download WSurf v0\.2\.5/);
    expect(html).toMatch(/ws-button--secondary[^>]*>See the source on GitHub/);
    expect(html).toContain("Build WSurf");
    expect(html).toContain("Signed &amp; notarized");
    expect(html).toMatch(/href="\/downloads\/">1 download<\/a> · <a href="\/downloads\/">Daily stats/);
    expect(html).not.toContain("No verified public signed release yet");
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

test("routes degrade gracefully when the Durable Object throws", async () => {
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
  expect(home.headers.get("Content-Security-Policy")).toBe(csp);
  expect(home.headers.get("X-Content-Type-Options")).toBe("nosniff");
  expect(await home.text()).toContain("In development. No verified public signed release yet.");

  const statsHtml = await site.fetch(new Request(`${origin}/downloads/`), brokenEnv);
  expect(statsHtml.status).toBe(200);
  expect(statsHtml.headers.get("Content-Security-Policy")).toBe(csp);
  expect(statsHtml.headers.get("X-Content-Type-Options")).toBe("nosniff");
  expect(statsHtml.headers.get("Cache-Control")).toBe("no-store");
  expect(await statsHtml.text()).toContain("No public signed release yet");

  const apiResp = await site.fetch(new Request(`${origin}/api/downloads`), brokenEnv);
  expect(apiResp.status).toBe(503);
  expect(apiResp.headers.get("Cache-Control")).toBe("no-store");
  expect(apiResp.headers.get("X-Content-Type-Options")).toBe("nosniff");
  expect(await apiResp.json()).toEqual({ error: "temporarily_unavailable" });
});
