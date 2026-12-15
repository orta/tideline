// git.pushes: the user's pushes from repositories under the folders they chose, read from git's
// own logs. A successful push moves the remote-tracking branch and logs "update by push" in
// .git/logs/refs/remotes/<remote>/<branch>, whatever pushed (the CLI, an editor, GitHub Desktop)
// and whatever hooks the repo has. No hooks to install, no git config to change.
//
// The daemon serves this itself on every platform: it needs nothing but files and `git`. A
// current can't read outside its own folder or run programs, and shouldn't: a repo's git config
// can run commands. What crosses is a projection: repo and branch names, the host and owner/repo
// of the remote (never its URL, which may hold a token), and the user's own commit messages.
// Never diffs, file names or anyone else's commits.

import { basename, dirname, isAbsolute, join, resolve } from "@std/path";

export interface GitCommit {
  sha: string;
  /** Author time, ms. */
  at: number;
  subject: string;
  body: string;
}

export interface GitPush {
  /** The repository's folder name. */
  repo: string;
  /** owner/repo on the remote's host, when the remote URL says. */
  slug: string | null;
  /** The remote's host, e.g. github.com. */
  host: string | null;
  remote: string;
  branch: string;
  /** When the push landed, ms. */
  at: number;
  /** The remote branch before the push; null for a new branch. */
  before: string | null;
  after: string;
  /** The user's own commits the push carried, newest first, without merges. */
  commits: GitCommit[];
  /** The user's commits left out over the cap. */
  more: number;
}

export interface GitPushes {
  pushes: GitPush[];
  /** Who pushed, from the newest push's log entry. */
  self: { name: string; email: string } | null;
  folders: string[];
  repos: number;
}

export interface GitRepo {
  name: string;
  /** The common git directory: shared by a repo's worktrees, so each repo is read once. */
  gitDir: string;
}

const ZERO = /^0+$/;
const MAX_DEPTH = 3;
const MAX_DIRS = 20_000;
const MAX_LOOKBACK_MS = 14 * 86_400_000;
const MAX_PUSHES = 200;
const MAX_COMMITS = 20;
const MAX_BODY = 1200;
const REFLOG_TAIL_BYTES = 256 * 1024;
const GIT_TIMEOUT_MS = 10_000;
const REPO_CACHE_MS = 5 * 60_000;
const SKIP_DIRS = new Set([
  "node_modules",
  "Pods",
  "DerivedData",
  "vendor",
  "target",
  "build",
  "dist",
  "Library",
]);

/**
 * Reflog line: old new Name <email> seconds tz<TAB>message. The message is git's own, never
 * translated.
 */
const REFLOG_LINE = /^([0-9a-f]{40,64}) ([0-9a-f]{40,64}) (.*?) <([^>]*)> (\d+) [+-]\d{4}\t(.*)$/;

// ---- finding repositories ------------------------------------------------------------------

let repoCache: { key: string; at: number; repos: GitRepo[] } | null = null;

/**
 * Repositories in (or at) the folders, up to three levels down. Doesn't look inside a repository
 * or a hidden folder. A worktree counts as the repository it belongs to.
 */
export async function findRepos(folders: string[], opts: { fresh?: boolean } = {}): Promise<
  GitRepo[]
> {
  const key = folders.join("\n");
  if (!opts.fresh && repoCache?.key === key && Date.now() - repoCache.at < REPO_CACHE_MS) {
    return repoCache.repos;
  }
  const seen = new Map<string, GitRepo>();
  let visited = 0;

  const visit = async (dir: string, depth: number): Promise<void> => {
    if (++visited > MAX_DIRS) return;
    const repo = await repoAt(dir);
    if (repo) {
      const real = await Deno.realPath(repo.gitDir).catch(() => repo.gitDir);
      if (!seen.has(real)) seen.set(real, { ...repo, gitDir: real });
      return;
    }
    if (depth >= MAX_DEPTH) return;
    let entries: Deno.DirEntry[];
    try {
      entries = await Array.fromAsync(Deno.readDir(dir));
    } catch {
      return; // gone, or not ours to read
    }
    entries.sort((a, b) => a.name.localeCompare(b.name));
    for (const e of entries) {
      if (!e.isDirectory || e.name.startsWith(".") || SKIP_DIRS.has(e.name)) continue;
      await visit(join(dir, e.name), depth + 1);
    }
  };
  for (const folder of folders) await visit(folder, 0);

  const repos = [...seen.values()].sort((a, b) => a.name.localeCompare(b.name));
  repoCache = { key, at: Date.now(), repos };
  return repos;
}

