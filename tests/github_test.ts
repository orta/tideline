import { assert, assertEquals } from "@std/assert";
import type { Ctx, Logger } from "@tideline/sdk";
import core from "../currents/github/core/index.ts";
import {
  answerOf,
  type GhNotification,
  type GhYours,
  hasThumbsUp,
  issueUrlFor,
  labelsOf,
  nextLink,
  notificationToObservation,
  reviewRequestedOf,
  sourceRefFor,
  stateOf,
  yourReviewOf,
} from "../currents/github/core/map.ts";
import { readBotReview, stripBotStatus } from "../currents/github/core/review.ts";
import { validateObservation } from "../daemon/schemas.ts";

const n = (over: Partial<GhNotification["subject"]> = {}, reason = "review_requested") => ({
  id: "123",
  reason,
  updated_at: "2026-12-10T09:00:00Z",
  subject: {
    title: "Retry logic",
    url: "https://api.github.com/repos/acme/app/pulls/12",
    latest_comment_url: null,
    type: "PullRequest",
    ...over,
  },
  repository: { full_name: "acme/app", html_url: "https://github.com/acme/app" },
});

Deno.test("source refs are stable per thread", () => {
  assertEquals(sourceRefFor(n()), "github:pr/acme/app#12");
  assertEquals(
    sourceRefFor(n({ url: "https://api.github.com/repos/acme/app/issues/3" })),
    "github:issue/acme/app#3",
  );
  assertEquals(
    sourceRefFor(n({ url: "https://api.github.com/repos/acme/app/releases/99" })),
    "github:release/acme/app/99",
  );
  assertEquals(sourceRefFor(n({ url: null })), "github:thread/123");
});

Deno.test("notifications become valid observations", () => {
  const o = notificationToObservation(n(), {
    author: "zach",
    body: "Could you look at the backoff?\n\nThanks",
    url: "https://github.com/acme/app/pull/12#issuecomment-1",
  });
  assert(validateObservation(o), JSON.stringify(validateObservation.errors));
  assertEquals(o.kind, "review_requested");
  assertEquals(o.actors, [{ system: "github", handle: "zach" }]);
  assertEquals(
    o.summary,
    'review_requested: Retry logic (acme/app#12) — zach: "Could you look at the backoff? Thanks"',
  );
  assertEquals(
    (o.payload as { url: string }).url,
    "https://github.com/acme/app/pull/12#issuecomment-1",
  );

  const bare = notificationToObservation(n({ url: null, type: "CheckSuite" }, "ci_activity"));
  assert(validateObservation(bare));
  assertEquals(bare.actors, []);
  assertEquals((bare.payload as { url: string }).url, "https://github.com/acme/app");
});

Deno.test("observations say whether the latest comment is yours or mentions you", () => {
  const payload = (author: string, body: string) =>
    notificationToObservation(n({}, "mention"), { author, body, url: null }, "Orta")
      .payload as { latestByYou: boolean; mentionsYou: boolean | null };

  assertEquals(payload("orta", "nah").latestByYou, true);
  assertEquals(payload("sam", "cc @orta can you look?").mentionsYou, true);
  assertEquals(payload("sam", "cc @ortathing").mentionsYou, false);
  assertEquals(payload("sam", "merged, thanks").latestByYou, false);
  assertEquals(
    (notificationToObservation(n(), null, "orta").payload as { mentionsYou: null }).mentionsYou,
    null,
  );
});

Deno.test("Link header pagination", () => {
  assertEquals(
    nextLink(
      '<https://api.github.com/notifications?page=2>; rel="next", <https://api.github.com/notifications?page=5>; rel="last"',
    ),
    "https://api.github.com/notifications?page=2",
  );
  assertEquals(nextLink(null), null);
});

