import { assert, assertEquals, assertMatch, assertRejects } from "@std/assert";
import { fromFileUrl, join } from "@std/path";
import type { Logger } from "@tideline/sdk";
import { Tideline } from "../daemon/app.ts";
import { gitFolders, setGitFolders } from "../daemon/config.ts";
import { installBundled } from "../daemon/host/install.ts";
import { findRepos, gitPushes, parseRemote } from "../daemon/native/git.ts";
import { resolvePaths } from "../daemon/paths.ts";
import { FakeBackend } from "../daemon/tide/fake.ts";
import { runTide } from "../daemon/tide/tide.ts";
import type { TideInput } from "../daemon/tide/types.ts";
import { itemContext, lineEntry } from "../daemon/views.ts";
import { type GitPush, pushUrl, toObservations } from "../currents/git/core/map.ts";
import { memStore, NOW, obs } from "./helpers.ts";

const silent: Logger = { debug() {}, info() {}, warn() {}, error() {} };
const ME = "me@example.com";

/** Each git command a minute after the last, in git's logs too, so pushes have an order. */
let clock = Math.floor(Date.now() / 1000) - 3 * 3600;

/** Runs git with no global or system config, so the user's signing or hooks can't interfere. */
async function git(cwd: string, args: string[], env: Record<string, string> = {}) {
  clock += 60;
  const out = await new Deno.Command("git", {
    args: ["-c", "commit.gpgsign=false", "-c", "init.defaultBranch=main", ...args],
    cwd,
    env: {
      GIT_CONFIG_GLOBAL: "/dev/null",
      GIT_CONFIG_NOSYSTEM: "1",
      GIT_AUTHOR_NAME: "Me",
      GIT_AUTHOR_EMAIL: ME,
      GIT_COMMITTER_NAME: "Me",
      GIT_COMMITTER_EMAIL: ME,
      GIT_COMMITTER_DATE: `@${clock} +0000`,
      ...env,
    },
    stdout: "piped",
    stderr: "piped",
  }).output();
  if (!out.success) {
    throw new Error(`git ${args.join(" ")}: ${new TextDecoder().decode(out.stderr)}`);
  }
  return new TextDecoder().decode(out.stdout).trim();
}

/**
 * code/work, a repo pushing to a bare remote.git, with a worktree beside it and a repo inside
 * node_modules that should be ignored.
 */
async function repos(): Promise<{ root: string; code: string; work: string }> {
  const root = await Deno.makeTempDir({ prefix: "tl-git-" });
  const code = join(root, "code");
  const work = join(code, "work");
  await git(root, ["init", "-q", "--bare", "remote.git"]);
  await Deno.mkdir(work, { recursive: true });
  await git(work, ["init", "-q"]);
  await git(work, ["config", "user.name", "Me"]);
  await git(work, ["config", "user.email", ME]);
  await git(work, ["remote", "add", "origin", join(root, "remote.git")]);
  await git(work, ["commit", "-q", "--allow-empty", "-m", "Initial"]);
  await git(work, ["push", "-q", "-u", "origin", "main"]);
  await git(work, ["worktree", "add", "-q", join(code, "work-wt"), "-b", "wt"]);
  await Deno.mkdir(join(code, "node_modules", "pkg"), { recursive: true });
  await git(join(code, "node_modules", "pkg"), ["init", "-q"]);
  return { root, code, work };
}

Deno.test("git.pushes reads the user's own commits from git's push logs", async () => {
  const { code, work } = await repos();
  assertEquals((await findRepos([code], { fresh: true })).map((r) => r.name), ["work"]);
  const subjects = (p: GitPush | undefined) => p?.commits.map((c) => c.subject);
  const find = (pushes: GitPush[], branch: string, isNew: boolean) =>
    pushes.find((p) => p.branch === branch && (p.before === null) === isNew);

  let res = await gitPushes([code]);
  assertEquals(res.repos, 1);
  assertEquals(res.self, { name: "Me", email: ME });
  assertEquals(subjects(find(res.pushes, "main", true)), ["Initial"]);

  await git(work, ["checkout", "-q", "-b", "feat/retry"]);
  await git(work, [
    "commit",
    "-q",
    "--allow-empty",
    "-m",
    "Fix retry on 502",
    "-m",
    "The client gave up after one try.",
    "-m",
    "Co-Authored-By: Someone <someone@example.com>",
  ]);
  await git(work, ["commit", "-q", "--allow-empty", "-m", "Their tweak"], {
    GIT_AUTHOR_EMAIL: "them@example.com",
    GIT_AUTHOR_NAME: "Them",
  });
  await git(work, ["push", "-q", "-u", "origin", "feat/retry"]);

  res = await gitPushes([code]);
  const retry = find(res.pushes, "feat/retry", true)!;
  assertEquals(subjects(retry), ["Fix retry on 502"]); // not theirs
  assertEquals(retry.commits[0].body, "The client gave up after one try."); // no trailers
  assertEquals([retry.slug, retry.host], [null, null]); // a local remote
  // Read again later, main's first push still has its commit, though feat/retry has it now too:
  // other branches count as they were when the push landed.
  assertEquals(subjects(find(res.pushes, "main", true)), ["Initial"]);

  // main moves on; the branch is rebased onto it and force-pushed. Main's commits came along with
  // the rebase but were already on the remote, so only the branch's own work counts.
  await git(work, ["checkout", "-q", "main"]);
  await git(work, ["commit", "-q", "--allow-empty", "-m", "Main change"]);
  await git(work, ["push", "-q", "origin", "main"]);
  await git(work, ["checkout", "-q", "feat/retry"]);
  await git(work, ["rebase", "-q", "main"]);
  await git(work, ["push", "-q", "-f", "origin", "feat/retry"]);
  res = await gitPushes([code]);
  assertEquals(subjects(find(res.pushes, "main", false)), ["Main change"]);
  assertEquals(subjects(find(res.pushes, "feat/retry", false)), ["Fix retry on 502"]);

  // Only pushes since sinceMs; a fetch is not a push.
  await git(work, ["fetch", "-q"]);
  assertEquals((await gitPushes([code], { sinceMs: Date.now() + 60_000 })).pushes, []);
});

