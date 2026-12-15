import type { IdentityRef, Observation } from "@tideline/sdk";
import { readBotReview, stripBotStatus } from "./review.ts";

/** The parts of GET /notifications this current uses. */
export interface GhNotification {
  id: string;
  reason: string;
  updated_at: string;
  subject: {
    title: string;
    url: string | null;
    latest_comment_url: string | null;
    type: string; // PullRequest | Issue | Release | Discussion | CheckSuite | Commit | ...
  };
  repository: { full_name: string; html_url: string };
}

/** The latest comment, or the PR/issue itself when nobody has commented yet. */
export interface GhLatest {
  author: string | null;
  body: string | null;
  url: string | null;
  /** When it was last written: a comment's last edit, or when the issue or PR was opened. */
  at?: string | null;
}

/** What the user has done on a thread that its notification doesn't show. */
export interface GhYours {
  /** The user's latest submitted review of the PR. */
  review: { state: string; at: string } | null;
  /** Whether a review is still requested from the user; null when unknown. */
  requested: boolean | null;
}

/** How the user has dealt with a thread's latest activity. */
export type Answer = "approved" | "reviewed" | "thumbs_up";

/** Whether an issue or PR is still open. */
export type GhState = "open" | "closed" | "merged";

const BODY_LIMIT = 600;
const MAX_LABELS = 20;
const REVIEW_SLACK_MS = 60_000;

/** The API URL of the issue or PR a notification is about; null for releases, CI and the rest. */
export function issueUrlFor(n: GhNotification): string | null {
  const url = n.subject.url;
  return url && /^https:\/\/api\.github\.com\/repos\/[^/]+\/[^/]+\/(pulls|issues)\/\d+$/.test(url)
    ? url
    : null;
}

/**
 * Whether an issue or PR is open, closed or merged, from GET /pulls/<n> (`merged`) or
 * GET /issues/<n> (`pull_request.merged_at`); null when the JSON doesn't say.
 */
export function stateOf(json: unknown): GhState | null {
  const j = json as {
    state?: unknown;
    merged?: unknown;
    merged_at?: unknown;
    pull_request?: { merged_at?: unknown } | null;
  } | null;
  if (j?.state === "open") return "open";
  if (j?.state !== "closed") return null;
  return j.merged === true || !!j.merged_at || !!j.pull_request?.merged_at ? "merged" : "closed";
}

/** The label names on an issue or PR as the API returns it; null when it has no labels field. */
export function labelsOf(json: unknown): string[] | null {
  const labels = (json as { labels?: unknown } | null)?.labels;
  if (!Array.isArray(labels)) return null;
  const names = labels
    .map((l) => typeof l === "string" ? l : (l as { name?: unknown } | null)?.name)
    .filter((name): name is string => typeof name === "string")
    .map((name) => name.trim())
    .filter(Boolean);
  return [...new Set(names)].slice(0, MAX_LABELS);
}

/** The user's latest submitted (not pending or dismissed) review in a PR's reviews list. */
export function yourReviewOf(json: unknown, me: string): GhYours["review"] {
  if (!Array.isArray(json)) return null;
  const lowerMe = me.toLowerCase();
  let best: GhYours["review"] = null;
  for (const r of json as { user?: { login?: string }; state?: string; submitted_at?: string }[]) {
    if (r?.user?.login?.toLowerCase() !== lowerMe) continue;
    if (!r.state || !["APPROVED", "CHANGES_REQUESTED", "COMMENTED"].includes(r.state)) continue;
    if (typeof r.submitted_at !== "string" || Number.isNaN(Date.parse(r.submitted_at))) continue;
    if (!best || Date.parse(r.submitted_at) > Date.parse(best.at)) {
      best = { state: r.state, at: r.submitted_at };
    }
  }
  return best;
}

/** Whether a PR still asks the user for a review; null when the JSON isn't a PR. */
export function reviewRequestedOf(json: unknown, me: string): boolean | null {
  const reviewers = (json as { requested_reviewers?: unknown } | null)?.requested_reviewers;
  if (!Array.isArray(reviewers)) return null;
  const lowerMe = me.toLowerCase();
  return reviewers.some((r) => (r as { login?: string } | null)?.login?.toLowerCase() === lowerMe);
}

/** A comment with a thumbs up in it: 👍 in any skin tone, :+1:, or a bare +1. */
export function hasThumbsUp(body: string): boolean {
  return /👍|:\+1:|:thumbsup:/u.test(body) || /^\s*\+1\s*[.!]*\s*$/.test(body);
}

/**
 * How the user has dealt with the latest activity, if they have: a comment of theirs with a 👍 in
 * it, or a review submitted since that GitHub hasn't asked them to redo. Either means the thread
 * needs nothing more from them for now. A reply without a 👍 isn't an answer: it may say "I'll
 * look later".
 */
export function answerOf(
  latest: GhLatest | null | undefined,
  yours: GhYours | null | undefined,
  me: string | undefined,
): Answer | null {
  if (me && latest?.author?.toLowerCase() === me.toLowerCase() && hasThumbsUp(latest.body ?? "")) {
    return "thumbs_up";
  }
  // A re-requested review isn't answered by the old one; unknown counts as still requested.
  const review = yours?.review;
  if (!review || yours?.requested !== false) return null;
  // A review with a body can itself be the latest comment, written a moment apart from it.
  const latestAt = latest?.at ? Date.parse(latest.at) : NaN;
  if (!Number.isNaN(latestAt) && Date.parse(review.at) + REVIEW_SLACK_MS < latestAt) return null;
  return review.state === "APPROVED" ? "approved" : "reviewed";
}