Deno.test("labels come from issues and PRs only", () => {
  assertEquals(issueUrlFor(n()), "https://api.github.com/repos/acme/app/pulls/12");
  assertEquals(
    issueUrlFor(n({ url: "https://api.github.com/repos/acme/app/issues/3" })),
    "https://api.github.com/repos/acme/app/issues/3",
  );
  assertEquals(issueUrlFor(n({ url: "https://api.github.com/repos/acme/app/releases/9" })), null);
  assertEquals(issueUrlFor(n({ url: null })), null);

  assertEquals(
    labelsOf({ labels: [{ name: "app" }, { name: " needs review " }, { name: "app" }, {}] }),
    ["app", "needs review"],
  );
  assertEquals(labelsOf({ labels: [] }), []);
  assertEquals(labelsOf({ body: "no labels field" }), null);

  const labelled = notificationToObservation(n(), null, "orta", { labels: ["app", "bug"] });
  assert(validateObservation(labelled));
  assertEquals((labelled.payload as { labels: string[] }).labels, ["app", "bug"]);
  // Unknown stays out of the payload, so it can't hide labels an older observation knew.
  assert(!("labels" in (notificationToObservation(n()).payload as object)));
});

const silent: Logger = { debug() {}, info() {}, warn() {}, error() {} };
const ctx: Ctx = {
  native: { capabilities: () => Promise.resolve([]), call: () => Promise.reject(new Error("no")) },
  secrets: { get: () => Promise.resolve("tok") },
  log: silent,
};

Deno.test("polling reads each issue's and PR's labels alongside its latest comment", async () => {
  const api = "https://api.github.com";
  const at = new Date(Date.now() - 60_000).toISOString();
  const thread = (id: string, subject: Partial<GhNotification["subject"]>) => ({
    ...n(subject),
    id,
    updated_at: at,
  });
  const routes: Record<string, unknown> = {
    [`${api}/user`]: { login: "orta" },
    [`${api}/notifications`]: [
      // No comments yet: the latest comment is the PR itself.
      thread("1", {
        url: `${api}/repos/acme/app/pulls/12`,
        latest_comment_url: `${api}/repos/acme/app/pulls/12`,
      }),
      thread("2", {
        url: `${api}/repos/acme/app/issues/3`,
        latest_comment_url: `${api}/repos/acme/app/issues/comments/77`,
        type: "Issue",
      }),
      thread("3", { url: null, latest_comment_url: null, type: "CheckSuite" }),
    ],
    [`${api}/repos/acme/app/pulls/12`]: {
      user: { login: "zach" },
      body: "Adds retry backoff",
      html_url: "https://github.com/acme/app/pull/12",
      labels: [{ name: "app" }],
      state: "closed",
      merged: true,
    },
    [`${api}/repos/acme/app/issues/3`]: {
      user: { login: "sam" },
      body: "Crash on launch",
      labels: [{ name: "app" }, { name: "bug" }],
      state: "open",
    },
    [`${api}/repos/acme/app/issues/comments/77`]: {
      user: { login: "lee" },
      body: "Still happening",
      html_url: "https://github.com/acme/app/issues/3#issuecomment-77",
    },
  };
  const requested: string[] = [];
  const fake = (input: string | URL | Request) => {
    const url = String(input instanceof Request ? input.url : input).split("?")[0];
    requested.push(url);
    return Promise.resolve(
      url in routes ? Response.json(routes[url]) : new Response("not found", { status: 404 }),
    );
  };

  const real = globalThis.fetch;
  globalThis.fetch = fake as typeof fetch;
  let result;
  try {
    result = await core.poll(ctx, null);
  } finally {
    globalThis.fetch = real;
  }

  const byRef = new Map(result.observations.map((o) => [
    o.sourceRef,
    o.payload as {
      labels?: string[];
      state?: string;
      latest: { author: string } | null;
    },
  ]));
  assertEquals(byRef.get("github:pr/acme/app#12")?.state, "merged");
  assertEquals(byRef.get("github:issue/acme/app#3")?.state, "open");
  assert(!("state" in byRef.get("github:thread/3")!));
  const merged = result.observations.find((o) => o.sourceRef === "github:pr/acme/app#12")!;
  assert(merged.summary.endsWith(" · merged"), merged.summary);
  assertEquals(byRef.get("github:pr/acme/app#12")?.labels, ["app"]);
  assertEquals(byRef.get("github:pr/acme/app#12")?.latest?.author, "zach");
  assertEquals(byRef.get("github:issue/acme/app#3")?.labels, ["app", "bug"]);
  assertEquals(byRef.get("github:issue/acme/app#3")?.latest?.author, "lee");
  assert(!("labels" in byRef.get("github:thread/3")!));
  // The PR doubles as its latest comment: one request each plus the PR's reviews, and nothing
  // for the CI run.
  assertEquals(requested.filter((u) => u.includes("/repos/")).sort(), [
    `${api}/repos/acme/app/issues/3`,
    `${api}/repos/acme/app/issues/comments/77`,
    `${api}/repos/acme/app/pulls/12`,
    `${api}/repos/acme/app/pulls/12/reviews`,
  ]);
});