Deno.test("remote URLs give host and owner/repo, never credentials", () => {
  assertEquals(parseRemote("git@github.com:acme/app.git"), {
    host: "github.com",
    slug: "acme/app",
  });
  assertEquals(parseRemote("https://orta:ghp_secret@github.com/acme/app.git"), {
    host: "github.com",
    slug: "acme/app",
  });
  assertEquals(parseRemote("ssh://git@github.com/acme/app"), {
    host: "github.com",
    slug: "acme/app",
  });
  assertEquals(parseRemote("https://gitlab.com/group/sub/app.git"), {
    host: "gitlab.com",
    slug: "sub/app",
  });
  assertEquals(parseRemote("/Users/me/remote.git"), { host: null, slug: null });
  assertEquals(parseRemote("../remote.git"), { host: null, slug: null });
});

function push(over: Partial<GitPush> = {}): GitPush {
  return {
    repo: "app",
    slug: "acme/app",
    host: "github.com",
    remote: "origin",
    branch: "orta/fix-retry",
    at: Date.UTC(2026, 11, 12, 10, 0),
    before: "a".repeat(40),
    after: "b".repeat(40),
    commits: [{
      sha: "c".repeat(40),
      at: Date.UTC(2026, 11, 12, 9, 58),
      subject: "Fix retry on 502",
      body: "Now:\n```ts\nretry(3)\n```",
    }],
    more: 0,
    ...over,
  };
}

Deno.test("a push becomes one observation with its commit messages, code left out", () => {
  const self = { name: "Me", email: "Me@Example.com" };
  const [o] = toObservations({ pushes: [push()], self, folders: ["/x"], repos: 1 }, [push()]);
  assertEquals(o.sourceRef, "git:github.com/acme/app:orta/fix-retry");
  assertEquals(o.kind, "push");
  assertEquals(o.actors, [{ system: "git", handle: "me@example.com", name: "Me" }]);
  assertEquals(o.summary, 'You pushed 1 commit to orta/fix-retry in acme/app: "Fix retry on 502"');
  const p = o.payload as { url: string; messages: { text: string }[]; newBranch: boolean };
  assertEquals(p.url, `https://github.com/acme/app/commit/${"c".repeat(40)}`);
  assertEquals(p.newBranch, false);
  assertEquals(p.messages[0].text.includes("retry(3)"), false);

  // No commits of the user's: nothing to say.
  assertEquals(
    toObservations({ pushes: [], self, folders: [], repos: 0 }, [push({ commits: [] })]),
    [],
  );
  // Several commits compare; a new branch links to its commits; elsewhere, no link.
  const two = push({ more: 1 });
  assertEquals(
    pushUrl(two),
    `https://github.com/acme/app/compare/${"a".repeat(12)}...${"b".repeat(12)}`,
  );
  assertEquals(
    pushUrl({ ...two, before: null }),
    "https://github.com/acme/app/commits/orta/fix-retry",
  );
  assertEquals(pushUrl(push({ host: null, slug: null })), null);
});

Deno.test("git folders live in config.json, beside the user's other settings", async () => {
  const home = await Deno.makeTempDir({ prefix: "tl-gitcfg-" });
  const paths = resolvePaths({ get: (k) => (k === "TIDELINE_HOME" ? home : undefined) });
  await Deno.writeTextFile(paths.configFile, JSON.stringify({ tide: { model: "opus" } }));
  await Deno.mkdir(join(home, "dev"));
  assertEquals(await setGitFolders(paths, ["~/dev/", "~/dev"], home), [join(home, "dev")]);
  assertEquals(await gitFolders(paths), [join(home, "dev")]);
  const raw = JSON.parse(await Deno.readTextFile(paths.configFile));
  assertEquals(raw.tide, { model: "opus" });
  await assertRejects(() => setGitFolders(paths, [paths.configFile], home), Error, "Not a folder");
});

