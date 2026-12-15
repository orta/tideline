// Turns what git.pushes sends (daemon/native/git.ts) into observations: one per push, carrying
// the user's own commit messages so the tide can tell what the push finished.

import type { IdentityRef, Observation } from "@tideline/sdk";
import { redactCode } from "@tideline/sdk";

export interface GitCommit {
  sha: string;
  at: number;
  subject: string;
  body: string;
}

export interface GitPush {
  repo: string;
  slug: string | null;
  host: string | null;
  remote: string;
  branch: string;
  at: number;
  before: string | null;
  after: string;
  /** Newest first. */
  commits: GitCommit[];
  more: number;
}

export interface GitPushes {
  pushes: GitPush[];
  self: { name: string; email: string } | null;
  folders: string[];
  repos: number;
}

const MAX_SUMMARY = 400;
const MAX_TEXT = 1000;

/** Identifies one push, for the cursor. */
export function pushKey(p: GitPush): string {
  return `${p.repo}|${p.remote}/${p.branch}|${p.after}|${p.at}`;
}

/** owner/repo when the remote says, else the folder name. */
export function repoLabel(p: GitPush): string {
  return p.slug ?? p.repo;
}

/** Where to see the push: GitHub only, since other hosts lay out their URLs differently. */
export function pushUrl(p: GitPush): string | null {
  if (p.host !== "github.com" || !p.slug) return null;
  const base = `https://github.com/${p.slug}`;
  if (p.commits.length === 1 && p.more === 0) return `${base}/commit/${p.commits[0].sha}`;
  if (p.before) return `${base}/compare/${p.before.slice(0, 12)}...${p.after.slice(0, 12)}`;
  return `${base}/commits/${p.branch.split("/").map(encodeURIComponent).join("/")}`;
}

export function selfIdentity(self: GitPushes["self"]): IdentityRef | null {
  if (!self?.email) return null;
  return {
    system: "git",
    handle: self.email.toLowerCase(),
    ...(self.name ? { name: self.name } : {}),
  };
}

function commitText(c: GitCommit): string {
  const text = redactCode(c.body ? `${c.subject}\n\n${c.body}` : c.subject).trim();
  return text.length > MAX_TEXT ? `${text.slice(0, MAX_TEXT - 1)}…` : text;
}

/** One observation per push that carried commits of the user's. */
export function toObservations(batch: GitPushes, pushes: GitPush[]): Observation[] {
  const me = selfIdentity(batch.self);
  const out: Observation[] = [];
  for (const p of pushes) {
    if (p.commits.length === 0) continue; // nothing of theirs: a branch pointed at old work
    const n = p.commits.length + p.more;
    const where = p.host && p.slug ? `${p.host}/${p.slug}` : `local/${p.repo.replace(/\s+/g, "-")}`;
    const subjects = p.commits.map((c) => `"${redactCode(c.subject)}"`).join("; ");
    let summary = `You pushed ${n} commit${n === 1 ? "" : "s"} to ${p.branch} in ${
      repoLabel(p)
    }: ${subjects}`;
    if (summary.length > MAX_SUMMARY) summary = `${summary.slice(0, MAX_SUMMARY - 1)}…`;
    out.push({
      sourceRef: `git:${where}:${p.branch}`,
      kind: "push",
      occurredAt: new Date(p.at).toISOString(),
      actors: me ? [me] : [],
      summary,
      payload: {
        repo: repoLabel(p),
        branch: p.branch,
        remote: p.remote,
        newBranch: p.before === null,
        commits: n,
        url: pushUrl(p),
        // Oldest first, like every current's messages.
        messages: [...p.commits].reverse().map((c) => ({
          from: "you",
          at: new Date(c.at).toISOString(),
          sha: c.sha.slice(0, 12),
          text: commitText(c),
        })),
      },
    });
  }
  return out;
}