async function repoAt(dir: string): Promise<GitRepo | null> {
  const dotGit = join(dir, ".git");
  let info: Deno.FileInfo;
  try {
    info = await Deno.lstat(dotGit);
  } catch {
    return null;
  }
  if (info.isDirectory) return { name: basename(dir), gitDir: dotGit };
  if (!info.isFile) return null;
  // A worktree or submodule: ".git" names the real git directory.
  const text = await Deno.readTextFile(dotGit).catch(() => "");
  const m = text.match(/^gitdir:\s*(.+?)\s*$/m);
  if (!m) return null;
  const gitDir = isAbsolute(m[1]) ? m[1] : resolve(dir, m[1]);
  const common = (await Deno.readTextFile(join(gitDir, "commondir")).catch(() => "")).trim();
  if (!common) return { name: basename(dir), gitDir };
  const commonDir = isAbsolute(common) ? common : resolve(gitDir, common);
  return { name: repoName(commonDir), gitDir: commonDir };
}

function repoName(gitDir: string): string {
  const base = basename(gitDir);
  return base === ".git" ? basename(dirname(gitDir)) : base.replace(/\.git$/, "");
}

// ---- reading pushes ------------------------------------------------------------------------

interface LoggedPush {
  remote: string;
  branch: string;
  before: string | null;
  after: string;
  at: number;
  name: string;
  email: string;
}

/** One move of a remote-tracking branch, from its log: a push, a fetch, a pull. */
interface RefMove {
  at: number;
  old: string;
  new: string;
}

interface RepoLog {
  pushes: LoggedPush[];
  /** Every move since `sinceMs` of each remote-tracking branch (e.g. "origin/main") that moved. */
  moves: Map<string, RefMove[]>;
}

/**
 * Every "update by push" in a repository's remote-tracking logs since `sinceMs`, and how each
 * remote-tracking branch that moved since then moved.
 */
export async function loggedPushes(gitDir: string, sinceMs: number): Promise<RepoLog> {
  const root = join(gitDir, "logs", "refs", "remotes");
  const pushes: LoggedPush[] = [];
  const moves = new Map<string, RefMove[]>();
  const walk = async (dir: string, ref: string[]): Promise<void> => {
    let entries: Deno.DirEntry[];
    try {
      entries = await Array.fromAsync(Deno.readDir(dir));
    } catch {
      return;
    }
    for (const e of entries) {
      const path = join(dir, e.name);
      if (e.isDirectory) {
        await walk(path, [...ref, e.name]);
        continue;
      }
      if (!e.isFile || ref.length === 0) continue;
      const stat = await Deno.stat(path).catch(() => null);
      if (!stat?.mtime || stat.mtime.getTime() < sinceMs) continue;
      const [remote, ...rest] = [...ref, e.name];
      const branch = rest.join("/");
      if (branch === "HEAD") continue;
      const history: RefMove[] = [];
      for (const line of (await readTail(path, stat.size)).split("\n")) {
        const m = line.match(REFLOG_LINE);
        if (!m) continue;
        const at = Number(m[5]) * 1000;
        history.push({ at, old: m[1], new: m[2] });
        if (m[6] !== "update by push" || ZERO.test(m[2]) || at < sinceMs) continue;
        pushes.push({
          remote,
          branch,
          before: ZERO.test(m[1]) ? null : m[1],
          after: m[2],
          at,
          name: m[3],
          email: m[4],
        });
      }
      moves.set(`${remote}/${branch}`, history);
    }
  };
  await walk(root, []);
  return { pushes, moves };
}