Deno.test("the git current reads pushes from the chosen folders, once each, with no app", async () => {
  const { code, work } = await repos();
  const home = await Deno.makeTempDir({ prefix: "tl-gitcur-" });
  const app = await Tideline.open({
    paths: resolvePaths({ get: (k) => (k === "TIDELINE_HOME" ? home : undefined) }),
    log: silent,
  });
  try {
    await installBundled(app.paths, fromFileUrl(new URL("../currents/", import.meta.url)));
    const cur = (await app.currents()).find((c) => c.id === "git")!;
    // The daemon serves git.pushes itself, so it never waits on the app.
    assertEquals(await app.host.missingCapabilities(cur), []);

    // No folders: nothing read, and the cursor waits for the first one.
    assertEquals((await app.poll(cur)).inserted, 0);
    assertEquals(app.store.getCursor("git")?.cursor ?? null, null);

    await setGitFolders(app.paths, [code]);
    const first = await app.poll(cur);
    assertEquals([first.inserted, first.account], [1, "Me"]);
    assertMatch(
      app.store.untidedObservations(10)[0].summary,
      /You pushed 1 commit to main in work/,
    );

    assertEquals((await app.poll(cur)).inserted, 0);
    await git(work, ["commit", "-q", "--allow-empty", "-m", "Ship the retry fix"]);
    await git(work, ["push", "-q", "origin", "main"]);
    assertEquals((await app.poll(cur)).inserted, 1);
    assertMatch(app.store.untidedObservations(10).at(-1)!.summary, /Ship the retry fix/);
  } finally {
    app.close();
  }
});

Deno.test("a tide can suggest a kept item is done; done closes it, keep means not yet", async () => {
  const store = memStore();
  await store.insertObservations(
    "github",
    [obs(), obs({ sourceRef: "github:issue/acme/app#7", summary: "issue: flaky retry" })],
    "m1",
    NOW,
  );
  await runTide({
    store,
    backend: new FakeBackend(),
    machine: "m1",
    hints: [],
    maxObservations: 40,
  }, {
    now: NOW,
  });
  const [kept, floating] = store.listItems(["floating"]).sort((a, b) => a.alias - b.alias);
  store.recordAction(kept.id, "keep", "m1", NOW);

  await store.insertObservations(
    "git",
    [obs({
      sourceRef: "git:github.com/acme/app:fix",
      kind: "push",
      summary: 'You pushed 1 commit to fix in acme/app: "Fix retry on 502"',
      payload: { url: "https://github.com/acme/app/commit/abc" },
    })],
    "m1",
    NOW,
  );
  const later = new Date(NOW.getTime() + 60_000);
  let input: TideInput | undefined;
  const refOf = (id: string) => input!.items.find((i) => i.title === store.getItem(id)!.title)!.ref;
  const outcome = await runTide({
    store,
    backend: new FakeBackend((inp) => {
      input = inp;
      return {
        ops: [
          {
            op: "suggest_done",
            item: refOf(kept.id),
            evidence: ["o1"],
            reason: 'Pushed "Fix retry on 502"',
          },
          { op: "suggest_done", item: refOf(floating.id), evidence: ["o1"], reason: "x" },
        ],
      };
    }),
    machine: "m1",
    hints: [],
    maxObservations: 40,
  }, { now: later });
  assertEquals(outcome?.accepted.map((o) => o.op), ["suggest_done"]);
  assertMatch(outcome!.rejected[0].reason, /suggest_done is for kept items/);

  let entry = lineEntry(store, store.getItem(kept.id)!, null);
  assertEquals(entry.doneSuggestion, {
    reason: 'Pushed "Fix retry on 502"',
    at: later.toISOString(),
    url: "https://github.com/acme/app/commit/abc",
  });
  assertEquals(entry.url, null); // the item still opens its own thread, not the push

  // The next tide sees it's already been suggested.
  await store.insertObservations("github", [obs({ summary: "ping" })], "m1", later);
  await runTide({
    store,
    backend: new FakeBackend((inp) => {
      input = inp;
      return { ops: [] };
    }),
    machine: "m1",
    hints: [],
    maxObservations: 40,
  }, { now: later });
  assertEquals(
    input!.items.find((i) => i.ref === refOf(kept.id))?.doneSuggested,
    'Pushed "Fix retry on 502"',
  );

  // "Not yet": keeping it again answers the suggestion, and says so in its history.
  store.recordAction(kept.id, "keep", "m1", new Date(later.getTime() + 60_000));
  entry = lineEntry(store, store.getItem(kept.id)!, null);
  assertEquals(entry.doneSuggestion, null);
  assertEquals(entry.status, "kept");
  const kinds = itemContext(store, kept.id)!.events.map((e) => e.kind);
  assertEquals(kinds, ["keep", "done_suggested", "not_done"]);
  assert(itemContext(store, kept.id)!.events.some((e) => e.title === 'Pushed "Fix retry on 502"'));
});
