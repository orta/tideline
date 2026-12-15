// GitHub current, core. Reads the notifications API: one endpoint that covers review requests,
// mentions, assignments and replies, each tagged with a `reason` that becomes the observation kind.
// Read-only: GET requests never mark notifications as read. The user's own comments and reviews
// move a thread's updated_at too, so they arrive as notifications like anyone else's.

import type { Ctx, CurrentCore, Cursor, Observation, PollResult } from "@tideline/sdk";
import {
  type GhLatest,
  type GhNotification,
  type GhState,
  type GhYours,
  issueUrlFor,
  labelsOf,
  nextLink,
  notificationToObservation,
  reviewRequestedOf,
  stateOf,
  yourReviewOf,
} from "./map.ts";

const API = "https://api.github.com";
const FIRST_RUN_LOOKBACK_DAYS = 2;
const MAX_PAGES = 5;
/**
 * Threads fetched per poll: the latest comment, the issue or PR (labels, review requests) and a
 * PR's reviews. Up to three requests each.
 */
const MAX_THREAD_FETCHES = 100;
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
        return { observations: [], cursor: { me, since, lastModified }, self };
      }
      await check(res, "notifications");
      if (page === 0) lastModified = res.headers.get("last-modified") ?? lastModified;
      notifications.push(...await res.json() as GhNotification[]);
      url = nextLink(res.headers.get("link"));
    }

    // Newest first, so the fetch budget goes to what changed most recently. Without the comment
    // the tide can't tell what's being asked, so the budget is generous.
    notifications.sort((a, b) => b.updated_at.localeCompare(a.updated_at));
    const threads = new Map<string, Thread>();
    const toFetch = notifications.filter((n) => n.subject.latest_comment_url || issueUrlFor(n))
      .slice(0, MAX_THREAD_FETCHES);
    for (let i = 0; i < toFetch.length; i += FETCH_CONCURRENCY) {
      await Promise.all(
        toFetch.slice(i, i + FETCH_CONCURRENCY).map(async (n) => {
          threads.set(n.id, await fetchThread(gh, n, me, ctx));
        }),
      );
    }
    const observations: Observation[] = notifications.map((n) => {
      const thread = threads.get(n.id);
      return notificationToObservation(n, thread?.latest, me, thread ?? {});
    });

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

interface Thread {
  latest: GhLatest | null;
  /** The issue's or PR's labels; null when it isn't one or couldn't be read. */
  labels: string[] | null;
  /** Open, closed or merged; null when it isn't an issue or PR or couldn't be read. */
  state: GhState | null;
  yours: GhYours;
}

/**
 * The latest comment, the issue or PR (labels, state, whether a review is still requested) and a PR's
 * reviews. With no comments yet GitHub points the latest comment at the issue or PR itself, so
 * that's one request, not two.
 */
async function fetchThread(gh: Gh, n: GhNotification, me: string, ctx: Ctx): Promise<Thread> {
  const issueUrl = issueUrlFor(n);
  const latestUrl = n.subject.latest_comment_url;
  const latestIsIssue = !!latestUrl && latestUrl === issueUrl;
  const [issue, comment, reviews] = await Promise.all([
    issueUrl ? fetchJson(gh, issueUrl, ctx) : null,
    latestUrl && !latestIsIssue ? fetchJson(gh, latestUrl, ctx) : null,
    issueUrl?.includes("/pulls/") ? fetchJson(gh, `${issueUrl}/reviews?per_page=100`, ctx) : null,
  ]);
  const latest = latestIsIssue ? issue : comment;
  return {
    latest: latest ? toLatest(latest, latestIsIssue) : null,
    labels: issue ? labelsOf(issue) : null,
    state: issue ? stateOf(issue) : null,
    yours: {
      review: yourReviewOf(reviews, me),
      requested: issue ? reviewRequestedOf(issue, me) : null,
    },
  };
}

function toLatest(json: unknown, isIssue: boolean): GhLatest {
  const j = json as {
    user?: { login?: string };
    author?: { login?: string };
    body?: string | null;
    html_url?: string;
    created_at?: string;
    updated_at?: string;
  };
  return {
    author: j.user?.login ?? j.author?.login ?? null,
    body: j.body ?? null,
    url: j.html_url ?? null,
    // An issue's updated_at moves with every comment and review, including the user's own.
    at: (isIssue ? j.created_at : j.updated_at ?? j.created_at) ?? null,
  };
}

async function fetchJson(gh: Gh, url: string, ctx: Ctx): Promise<unknown | null> {
  if (!url.startsWith(`${API}/`)) return null;
  try {
    const res = await gh(url);
    if (!res.ok) {
      await res.body?.cancel();
      return null;
    }
    return await res.json();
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
