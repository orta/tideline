import { assert, assertEquals } from "@std/assert";
import {
  type GhNotification,
  nextLink,
  notificationToObservation,
  sourceRefFor,
} from "../currents/github/core/map.ts";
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
