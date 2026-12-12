import type { IdentityRef, Observation } from "@tideline/sdk";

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
}

const BODY_LIMIT = 600;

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

export function notificationToObservation(
  n: GhNotification,
  latest?: GhLatest | null,
  me?: string,
): Observation {
  const sourceRef = sourceRefFor(n);
  const actors: IdentityRef[] = latest?.author ? [{ system: "github", handle: latest.author }] : [];
  const body = latest?.body?.replace(/\s+/g, " ").trim() ?? "";
  const lowerMe = me?.toLowerCase();
  // GitHub's reason says why you follow the thread and sticks for later activity, so say plainly
  // whether this latest activity is yours and whether it actually @-mentions you.
  const latestByYou = !!lowerMe && latest?.author?.toLowerCase() === lowerMe;
  const mentionsYou = lowerMe && body
    ? new RegExp(`@${lowerMe.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")}\\b`, "i").test(body)
    : null;
  const snippet = body
    ? ` — ${latest?.author ?? "someone"}: "${body.slice(0, 140)}${body.length > 140 ? "…" : ""}"`
    : "";
  return {
    sourceRef,
    kind: n.reason.toLowerCase().replace(/[^a-z0-9_.-]/g, "_").slice(0, 64) || "unknown",
    occurredAt: n.updated_at,
    actors,
    summary: `${n.reason}: ${n.subject.title} (${n.repository.full_name}${
      numberFrom(sourceRef)
    })${snippet}`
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
      latest: latest?.author || body
        ? {
          author: latest?.author ?? null,
          body: body.length > BODY_LIMIT ? body.slice(0, BODY_LIMIT) + "…" : body,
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
