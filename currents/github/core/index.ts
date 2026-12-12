// GitHub current, core. Reads the notifications API: one endpoint that covers review requests,
// mentions, assignments and replies, each tagged with a `reason` that becomes the observation kind.
// Read-only: GET requests never mark notifications as read.

import type { Ctx, CurrentCore, Cursor, Observation, PollResult } from "@tideline/sdk";
import { type GhLatest, type GhNotification, nextLink, notificationToObservation } from "./map.ts";

const API = "https://api.github.com";
const FIRST_RUN_LOOKBACK_DAYS = 2;
const MAX_PAGES = 5;
const MAX_LATEST_FETCHES = 100;
const FETCH_CONCURRENCY = 8;
/** Re-read a little before the last update we saw; the daemon deduplicates the overlap. */
const OVERLAP_MS = 60_000;

interface GhCursor {
  me?: string;
  since?: string;
  lastModified?: string;
}

const core: CurrentCore = {
  async poll(ctx: Ctx, cursor: Cursor): Promise<PollResult> {
    const c = (cursor ?? {}) as GhCursor;
    const token = await ctx.secrets.get("token");
    const gh = (url: string, extra: Record<string, string> = {}) =>
      fetch(url, {
        headers: {
          Authorization: `Bearer ${token}`,
          Accept: "application/vnd.github+json",
          "X-GitHub-Api-Version": "2022-11-28",
          ...extra,
        },
      });

    const me = c.me ?? await whoAmI(gh);
    const self = [{ system: "github", handle: me }];
    const since = c.since ??
      new Date(Date.now() - FIRST_RUN_LOOKBACK_DAYS * 86_400_000).toISOString();

    const notifications: GhNotification[] = [];
    let url: string | null = `${API}/notifications?all=true&per_page=50&since=${
      encodeURIComponent(since)
    }`;
    let lastModified = c.lastModified;
    for (let page = 0; url && page < MAX_PAGES; page++) {
      const res = await gh(
        url,
        page === 0 && c.lastModified ? { "If-Modified-Since": c.lastModified } : {},
      );
      if (res.status === 304) {
        await res.body?.cancel();
        return { observations: [], cursor: { ...c, me }, self };
      }
      await check(res, "notifications");
      if (page === 0) lastModified = res.headers.get("last-modified") ?? lastModified;
      notifications.push(...await res.json() as GhNotification[]);
      url = nextLink(res.headers.get("link"));
    }

    // Newest first, so the latest-comment budget goes to what changed most recently. Without the
    // comment the tide can't tell what's being asked, so the budget is generous.
    notifications.sort((a, b) => b.updated_at.localeCompare(a.updated_at));
    const latest = new Map<string, GhLatest | null>();
    const toFetch = notifications.filter((n) => n.subject.latest_comment_url)
      .slice(0, MAX_LATEST_FETCHES);
    for (let i = 0; i < toFetch.length; i += FETCH_CONCURRENCY) {
      await Promise.all(
        toFetch.slice(i, i + FETCH_CONCURRENCY).map(async (n) => {
          latest.set(n.id, await fetchLatest(gh, n.subject.latest_comment_url!, ctx));
        }),
      );
    }
    const observations: Observation[] = notifications.map((n) =>
      notificationToObservation(n, latest.get(n.id), me)
    );

    const newest = notifications[0]?.updated_at;
    const nextSince = newest
      ? new Date(Math.max(Date.parse(since), Date.parse(newest) - OVERLAP_MS)).toISOString()
      : since;
    return { observations, cursor: { me, since: nextSince, lastModified }, self };
  },
};

export default core;

type Gh = (url: string, extra?: Record<string, string>) => Promise<Response>;

async function whoAmI(gh: Gh): Promise<string> {
  const res = await gh(`${API}/user`);
  await check(res, "user");
  return ((await res.json()) as { login: string }).login;
}

async function fetchLatest(gh: Gh, url: string, ctx: Ctx): Promise<GhLatest | null> {
  if (!url.startsWith(`${API}/`)) return null;
  try {
    const res = await gh(url);
    if (!res.ok) {
      await res.body?.cancel();
      return null;
    }
    const json = await res.json() as {
      user?: { login?: string };
      author?: { login?: string };
      body?: string | null;
      html_url?: string;
    };
    return {
      author: json.user?.login ?? json.author?.login ?? null,
      body: json.body ?? null,
      url: json.html_url ?? null,
    };
  } catch (e) {
    ctx.log.debug(`couldn't fetch ${url}: ${e}`);
    return null;
  }
}

async function check(res: Response, what: string): Promise<void> {
  if (res.ok) return;
  const body = await res.text().catch(() => "");
  if (res.status === 401) throw new Error("GitHub rejected the token (401). Set a new one.");
  if (res.status === 403 && res.headers.get("x-ratelimit-remaining") === "0") {
    const reset = Number(res.headers.get("x-ratelimit-reset")) * 1000;
    throw new Error(`GitHub rate limit hit; resets at ${new Date(reset).toISOString()}`);
  }
  throw new Error(`GitHub ${what} request failed: ${res.status} ${body.slice(0, 200)}`);
}