async function readTail(path: string, size: number): Promise<string> {
  if (size <= REFLOG_TAIL_BYTES) return await Deno.readTextFile(path).catch(() => "");
  using f = await Deno.open(path);
  await f.seek(size - REFLOG_TAIL_BYTES, Deno.SeekMode.Start);
  const buf = new Uint8Array(REFLOG_TAIL_BYTES);
  const n = (await f.read(buf)) ?? 0;
  const text = new TextDecoder().decode(buf.subarray(0, n));
  return text.slice(text.indexOf("\n") + 1); // drop the partial first line
}

/** Runs git against a git directory. Null when it fails: a broken repo is skipped, not fatal. */
async function git(gitDir: string, args: string[]): Promise<string | null> {
  try {
    const out = await new Deno.Command("git", {
      args: ["--no-pager", `--git-dir=${gitDir}`, "-c", "log.showSignature=false", ...args],
      env: { GIT_TERMINAL_PROMPT: "0", GIT_OPTIONAL_LOCKS: "0" },
      stdin: "null",
      stdout: "piped",
      stderr: "null",
      signal: AbortSignal.timeout(GIT_TIMEOUT_MS),
    }).output();
    return out.success ? new TextDecoder().decode(out.stdout) : null;
  } catch {
    return null;
  }
}

/** Host and owner/repo from a remote URL. Credentials and anything else in it are dropped. */
export function parseRemote(url: string): { host: string | null; slug: string | null } {
  const u = url.trim();
  let host: string | null = null;
  let path = "";
  const scp = u.match(/^(?:[^@/\s]+@)?([^:/\s]+):(?!\/\/)(.+)$/); // git@github.com:owner/repo.git
  if (/^[a-z][a-z0-9+.-]*:\/\//i.test(u)) {
    try {
      const parsed = new URL(u);
      host = parsed.hostname || null;
      path = parsed.pathname;
    } catch {
      return { host: null, slug: null };
    }
  } else if (scp) {
    host = scp[1];
    path = scp[2];
  } else {
    return { host: null, slug: null }; // a local path
  }
  const parts = path.replace(/^\/+|\/+$/g, "").replace(/\.git$/, "").split("/").filter(Boolean);
  const slug = parts.length >= 2 ? parts.slice(-2).join("/") : null;
  const clean = (
    s: string | null,
  ) => (s && /^[\w.-]+(\/[\w.-]+)?$/.test(s) ? s.toLowerCase() : null);
  return { host: clean(host), slug: slug && /^[\w.-]+\/[\w.-]+$/.test(slug) ? slug : null };
}

async function remoteUrls(gitDir: string): Promise<Map<string, string>> {
  const out = await git(gitDir, ["config", "--get-regexp", "^remote\\..*\\.url$"]);
  const urls = new Map<string, string>();
  for (const line of (out ?? "").split("\n")) {
    const m = line.match(/^remote\.(.+)\.url (.+)$/);
    if (m && !urls.has(m[1])) urls.set(m[1], m[2]);
  }
  return urls;
}

/**
 * The pusher's own commits in a push, newest first: what it added that no branch on the remote
 * already had at that moment. A rebase onto main or a merge from it brings main's commits along,
 * and a deploy branch only repeats main; neither is new work.
 *
 * "At that moment", not now: read a few minutes late, a branch rebased since would otherwise
 * swallow the commits main's push brought. Branches that haven't moved since the push are as they
 * were (`--remotes`); those that have are taken back to where their logs say they were. Moves in
 * the same second as the push count as after it, so a tie shows commits twice rather than never.
 */
