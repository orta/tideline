import { assertEquals } from "@std/assert";
import { FakeBackend } from "../daemon/tide/fake.ts";
import { runTide } from "../daemon/tide/tide.ts";
import { itemContext, lineEntry } from "../daemon/views.ts";
import { memStore, NOW, obs } from "./helpers.ts";

Deno.test("looking into an item tells where it came from", async () => {
  const store = memStore();
  await store.insertObservations("slack", [
    obs({
      sourceRef: "slack:T1/C1/1700000000.000100",
      kind: "thread_reply",
      summary: "Thread in #eng, Lee: on it",
      payload: {
        conversation: "#eng",
        thread: {
          from: "Sam",
          at: "2026-12-10T08:00:00.000Z",
          text: "Who can look at the retry PR?",
        },
        newMessages: 5,
        url: "https://acme.slack.com/archives/C1/p1700000000000100",
        messages: [
          { from: "Priya", at: "2026-12-10T08:10:00.000Z", text: "Not me" },
          {
            from: "Alex",
            at: "2026-12-10T08:20:00.000Z",
            text: "Try\n```\nnpm test\nnpm run e2e\n```",
          },
          { from: "Sam", at: "2026-12-10T08:30:00.000Z", text: "Before Friday?" },
          { from: "Lee", at: "2026-12-10T08:40:00.000Z", text: "on it" },
        ],
      },
    }),
  ], "m1");
  await store.insertObservations("github", [
    obs({
      sourceRef: "github:pr/acme/app#412",
      payload: { repo: "acme/app", latest: { author: "octocat", body: "Rebased on main" } },
    }),
  ], "m1");
  await runTide(
    { store, backend: new FakeBackend(), machine: "m1", hints: [], maxObservations: 40 },
    { now: NOW },
  );

  const contexts = store.listItems(["floating"]).map((i) => itemContext(store, i.id)!);
  const from = (current: string) => contexts.find((c) => c.evidence[0].current === current)!;
  const [slack, github] = [from("slack"), from("github")];
  assertEquals(slack.origin?.observationCount, 2);
  assertEquals(slack.origin?.backend, "fake");
  const [thread] = slack.evidence;
  assertEquals(thread.place, "Thread in #eng");
  // The thread's first message leads, then the newest few, with code cut down.
  assertEquals(thread.messages.map((m) => `${m.from}: ${m.text}`), [
    "Sam: Who can look at the retry PR?",
    "Alex: Try [code block, 2 lines]",
    "Sam: Before Friday?",
    "Lee: on it",
  ]);
  assertEquals(thread.more, 2);
  assertEquals(github.evidence[0].place, "acme/app#412");
  assertEquals(github.evidence[0].messages, [{
    from: "octocat",
    at: null,
    text: "Rebased on main",
  }]);

  // A merge and a keep show up after the evidence they brought.
  const [gone, into] = [github.id, slack.id];
  store.mergeItems(gone, into, new Date(NOW.getTime() + 60_000));
  store.recordAction(into, "keep", "m1", new Date(NOW.getTime() + 120_000));
  const merged = itemContext(store, into)!;
  assertEquals(merged.evidence.map((e) => e.current), ["slack", "github"]);
  assertEquals(merged.evidenceCount, 2);
  assertEquals(merged.events.map((e) => e.kind), ["merged", "keep"]);
  assertEquals(merged.events[0].title, store.getItem(gone)!.title);

  // Past the limit: where it started, then the newest.
  assertEquals(itemContext(store, into, 1)!.evidence.map((e) => e.current), ["slack"]);

  // Added by hand: no tide, no evidence.
  const own = store.createItem({
    title: "Call the plumber",
    importance: 0.5,
    lastEvidenceAt: NOW.toISOString(),
  });
  assertEquals([itemContext(store, own)!.origin, itemContext(store, own)!.evidence], [null, []]);
});

Deno.test("line entries carry their issues' and PRs' labels", async () => {
  const store = memStore();
  const pr = "github:pr/acme/app#412";
  const issue = "github:issue/acme/app#9";
  await store.insertObservations("github", [
    obs({ sourceRef: pr, payload: { labels: ["app", "bug"] } }),
    // Newer: bug was taken off.
    obs({ sourceRef: pr, payload: { labels: ["app"] } }),
    obs({ sourceRef: issue, payload: { labels: ["Needs Review", "\u0007APP"] } }),
    // Newer but past the fetch budget: unknown, so the labels above still count.
    obs({ sourceRef: issue, payload: { latest: null } }),
  ], "m1");
  await store.insertObservations("slack", [obs({ sourceRef: "slack:T1/C1/1", payload: {} })], "m1");
  await runTide(
    { store, backend: new FakeBackend(), machine: "m1", hints: [], maxObservations: 40 },
    { now: NOW },
  );

  const items = store.listItems(["floating"]);
  const of = (ref: string) =>
    items.find((i) => store.observationsForItem(i.id).some((o) => o.sourceRef === ref))!;
  const labels = (ref: string) => lineEntry(store, of(ref), null).labels;
  assertEquals(labels(pr), ["app"]);
  assertEquals(labels(issue), ["Needs Review", "APP"]);
  assertEquals(labels("slack:T1/C1/1"), []);

  // A merged item has every thread's labels, once each whatever the case (the newest spelling).
  store.mergeItems(of(issue).id, of(pr).id, new Date(NOW.getTime() + 60_000));
  assertEquals(labels(pr).sort(), ["APP", "Needs Review"]);
});