Deno.test("an issue or PR says whether it's open, closed or merged", () => {
  assertEquals(stateOf({ state: "open" }), "open");
  assertEquals(stateOf({ state: "closed", merged: false }), "closed");
  assertEquals(stateOf({ state: "closed", merged: true }), "merged");
  // GET /issues/<n> for a PR says it in pull_request.merged_at.
  assertEquals(
    stateOf({ state: "closed", pull_request: { merged_at: "2026-12-10T09:00:00Z" } }),
    "merged",
  );
  assertEquals(stateOf({ state: "closed", pull_request: { merged_at: null } }), "closed");
  assertEquals(stateOf({ body: "no state" }), null);
  assertEquals(stateOf(null), null);
});

const claudeReview = (findings: string) =>
  `**Claude finished @orta's task in 2m 9s** —— [View job](https://github.com/acme/app/actions/runs/1)

---
### PR review: retry logic

I ran three review agents over the diff. I did not run the tests.

${findings}

#### Strengths
- Clear names.
`;

Deno.test("bot reviews keep only their critical findings", () => {
  const critical = (findings: string, author = "claude[bot]") =>
    readBotReview(author, claudeReview(findings))?.critical;

  assertEquals(
    critical(`#### Critical issues
None found. The code reviewer found no bugs at confidence 80 or above.

#### Important issues

**Import scripts report problems but still succeed**
- \`scripts/import.ts:77\`: exits 0 after printing problems.`),
    null,
  );
  assertEquals(
    critical(`**Critical issues:** none.

**Important issues:** none.

**Suggestions**
- Rename \`x\`.`),
    null,
  );
  // Important findings alone aren't critical.
  assertEquals(
    critical(`#### Important (should fix)
1. **Merge is not atomic.** Two agents flagged this.`),
    null,
  );
  assertEquals(
    critical(`#### Critical
1. **The token is logged.** \`auth.ts:12\` prints the session token on every retry.
2. **No input validation on uploads.** Anyone can write outside the bucket.

#### Important
- Something smaller.`),
    "1. **The token is logged.** `auth.ts:12` prints the session token on every retry. " +
      "2. **No input validation on uploads.** Anyone can write outside the bucket.",
  );
  assertEquals(
    critical(`### 🔴 Security
- The webhook secret is compared with \`==\`.`),
    "- The webhook secret is compared with `==`.",
  );

  // People, and bots that don't write severity sections, are read as ordinary comments.
  assertEquals(readBotReview("sam", claudeReview("#### Critical\n- Bad.")), null);
  assertEquals(readBotReview("claude[bot]", "**Claude is working on @orta's task** ..."), null);
  assertEquals(
    stripBotStatus(claudeReview("")).startsWith("### PR review: retry logic"),
    true,
  );
});