async function pushedCommits(
  gitDir: string,
  push: LoggedPush,
  moves: Map<string, RefMove[]>,
): Promise<{ commits: GitCommit[]; more: number }> {
  const self = `${push.remote}/${push.branch}`;
  // The remote's HEAD names its default branch, which is counted on its own like any other.
  const moved = [self, `${push.remote}/HEAD`];
  const then: string[] = push.before ? [push.before] : [];
  for (const [ref, history] of moves) {
    if (ref === self) continue;
    const since = history.filter((m) => m.at >= push.at);
    if (since.length === 0) continue;
    moved.push(ref);
    const prior = history.filter((m) => m.at < push.at).at(-1);
    const tip = prior ? prior.new : since[0].old; // all zeros: it didn't exist yet
    if (!ZERO.test(tip)) then.push(tip);
  }
  const out = await git(gitDir, [
    "log",
    "--no-merges",
    "--no-show-signature",
    // A tip that's gone (force-pushed over, then collected) is skipped rather than fatal.
    "--ignore-missing",
    "-F",
    `--author=<${push.email}>`,
    `-n${MAX_COMMITS + 30}`,
    "--format=%H%x1f%at%x1f%s%x1f%b%x1e",
    push.after,
    ...then.map((t) => `^${t}`),
    "--not",
    ...moved.map((r) => `--exclude=${r}`),
    "--remotes",
    "--",
  ]);
  if (out === null) return { commits: [], more: 0 };
  const commits = out.split("\x1e").map((r) => r.replace(/^\n/, "")).filter(Boolean).map((r) => {
    const [sha, at, subject, body] = r.split("\x1f");
    return {
      sha,
      at: Number(at) * 1000,
      subject: (subject ?? "").trim(),
      body: trimBody(body ?? ""),
    };
  });
  return {
    commits: commits.slice(0, MAX_COMMITS),
    more: Math.max(0, commits.length - MAX_COMMITS),
  };
}

const TRAILER =
  /^(co-authored-by|signed-off-by|reviewed-by|acked-by|tested-by|reported-by|suggested-by|helped-by|cc|change-id):\s/i;

/** Drops trailers (Co-Authored-By, Signed-off-by) and caps the length. */
function trimBody(body: string): string {
  const lines = body.trim().split("\n");
  while (lines.length && (TRAILER.test(lines.at(-1)!.trim()) || !lines.at(-1)!.trim())) {
    lines.pop();
  }
  const text = lines.join("\n").trim();
  return text.length > MAX_BODY ? `${text.slice(0, MAX_BODY - 1)}…` : text;
}

/** The user's pushes since `sinceMs` from repositories in `folders`, oldest first. */
export async function gitPushes(
  folders: string[],
  params: { sinceMs?: number; limit?: number } = {},
  now = Date.now(),
): Promise<GitPushes> {
  const floor = now - MAX_LOOKBACK_MS;
  const sinceMs = Math.max(floor, Number(params.sinceMs) || floor);
  const limit = Math.min(MAX_PUSHES, Math.max(1, Number(params.limit) || MAX_PUSHES));
  const repos = await findRepos(folders);

  const found: { repo: GitRepo; push: LoggedPush }[] = [];
  const logs = new Map<string, RepoLog>();
  for (const repo of repos) {
    const log = await loggedPushes(repo.gitDir, sinceMs);
    logs.set(repo.gitDir, log);
    for (const push of log.pushes) found.push({ repo, push });
  }
  found.sort((a, b) => a.push.at - b.push.at);
  const chosen = found.slice(-limit);

  const urls = new Map<string, Map<string, string>>();
  const pushes: GitPush[] = [];
  for (const { repo, push } of chosen) {
    if (!urls.has(repo.gitDir)) urls.set(repo.gitDir, await remoteUrls(repo.gitDir));
    const url = urls.get(repo.gitDir)!.get(push.remote);
    const { host, slug } = url ? parseRemote(url) : { host: null, slug: null };
    const { commits, more } = await pushedCommits(repo.gitDir, push, logs.get(repo.gitDir)!.moves);
    pushes.push({
      repo: repo.name,
      slug,
      host,
      remote: push.remote,
      branch: push.branch,
      at: push.at,
      before: push.before,
      after: push.after,
      commits,
      more,
    });
  }
  const newest = found.at(-1)?.push;
  return {
    pushes,
    self: newest ? { name: newest.name, email: newest.email } : null,
    folders,
    repos: repos.length,
  };
}
