import { DurableObject } from "cloudflare:workers";

const RELEASES = "https://github.com/wsagency/wsurf/releases";
const GITHUB_API = "https://api.github.com/repos/wsagency/wsurf/releases?per_page=30";
const CSP = "default-src 'none'; style-src 'self'; img-src 'self'; media-src 'self'; base-uri 'none'; form-action 'none'";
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

function pageHeaders(asset: Response, cacheControl: string): Headers {
  const headers = new Headers(asset.headers);
  headers.delete("ETag");
  headers.delete("Last-Modified");
  headers.set("Content-Security-Policy", CSP);
  headers.set("X-Content-Type-Options", "nosniff");
  headers.set("Cache-Control", cacheControl);
  return headers;
}

function homepage(asset: Response, data: DownloadStatsData | null): Response {
  const headers = pageHeaders(asset, "no-store");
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
    return new Response(asset.body, { status: asset.status, headers: pageHeaders(asset, "no-store") });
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
  const headers = pageHeaders(asset, "public, max-age=60");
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

const worker = {
  async fetch(request: Request, env: Env): Promise<Response> {
    const path = new URL(request.url).pathname;
    const isDownload = path === "/download" || path.startsWith("/download/");
    const isHome = path === "/" || path === "/index.html";
    const isStatsPage = path === "/downloads" || path === "/downloads/" || path === "/downloads/index.html";
    const isAPI = path === "/api/downloads";
    if (!isDownload && !isHome && !isStatsPage && !isAPI) return env.ASSETS.fetch(request);
    if (request.method !== "GET" && request.method !== "HEAD") {
      return new Response("Method not allowed", { status: 405, headers: { Allow: "GET, HEAD" } });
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

    let data: DownloadStatsData | null = null;
    try {
      const result = await stats.fetch("https://stats.internal/stats");
      if (result.ok) data = await result.json<DownloadStatsData>();
    } catch {
      data = null;
    }
    let response: Response;
    if (isAPI) {
      response = data === null
        ? Response.json({ error: "temporarily_unavailable" }, { status: 503, headers: {
          "Content-Type": "application/json; charset=utf-8",
          "Cache-Control": "no-store",
          "X-Content-Type-Options": "nosniff",
        } })
        : Response.json(data, { headers: {
          "Content-Type": "application/json; charset=utf-8",
          "Cache-Control": "public, max-age=60",
          "X-Content-Type-Options": "nosniff",
        } });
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