Deno.test("a bot review's status line isn't a mention, and the summary says what it found", () => {
  const o = notificationToObservation(
    n({}, "mention"),
    { author: "claude[bot]", body: claudeReview("#### Critical issues\nNone found."), url: null },
    "orta",
  );
  assert(validateObservation(o), JSON.stringify(validateObservation.errors));
  const p = o.payload as {
    mentionsYou: boolean;
    latest: { body: string; review: { critical: string | null } };
  };
  assertEquals(p.mentionsYou, false);
  assertEquals(p.latest.review, { critical: null });
  assert(p.latest.body.startsWith("### PR review: retry logic"));
  assertEquals(
    o.summary,
    "mention: Retry logic (acme/app#12) — claude[bot] reviewed: no critical findings",
  );
});

const yours = (over: Partial<GhYours> = {}): GhYours => ({
  review: null,
  requested: false,
  ...over,
});

Deno.test("a review since the latest comment, or a 👍 comment, answers a thread", () => {
  const latest = {
    author: "claude[bot]",
    body: "review",
    url: null,
    at: "2026-12-10T09:00:00Z",
  };
  const review = (state: string, at: string) => ({ state, at });

  assertEquals(answerOf(latest, yours(), "orta"), null);
  assertEquals(
    answerOf({ ...latest, author: "Orta", body: "👍🏽" }, yours(), "orta"),
    "thumbs_up",
  );
  assertEquals(
    answerOf({ ...latest, author: "orta", body: "👍 thanks, merging" }, yours(), "orta"),
    "thumbs_up",
  );
  assertEquals(answerOf({ ...latest, author: "orta", body: "on it" }, yours(), "orta"), null);
  // Someone else's 👍 isn't the user's answer.
  assertEquals(answerOf({ ...latest, author: "sam", body: "👍" }, yours(), "orta"), null);
  assertEquals(
    answerOf(latest, yours({ review: review("APPROVED", "2026-12-10T10:00:00Z") }), "orta"),
    "approved",
  );
  assertEquals(
    answerOf(latest, yours({ review: review("COMMENTED", "2026-12-10T10:00:00Z") }), "orta"),
    "reviewed",
  );
  // An older review doesn't answer a newer comment, nor a review GitHub asks for again.
  assertEquals(
    answerOf(latest, yours({ review: review("APPROVED", "2026-12-09T10:00:00Z") }), "orta"),
    null,
  );
  assertEquals(
    answerOf(
      latest,
      yours({ review: review("APPROVED", "2026-12-10T10:00:00Z"), requested: true }),
      "orta",
    ),
    null,
  );
  assertEquals(
    answerOf(
      latest,
      yours({ review: review("APPROVED", "2026-12-10T10:00:00Z"), requested: null }),
      "orta",
    ),
    null,
  );

  assertEquals(
    yourReviewOf([
      { user: { login: "orta" }, state: "COMMENTED", submitted_at: "2026-12-10T08:00:00Z" },
      { user: { login: "Orta" }, state: "APPROVED", submitted_at: "2026-12-10T09:00:00Z" },
      { user: { login: "orta" }, state: "PENDING" },
      { user: { login: "sam" }, state: "APPROVED", submitted_at: "2026-12-11T09:00:00Z" },
    ], "orta"),
    { state: "APPROVED", at: "2026-12-10T09:00:00Z" },
  );
  assertEquals(reviewRequestedOf({ requested_reviewers: [{ login: "ORTA" }] }, "orta"), true);
  assertEquals(reviewRequestedOf({ requested_reviewers: [] }, "orta"), false);
  assertEquals(reviewRequestedOf({ body: "an issue" }, "orta"), null);
  assert(hasThumbsUp(" :+1: looks good"));
  assert(hasThumbsUp("+1"));
  assert(!hasThumbsUp("bumped the timeout +1s"));

  const o = notificationToObservation(n(), latest, "orta", {
    yours: yours({ review: review("APPROVED", "2026-12-10T10:00:00Z") }),
  });
  assert(validateObservation(o), JSON.stringify(validateObservation.errors));
  assertEquals((o.payload as { answered: string }).answered, "approved");
  assert(o.summary.endsWith(" · you approved it"));
});