const ANSWERED: Record<Answer, string> = {
  approved: "you approved it",
  reviewed: "you reviewed it",
  thumbs_up: "you replied with a 👍",
};

/** github:pr/owner/repo#12, github:issue/owner/repo#3, ... Stable across polls of the same thread. */
export function sourceRefFor(n: GhNotification): string {
  const m = n.subject.url?.match(
    /^https:\/\/api\.github\.com\/repos\/([^/]+\/[^/]+)\/(pulls|issues|releases|commits)\/([^/?#]+)$/,
  );
  if (m) {
    const [, repo, kind, id] = m;
    if (kind === "pulls") return `github:pr/${repo}#${id}`;
    if (kind === "issues") return `github:issue/${repo}#${id}`;
    if (kind === "releases") return `github:release/${repo}/${id}`;
    return `github:commit/${repo}@${id}`;
  }
  return `github:thread/${n.id}`;
}

export function htmlUrlFor(n: GhNotification, latest?: GhLatest | null): string {
  if (latest?.url?.startsWith("https://github.com/")) return latest.url;
  const m = n.subject.url?.match(
    /^https:\/\/api\.github\.com\/repos\/([^/]+\/[^/]+)\/(pulls|issues)\/(\d+)$/,
  );
  if (m) return `https://github.com/${m[1]}/${m[2] === "pulls" ? "pull" : "issues"}/${m[3]}`;
  return n.repository.html_url;
}

function numberFrom(ref: string): string {
  const m = ref.match(/#(\d+)$/);
  return m ? `#${m[1]}` : "";
}

/**
 * `thread.labels` are the issue's or PR's, as of this poll. Left out of the payload when unknown
 * (not an issue or PR, or past the fetch budget), so an older observation's labels still count.
 * `thread.yours` is what the user has done there, which becomes `answered`.
 */
export function notificationToObservation(
  n: GhNotification,
  latest?: GhLatest | null,
  me?: string,
  thread: { labels?: string[] | null; yours?: GhYours | null; state?: GhState | null } = {},
): Observation {
  const { labels, yours, state } = thread;
  const sourceRef = sourceRefFor(n);
  const actors: IdentityRef[] = latest?.author ? [{ system: "github", handle: latest.author }] : [];
  const raw = latest?.body ?? "";
  const review = readBotReview(latest?.author, raw);
  // A bot's status line ("Claude finished @orta's task") mentions the user without asking anything.
  const body = (/\[bot\]$/i.test(latest?.author ?? "") ? stripBotStatus(raw) : raw)
    .replace(/\s+/g, " ").trim();
  const answered = answerOf(latest, yours, me);
  const lowerMe = me?.toLowerCase();
  // GitHub's reason says why you follow the thread and sticks for later activity, so say plainly
  // whether this latest activity is yours and whether it actually @-mentions you.
  const latestByYou = !!lowerMe && latest?.author?.toLowerCase() === lowerMe;
  const mentionsYou = lowerMe && body
    ? new RegExp(`@${lowerMe.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")}\\b`, "i").test(body)
    : null;
  const quote = (text: string) => `"${text.slice(0, 140)}${text.length > 140 ? "…" : ""}"`;
  const snippet = review
    ? ` — ${latest?.author} reviewed: ${
      review.critical ? `critical: ${quote(review.critical)}` : "no critical findings"
    }`
    : body
    ? ` — ${latest?.author ?? "someone"}: ${quote(body)}`
    : "";
  return {
    sourceRef,
    kind: n.reason.toLowerCase().replace(/[^a-z0-9_.-]/g, "_").slice(0, 64) || "unknown",
    occurredAt: n.updated_at,
    actors,
    summary: `${n.reason}: ${n.subject.title} (${n.repository.full_name}${
      numberFrom(sourceRef)
    })${snippet}${state && state !== "open" ? ` · ${state}` : ""}${
      answered ? ` · ${ANSWERED[answered]}` : ""
    }`
      .slice(0, 1000),
    payload: {
      threadId: n.id,
      reason: n.reason,
      type: n.subject.type,
      title: n.subject.title,
      repo: n.repository.full_name,
      url: htmlUrlFor(n, latest),
      latestByYou,
      mentionsYou,
      ...(labels ? { labels } : {}),
      ...(state ? { state } : {}),
      ...(answered ? { answered } : {}),
      latest: latest?.author || body
        ? {
          author: latest?.author ?? null,
          ...(latest?.at ? { at: latest.at } : {}),
          body: body.length > BODY_LIMIT ? body.slice(0, BODY_LIMIT) + "…" : body,
          ...(review ? { review } : {}),
        }
        : null,
    },
  };
}

/** Parses a Link header's rel="next". */
export function nextLink(header: string | null): string | null {
  if (!header) return null;
  for (const part of header.split(",")) {
    const m = part.match(/<([^>]+)>;\s*rel="next"/);
    if (m) return m[1];
  }
  return null;
}
